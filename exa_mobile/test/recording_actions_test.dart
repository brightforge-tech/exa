import 'dart:io';
import 'dart:typed_data';

import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/recording.dart';
import 'package:exa_mobile/data/repositories/recording_repository.dart';
import 'package:exa_mobile/data/repositories/schedule_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/data/repositories/task_repository.dart';
import 'package:exa_mobile/data/repositories/transcript_repository.dart';
import 'package:exa_mobile/features/transcribe/transcript_analysis.dart';
import 'package:exa_mobile/services/calendar/calendar_sync_service.dart';
import 'package:exa_mobile/services/calendar/device_calendar_service.dart';
import 'package:exa_mobile/services/recordings/recording_actions.dart';
import 'package:exa_mobile/services/transcription/audio_transcriber.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class FakeTranscriber implements AudioTranscriber {
  FakeTranscriber(this.result, {this.configured = true});

  TranscriptionResult result;
  bool configured;
  String? lastPath;
  String? lastMime;

  @override
  Future<bool> get isConfigured async => configured;

  @override
  Future<TranscriptionResult> transcribeFile(
    String path, {
    String? mimeType,
    Duration? timeout,
  }) async {
    lastPath = path;
    lastMime = mimeType;
    return result;
  }

  @override
  Future<TranscriptionResult> transcribeBytes(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
    Duration? timeout,
  }) async => result;
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory work;
  late AppDatabase database;
  late RecordingRepository recordings;
  late TranscriptRepository transcripts;
  late TaskRepository tasks;
  late SettingsRepository settings;
  late CalendarSyncService calendarSync;

  setUp(() async {
    work = await Directory.systemTemp.createTemp('exa_recording_actions');
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    recordings = RecordingRepository(database);
    transcripts = TranscriptRepository(database);
    tasks = TaskRepository(database);
    settings = SettingsRepository(database);
    calendarSync = CalendarSyncService(
      deviceCalendar: DeviceCalendarService(
        schedule: ScheduleRepository(database),
      ),
      schedule: ScheduleRepository(database),
      tasks: tasks,
      settings: settings,
    );
  });

  tearDown(() async {
    await database.close();
    if (await work.exists()) await work.delete(recursive: true);
  });

  Future<Recording> store(
    String id, {
    String source = Recording.sourceCall,
    String? title,
    String? contact,
    String? transcriptStatus,
    String? transcriptText,
  }) async {
    final at = DateTime(2026, 12, 22, 10);
    final recording = Recording(
      id: id,
      source: source,
      title: title,
      contact: contact,
      audioPath: '${work.path}/$id.wav',
      mimeType: 'audio/wav',
      durationMs: 15000,
      sizeBytes: 480044,
      startedAt: at,
      endedAt: at.add(const Duration(seconds: 15)),
      transcriptStatus: transcriptStatus ?? Recording.statusNone,
      transcriptText: transcriptText,
      createdAt: at,
      updatedAt: at,
    );
    await recordings.add(recording);
    return recording;
  }

  group('RecordingActions.transcribe', () {
    test('done stores trimmed words and clears the error', () async {
      final recording = await store('r1', title: 'Call with Nils');
      final fake = FakeTranscriber(
        const TranscriptionResult(
          status: TranscriptionStatus.done,
          text: '  Call the supplier on Friday.  ',
        ),
      );
      final updated = await RecordingActions.transcribe(
        recording: recording,
        transcriber: fake,
        recordings: recordings,
      );
      expect(fake.lastPath, recording.audioPath);
      expect(fake.lastMime, 'audio/wav');
      expect(updated.transcriptStatus, Recording.statusDone);
      expect(updated.transcriptText, 'Call the supplier on Friday.');
      expect(updated.transcriptError, isNull);
      expect(updated.hasTranscript, isTrue);
      final stored = await recordings.get('r1');
      expect(stored!.transcriptStatus, Recording.statusDone);
      expect(stored.transcriptText, 'Call the supplier on Friday.');
    });

    test(
      'empty and completed-without-text become an explanatory empty',
      () async {
        final recording = await store('r2');
        final fake = FakeTranscriber(
          const TranscriptionResult(
            status: TranscriptionStatus.empty,
            detail: 'Only silence was heard.',
          ),
        );
        final first = await RecordingActions.transcribe(
          recording: recording,
          transcriber: fake,
          recordings: recordings,
        );
        expect(first.transcriptStatus, Recording.statusEmpty);
        expect(first.transcriptText, isNull);
        expect(first.transcriptError, 'Only silence was heard.');

        fake.result = const TranscriptionResult(
          status: TranscriptionStatus.done,
        );
        final second = await RecordingActions.transcribe(
          recording: first,
          transcriber: fake,
          recordings: recordings,
        );
        expect(second.transcriptStatus, Recording.statusEmpty);
        expect(second.transcriptError, isNotNull);
        expect(second.transcriptText, isNull);
      },
    );

    test(
      'unavailable is retryable failure with a configuration hint',
      () async {
        final recording = await store('r3');
        final fake = FakeTranscriber(
          const TranscriptionResult(status: TranscriptionStatus.unavailable),
        );
        final failed = await RecordingActions.transcribe(
          recording: recording,
          transcriber: fake,
          recordings: recordings,
        );
        expect(failed.transcriptStatus, Recording.statusFailed);
        expect(
          failed.transcriptError,
          contains('No local AI transcription server'),
        );

        // Once the user configures a server, the same row can succeed.
        fake.result = const TranscriptionResult(
          status: TranscriptionStatus.done,
          text: 'Recovered.',
        );
        final retried = await RecordingActions.transcribe(
          recording: failed,
          transcriber: fake,
          recordings: recordings,
        );
        expect(retried.transcriptStatus, Recording.statusDone);
        expect(retried.transcriptText, 'Recovered.');
        expect(retried.transcriptError, isNull);
      },
    );

    test('failed and unsupported preserve display-safe detail', () async {
      final recording = await store('r4');
      final fake = FakeTranscriber(
        const TranscriptionResult(
          status: TranscriptionStatus.failed,
          detail: 'The local server answered HTTP 500.',
        ),
      );
      final failed = await RecordingActions.transcribe(
        recording: recording,
        transcriber: fake,
        recordings: recordings,
      );
      expect(failed.transcriptStatus, Recording.statusFailed);
      expect(failed.transcriptError, 'The local server answered HTTP 500.');
      expect(failed.transcriptText, isNull);

      fake.result = const TranscriptionResult(
        status: TranscriptionStatus.unsupported,
        detail: 'The server does not accept this audio type.',
      );
      final unsupported = await RecordingActions.transcribe(
        recording: failed,
        transcriber: fake,
        recordings: recordings,
      );
      expect(unsupported.transcriptStatus, Recording.statusUnsupported);
      expect(
        unsupported.transcriptError,
        'The server does not accept this audio type.',
      );
      expect(unsupported.transcriptText, isNull);
    });
  });

  group('RecordingActions.openTranscript', () {
    test(
      'creates one editable transcript and links it to the recording',
      () async {
        final recording = await store(
          'r1',
          source: Recording.sourceConversation,
          title: 'Monday standup',
          transcriptStatus: Recording.statusDone,
          transcriptText: 'Ship the release Thursday. Nils sends the notes.',
        );
        final created = await RecordingActions.openTranscript(
          recording: recording,
          recordings: recordings,
          transcripts: transcripts,
        );
        expect(created.title, 'Monday standup');
        expect(
          created.content,
          'Ship the release Thursday. Nils sends the notes.',
        );
        expect(await transcripts.list(), hasLength(1));
        expect((await recordings.get('r1'))!.transcriptId, created.id);

        // Opening again after the row was refreshed reuses the same document.
        final refreshed = (await recordings.get('r1'))!;
        final reopened = await RecordingActions.openTranscript(
          recording: refreshed,
          recordings: recordings,
          transcripts: transcripts,
        );
        expect(reopened.id, created.id);
        expect(await transcripts.list(), hasLength(1));
      },
    );

    test('refuses a recording without transcript text', () async {
      final recording = await store('r1');
      await expectLater(
        RecordingActions.openTranscript(
          recording: recording,
          recordings: recordings,
          transcripts: transcripts,
        ),
        throwsStateError,
      );
      expect(await transcripts.list(), isEmpty);
    });
  });

  test(
    'approved extracted tasks are created with provenance and source',
    () async {
      final recording = await store(
        'r1',
        title: 'Call with Nils',
        transcriptStatus: Recording.statusDone,
        transcriptText: 'I will send the quote on Friday.',
      );
      final due = DateTime(2026, 12, 25, 9);
      final approved = [
        ExtractedTask(
          title: 'Send the quote',
          details: 'Nils needs it before the weekend.',
          priority: 'High',
          dueAt: due,
          quote: 'I will send the quote on Friday',
        ),
        ExtractedTask(title: 'Confirm receipt'),
      ];
      final created = await RecordingActions.createTasks(
        recording: recording,
        approved: approved,
        tasks: tasks,
        calendarSync: calendarSync,
      );
      expect(created, 2);

      final stored = await tasks.list();
      expect(stored, hasLength(2));
      final quoteTask = stored.firstWhere((t) => t.title == 'Send the quote');
      expect(quoteTask.priority, 'High');
      expect(quoteTask.dueAt, due);
      expect(quoteTask.createdBy, 'agent');
      expect(
        quoteTask.description,
        'Nils needs it before the weekend.\n\n'
        'From transcript "Call with Nils": "I will send the quote on Friday"',
      );
      final second = stored.firstWhere((t) => t.title == 'Confirm receipt');
      expect(second.createdBy, 'agent');
      expect(second.priority, 'Normal');
      expect(second.description, isNull);
    },
  );
}
