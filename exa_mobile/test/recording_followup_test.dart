import 'dart:io';
import 'dart:typed_data';

import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/approval.dart';
import 'package:exa_mobile/data/models/inbound_media.dart';
import 'package:exa_mobile/data/models/inbound_message.dart';
import 'package:exa_mobile/data/models/recording.dart';
import 'package:exa_mobile/data/repositories/approval_repository.dart';
import 'package:exa_mobile/data/repositories/inbound_media_repository.dart';
import 'package:exa_mobile/data/repositories/inbound_message_repository.dart';
import 'package:exa_mobile/data/repositories/recording_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/data/repositories/task_repository.dart';
import 'package:exa_mobile/features/transcribe/transcript_analysis.dart';
import 'package:exa_mobile/services/recordings/recording_followup_service.dart';
import 'package:exa_mobile/services/transcription/audio_transcriber.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeTranscriber implements AudioTranscriber {
  _FakeTranscriber(this.result, {this.configured = true});

  TranscriptionResult result;
  bool configured;

  @override
  Future<bool> get isConfigured async => configured;

  @override
  Future<TranscriptionResult> transcribeFile(
    String path, {
    String? mimeType,
    Duration? timeout,
  }) async => result;

  @override
  Future<TranscriptionResult> transcribeBytes(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
    Duration? timeout,
  }) async => result;
}

class _HookedTranscriber extends _FakeTranscriber {
  _HookedTranscriber(this.onFile)
    : super(
        const TranscriptionResult(
          status: TranscriptionStatus.done,
          text: 'Transcribed here.',
        ),
      );

  final Future<void> Function(String path) onFile;

  @override
  Future<TranscriptionResult> transcribeFile(
    String path, {
    String? mimeType,
    Duration? timeout,
  }) async {
    await onFile(path);
    return result;
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory work;
  late AppDatabase database;
  late RecordingRepository recordings;
  late ApprovalRepository approvals;
  late SettingsRepository settings;
  late InboundMediaRepository mediaRepo;
  late InboundMessageRepository messages;
  late TaskRepository tasks;

  final t0 = DateTime(2026, 12, 22, 10);
  final now = DateTime(2026, 12, 22, 12);

  setUp(() async {
    work = await Directory.systemTemp.createTemp('exa_recording_followup');
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    recordings = RecordingRepository(database);
    approvals = ApprovalRepository(database);
    settings = SettingsRepository(database);
    mediaRepo = InboundMediaRepository(database);
    messages = InboundMessageRepository(database, media: mediaRepo);
    tasks = TaskRepository(database);
  });

  tearDown(() async {
    await database.close();
    if (await work.exists()) await work.delete(recursive: true);
  });

  Future<Recording> store(
    String id, {
    String source = Recording.sourceCall,
    String? title = 'Call with Nils',
    String transcriptStatus = Recording.statusNone,
    String? transcriptText,
    String? originRef,
  }) async {
    final recording = Recording(
      id: id,
      source: source,
      title: title,
      contact: source == Recording.sourceCall ? 'Nils' : null,
      audioPath: '${work.path}/$id.wav',
      mimeType: 'audio/wav',
      durationMs: 15000,
      sizeBytes: 480044,
      startedAt: t0,
      endedAt: t0.add(const Duration(seconds: 15)),
      transcriptStatus: transcriptStatus,
      transcriptText: transcriptText,
      originRef: originRef,
      createdAt: t0,
      updatedAt: t0,
    );
    await recordings.add(recording);
    return recording;
  }

  RecordingFollowupService service({
    required AudioTranscriber transcriber,
    required RecordingTaskExtractor extractTasks,
  }) => RecordingFollowupService(
    recordings: recordings,
    transcriber: transcriber,
    approvals: approvals,
    settings: settings,
    media: mediaRepo,
    extractTasks: extractTasks,
    clock: () => now,
  );

  test('does nothing while recording is not opted in', () async {
    await store('r1');
    final transcribe = _FakeTranscriber(
      const TranscriptionResult(
        status: TranscriptionStatus.done,
        text: 'Should not run',
      ),
    );
    var extractCalls = 0;
    final result = await service(
      transcriber: transcribe,
      extractTasks: (_) async {
        extractCalls++;
        return const [];
      },
    ).sync();

    expect(result.hasChanges, isFalse);
    expect(result.summary, isEmpty);
    expect(extractCalls, 0);
    expect(
      (await recordings.get('r1'))!.transcriptStatus,
      Recording.statusNone,
    );
    expect(await approvals.waitingCount(), 0);
  });

  test(
    'auto-transcribes and proposes approval tasks without adding tasks',
    () async {
      await settings.setRecordingsEnabled(true);
      await store('r1');
      final transcribe = _FakeTranscriber(
        const TranscriptionResult(
          status: TranscriptionStatus.done,
          text: '  We agreed to send the quote on Friday.  ',
        ),
      );
      final due = DateTime(2026, 12, 25, 9);
      final followup = service(
        transcriber: transcribe,
        extractTasks: (recording) async => [
          ExtractedTask(
            title: 'Send the quote',
            details: 'Nils needs it before the call.',
            priority: 'High',
            dueAt: due,
            quote: 'We agreed to send the quote on Friday.',
          ),
        ],
      );

      final result = await followup.sync();
      expect(result.transcribed, 1);
      expect(result.taskProposals, 1);
      expect(result.failures, 0);
      expect(result.hasChanges, isTrue);
      expect(result.summary, contains('Transcribed 1 recording'));
      expect(result.summary, contains('proposed 1 task for approval'));

      final stored = (await recordings.get('r1'))!;
      expect(stored.transcriptStatus, Recording.statusDone);
      expect(stored.transcriptText, 'We agreed to send the quote on Friday.');
      expect(stored.taskStatus, Recording.taskDone);
      expect(stored.taskError, isNull);

      final waiting = await approvals.waitingRecordingTasks();
      expect(waiting, hasLength(1));
      final proposal = waiting.first;
      expect(proposal.title, 'Send the quote');
      expect(proposal.source, Approval.sourceRecording);
      expect(proposal.signalKind, Approval.recordingTaskKind);
      expect(proposal.reason, startsWith('Heard in Call with Nils, '));
      expect(proposal.externalContent, isTrue);
      expect(proposal.refs['recordings'], ['r1']);
      expect(proposal.expiresAt, now.add(const Duration(days: 7)));
      expect(proposal.actions, hasLength(1));
      final action = proposal.actions.first;
      expect(action.tool, 'create_task');
      expect(action.label, 'Create task');
      expect(action.input['title'], 'Send the quote');
      expect(
        action.input['description'],
        contains('From transcript "Call with Nils"'),
      );
      expect(action.input['due_at'], due.toIso8601String());
      expect(action.input['priority'], 'High');

      // The proposal is waiting for the user; nothing was added by itself.
      expect(await tasks.list(), isEmpty);

      // A second pass does no work and does not ask again.
      final again = await followup.sync();
      expect(again.hasChanges, isFalse);
      expect(await approvals.waitingCount(), 1);

      // Re-transcribing resets extraction, but the dedupe key keeps the same
      // normalized task from being asked twice.
      await recordings.recordTranscription(
        'r1',
        text: 'We agreed to send the revised quote on Friday.',
        status: Recording.statusDone,
      );
      final rewritten = await followup.sync();
      expect(rewritten.taskProposals, 0);
      expect(await approvals.waitingCount(), 1);
      expect((await recordings.get('r1'))!.taskStatus, Recording.taskDone);
    },
  );

  test(
    'unavailable extraction stays queued; empty and failures are terminal',
    () async {
      await settings.setRecordingsEnabled(true);
      await store(
        'empty',
        transcriptStatus: Recording.statusDone,
        transcriptText: 'Nothing committed.',
      );
      await store(
        'badjson',
        transcriptStatus: Recording.statusDone,
        transcriptText: 'Maybe something.',
      );
      await store(
        'unavailable',
        transcriptStatus: Recording.statusDone,
        transcriptText: 'Later.',
      );

      final followup = service(
        transcriber: _FakeTranscriber(
          const TranscriptionResult(status: TranscriptionStatus.empty),
        ),
        extractTasks: (recording) async {
          switch (recording.id) {
            case 'empty':
              return const [];
            case 'badjson':
              return null;
            default:
              throw const RecordingTaskExtractionUnavailable();
          }
        },
      );

      final result = await followup.sync();
      expect(result.taskProposals, 0);
      // Only the unreadable reply is a failure; an unavailable AI stays queued.
      expect(result.failures, 1);

      final empty = (await recordings.get('empty'))!;
      expect(empty.taskStatus, Recording.taskEmpty);
      expect(empty.taskError, isNull);

      final bad = (await recordings.get('badjson'))!;
      expect(bad.taskStatus, Recording.taskFailed);
      expect(bad.taskError, contains('Could not read the AI reply'));

      final queued = (await recordings.get('unavailable'))!;
      expect(queued.taskStatus, Recording.taskNone);
      expect(queued.taskError, isNull);

      // The terminal states are not offered again; the unavailable row still is.
      final queuedAgain = await recordings.recordingsAwaitingTaskExtraction();
      expect(queuedAgain.map((r) => r.id), ['unavailable']);
    },
  );

  test(
    'transcription failure and unconfigured recognizer do not loop',
    () async {
      await settings.setRecordingsEnabled(true);
      await store('r1');
      await store('r2');
      var extractCalls = 0;
      final followup = service(
        transcriber: _FakeTranscriber(
          const TranscriptionResult(
            status: TranscriptionStatus.failed,
            detail: 'Local server unreachable.',
          ),
        ),
        extractTasks: (_) async {
          extractCalls++;
          return const [];
        },
      );

      final result = await followup.sync();
      expect(result.transcribed, 0);
      expect(result.failures, 2);
      expect(extractCalls, 0);
      final failed = (await recordings.get('r1'))!;
      expect(failed.transcriptStatus, Recording.statusFailed);
      expect(failed.transcriptError, 'Local server unreachable.');
      expect(await recordings.recordingsAwaitingTranscription(), isEmpty);

      // An unconfigured recognizer leaves never-tried rows queued quietly.
      await store('r3');
      final none = service(
        transcriber: _FakeTranscriber(
          const TranscriptionResult(status: TranscriptionStatus.done),
          configured: false,
        ),
        extractTasks: (_) async => const [],
      );
      final skipped = await none.sync();
      expect(skipped.transcribed, 0);
      expect(skipped.failures, 0);
      expect(
        (await recordings.get('r3'))!.transcriptStatus,
        Recording.statusNone,
      );
    },
  );

  test(
    'transcribed chat voice note mirrors words back to captured media',
    () async {
      await settings.setRecordingsEnabled(true);
      await messages.add(
        InboundMessage(
          id: 'm1',
          channel: 'whatsapp',
          conversationId: 'c1',
          body: '',
          createdAt: t0,
        ),
      );
      final sidecar = File('${work.path}/voice.ogg');
      await sidecar.writeAsBytes([1, 2, 3, 4], flush: true);
      final media = await mediaRepo.add(
        messageId: 'm1',
        kind: InboundMedia.kindAudio,
        mimeType: 'audio/ogg',
        filePath: sidecar.path,
        sizeBytes: 4,
        contentHash: 'a' * 32,
        createdAt: t0,
      );
      expect(media, isNotNull);
      await store(
        'vn1',
        source: Recording.sourceVoiceNote,
        title: 'Voice note from Nils',
        originRef: 'voice_note:${media!.id}',
      );

      final result = await service(
        transcriber: _FakeTranscriber(
          const TranscriptionResult(
            status: TranscriptionStatus.done,
            text: 'Please send the invoice today.',
          ),
        ),
        extractTasks: (_) async => const [],
      ).sync();

      expect(result.transcribed, 1);
      final mirrored = (await mediaRepo.get(media.id))!;
      expect(mirrored.transcriptStatus, InboundMedia.statusDone);
      expect(mirrored.transcriptText, 'Please send the invoice today.');
    },
  );

  test('tells the caller once, and only about new proposals', () async {
    await settings.setRecordingsEnabled(true);
    await store(
      'tasky',
      transcriptStatus: Recording.statusDone,
      transcriptText: 'Send the invoice and call Nils.',
    );
    await store(
      'chatty',
      transcriptStatus: Recording.statusDone,
      transcriptText: 'Lovely weather today.',
    );
    final told = <String, List<String>>{};
    final followup = RecordingFollowupService(
      recordings: recordings,
      transcriber: _FakeTranscriber(
        const TranscriptionResult(status: TranscriptionStatus.empty),
      ),
      approvals: approvals,
      settings: settings,
      extractTasks: (recording) async => recording.id == 'tasky'
          ? [
              ExtractedTask(title: 'Send the invoice'),
              ExtractedTask(title: 'Call Nils'),
            ]
          : const [],
      onProposals: (recording, proposed) async {
        told[recording.id] = [for (final a in proposed) a.title];
      },
      clock: () => now,
    );

    await followup.sync();
    expect(told, {
      'tasky': ['Send the invoice', 'Call Nils'],
    });

    told.clear();
    await followup.sync();
    expect(told, isEmpty);
  });

  test('skips a recording another engine finished meanwhile', () async {
    await settings.setRecordingsEnabled(true);
    await store('r1');
    await store('r2');
    final seen = <String>[];
    await service(
      transcriber: _HookedTranscriber((path) async {
        seen.add(path);
        // The background service gets to the other one first.
        await recordings.recordTranscription(
          'r2',
          text: 'Done elsewhere.',
          status: Recording.statusDone,
        );
      }),
      extractTasks: (_) async => const [],
    ).sync();
    expect(seen, hasLength(1));
    expect((await recordings.get('r2'))!.transcriptText, 'Done elsewhere.');
  });

  test('manual review supersedes waiting recording proposals', () async {
    await settings.setRecordingsEnabled(true);
    await store(
      'r1',
      transcriptStatus: Recording.statusDone,
      transcriptText: 'Send the invoice.',
    );
    await service(
      transcriber: _FakeTranscriber(
        const TranscriptionResult(status: TranscriptionStatus.empty),
      ),
      extractTasks: (_) async => [
        ExtractedTask(title: 'Send the invoice', quote: 'Send the invoice.'),
      ],
    ).sync();
    expect(await approvals.waitingRecordingTasks(), hasLength(1));

    final closed = await approvals.supersedeRecordingProposals('r1');
    expect(closed, 1);
    expect(await approvals.waitingRecordingTasks(), isEmpty);
    expect(await approvals.waitingCount(), 0);
    final decided = await approvals.listDecided();
    expect(decided.single.status, Approval.statusDismissed);
    expect(decided.single.dismissReason, contains('Reviewed manually'));
  });
}
