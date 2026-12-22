import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/inbound_media.dart';
import 'package:exa_mobile/data/models/inbound_message.dart';
import 'package:exa_mobile/data/models/recording.dart';
import 'package:exa_mobile/data/repositories/inbound_media_repository.dart';
import 'package:exa_mobile/data/repositories/inbound_message_repository.dart';
import 'package:exa_mobile/data/repositories/recording_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/services/messaging/message_channels.dart';
import 'package:exa_mobile/services/recordings/recording_ingest_service.dart';
import 'package:exa_mobile/services/recordings/recording_spool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Uint8List wavBytes({int samples = 1600, bool goodHeader = true}) {
  final bytes = Uint8List(44 + samples * 2);
  if (!goodHeader) return bytes;
  void ascii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      bytes[offset + i] = text.codeUnitAt(i);
    }
  }

  final data = ByteData.sublistView(bytes);
  ascii(0, 'RIFF');
  data.setUint32(4, 36 + samples * 2, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 16000, Endian.little);
  data.setUint32(28, 32000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, samples * 2, Endian.little);
  return bytes;
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory work;
  late String spoolPath;
  late String recordingsDir;
  late AppDatabase database;
  late RecordingRepository recordings;
  late SettingsRepository settings;
  late InboundMediaRepository mediaRepo;
  late InboundMessageRepository messages;
  late RecordingSpoolReader spool;
  late RecordingIngestService service;

  final t0 = DateTime(2026, 12, 22, 9);

  setUp(() async {
    work = await Directory.systemTemp.createTemp('exa_recordings');
    spoolPath = p.join(work.path, RecordingSpoolReader.fileName);
    recordingsDir = p.join(work.path, 'recordings');
    await Directory(recordingsDir).create(recursive: true);
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    recordings = RecordingRepository(database);
    settings = SettingsRepository(database);
    mediaRepo = InboundMediaRepository(database);
    messages = InboundMessageRepository(database, media: mediaRepo);
    spool = RecordingSpoolReader(overridePath: spoolPath);
    service = RecordingIngestService(
      recordings: recordings,
      spool: spool,
      settings: settings,
      media: mediaRepo,
      messages: messages,
    );
  });

  tearDown(() async {
    await database.close();
    if (await work.exists()) await work.delete(recursive: true);
  });

  String spoolLine({
    required String id,
    required String source,
    required String audioPath,
    required int durationMs,
    required int sizeBytes,
    DateTime? startedAt,
  }) {
    final at = startedAt ?? t0;
    return jsonEncode({
      'id': id,
      'source': source,
      'audio_path': audioPath,
      'mime_type': 'audio/wav',
      'duration_ms': durationMs,
      'size_bytes': sizeBytes,
      'started_at': at.toUtc().toIso8601String(),
      'ended_at': at
          .add(Duration(milliseconds: durationMs))
          .toUtc()
          .toIso8601String(),
    });
  }

  Future<InboundMessage> addMessage(String ext, DateTime at) async {
    final stored = await messages.add(
      InboundMessage(
        id: '',
        channel: MessageChannels.whatsapp,
        conversationId: 'nils',
        conversationTitle: 'Nils',
        sender: 'Nils',
        body: '',
        summary: 'Voice note',
        source: MessageSource.notification,
        sentAt: at,
        createdAt: at,
        externalId: ext,
        media: const [],
      ),
    );
    return stored!;
  }

  Future<InboundMedia> attachVoiceNote(
    InboundMessage message, {
    String name = 'note.ogg',
    List<int> bytes = const [1, 2, 3, 4, 5],
    DateTime? createdAt,
  }) async {
    final dir = Directory(p.join(work.path, 'chat', 'exa_media', 'incoming'));
    await dir.create(recursive: true);
    final file = File(p.join(dir.path, name));
    await file.writeAsBytes(bytes, flush: true);
    final stored = await mediaRepo.add(
      messageId: message.id,
      kind: InboundMedia.kindAudio,
      mimeType: 'audio/ogg; codecs=opus',
      filePath: file.path,
      fileName: name,
      sizeBytes: bytes.length,
      contentHash: 'a' * 32,
      createdAt: createdAt ?? message.createdAt,
    );
    return stored!;
  }

  test('spool reader parses only well-shaped lines', () async {
    final lines = RecordingSpoolReader.parseLines([
      'not json',
      '{}',
      jsonEncode({
        'id': 'ok-1',
        'source': 'conversation',
        'audio_path': '/x/ok-1.wav',
        'started_at': t0.toUtc().toIso8601String(),
        'ended_at': t0.toUtc().toIso8601String(),
      }),
      jsonEncode({'id': '..', 'source': 'conversation'}),
      jsonEncode({
        'id': 'bad-source',
        'source': 'voice_note',
        'audio_path': '/x/bad-source.wav',
        'started_at': t0.toIso8601String(),
        'ended_at': t0.toIso8601String(),
      }),
      jsonEncode({
        'id': 'bad-date',
        'source': 'call',
        'audio_path': '/x/bad-date.wav',
        'started_at': 'yesterday',
        'ended_at': t0.toIso8601String(),
      }),
    ]);
    expect(lines.map((e) => e.id), ['ok-1']);
    expect(lines.single.mimeType, 'audio/wav');
  });

  test(
    'drains leftover + live spool, validates WAVs and never trusts paths',
    () async {
      final wav1 = wavBytes();
      final wav2 = wavBytes(samples: 3200);
      final path1 = p.join(recordingsDir, 'rec-1.wav');
      final path2 = p.join(recordingsDir, 'rec-2.wav');
      await File(path1).writeAsBytes(wav1, flush: true);
      await File(path2).writeAsBytes(wav2, flush: true);

      // Invalid entries: a path outside the recordings dir, a mismatched name,
      // a tiny file, a bad header, and a size that disagrees with the file.
      final outside = p.join(work.path, 'evil.wav');
      await File(outside).writeAsBytes(wav1, flush: true);
      await File(
        p.join(recordingsDir, 'other.wav'),
      ).writeAsBytes(wav1, flush: true);
      await File(p.join(recordingsDir, 'short.wav')).writeAsBytes([1, 2, 3]);
      await File(
        p.join(recordingsDir, 'badheader.wav'),
      ).writeAsBytes(wavBytes(goodHeader: false), flush: true);
      final mismatchPath = p.join(recordingsDir, 'mismatch.wav');
      await File(mismatchPath).writeAsBytes(wav1, flush: true);

      final started1 = DateTime(2026, 12, 22, 8, 0);
      final started2 = DateTime(2026, 12, 22, 8, 30);
      // A leftover from a crashed drain is consumed too.
      await File('$spoolPath.draining.old').writeAsString(
        '${spoolLine(id: 'rec-1', source: 'conversation', audioPath: path1, durationMs: 4200, sizeBytes: wav1.length, startedAt: started1)}\n',
      );
      await File(spoolPath).writeAsString(
        [
          spoolLine(
            id: 'rec-2',
            source: 'call',
            audioPath: path2,
            durationMs: 8400,
            sizeBytes: wav2.length,
            startedAt: started2,
          ),
          spoolLine(
            id: 'evil',
            source: 'conversation',
            audioPath: outside,
            durationMs: 1,
            sizeBytes: wav1.length,
          ),
          spoolLine(
            id: 'wrongname',
            source: 'conversation',
            audioPath: p.join(recordingsDir, 'other.wav'),
            durationMs: 1,
            sizeBytes: wav1.length,
          ),
          spoolLine(
            id: 'short',
            source: 'conversation',
            audioPath: p.join(recordingsDir, 'short.wav'),
            durationMs: 1,
            sizeBytes: 3,
          ),
          spoolLine(
            id: 'badheader',
            source: 'conversation',
            audioPath: p.join(recordingsDir, 'badheader.wav'),
            durationMs: 1,
            sizeBytes: wav1.length,
          ),
          spoolLine(
            id: 'mismatch',
            source: 'conversation',
            audioPath: mismatchPath,
            durationMs: 1,
            sizeBytes: wav1.length - 2,
          ),
          '{"broken":',
          '',
        ].join('\n'),
      );

      final now = DateTime(2026, 12, 22, 12);
      final summary = await service.sync(now: now);
      expect(summary.conversations, 1);
      expect(summary.calls, 1);
      expect(summary.totalNew, 2);
      expect(summary.hasChanges, isTrue);
      expect(summary.summary, contains('1 conversation'));
      expect(summary.summary, contains('1 call'));

      final rows = await recordings.list();
      expect(rows.map((r) => r.id).toSet(), {'rec-1', 'rec-2'});
      final call = rows.firstWhere((r) => r.id == 'rec-2');
      expect(call.source, Recording.sourceCall);
      expect(call.displayTitle, 'Call');
      expect(call.audioPath, path2);
      expect(call.durationMs, 8400);
      expect(call.sizeBytes, wav2.length);
      expect(call.startedAt, started2);
      expect(call.transcriptStatus, Recording.statusNone);
      final convo = rows.firstWhere((r) => r.id == 'rec-1');
      expect(convo.displayTitle, 'Conversation');
      expect(convo.startedAt, started1);

      // Spool and leftover are cleared only after consuming; valid audio stays.
      expect(await File(spoolPath).exists(), isFalse);
      expect(await File('$spoolPath.draining.old').exists(), isFalse);
      expect(await File(path1).exists(), isTrue);
      expect(await File(path2).exists(), isTrue);

      // Replaying a line is harmless even if the old WAV is announced again.
      await File(spoolPath).writeAsString(
        '${spoolLine(id: 'rec-1', source: 'conversation', audioPath: path1, durationMs: 4200, sizeBytes: wav1.length, startedAt: started1)}\n',
      );
      final replay = await service.sync(now: now);
      expect(replay.totalNew, 0);
      expect(await recordings.list(), hasLength(2));
    },
  );

  test('imports captured voice notes only while enabled, copies safely '
      'and once', () async {
    final m1 = await addMessage('e-1', t0);
    final media1 = await attachVoiceNote(m1, createdAt: t0);

    // Opt-in off: nothing is imported and the cursor does not move.
    final offSummary = await service.sync(now: t0);
    expect(offSummary.totalNew, 0);
    expect(await recordings.list(), isEmpty);

    await settings.setRecordingsEnabled(true);
    final now1 = t0.add(const Duration(minutes: 1));
    final first = await service.sync(now: now1);
    expect(first.voiceNotes, 1);

    final imported = (await recordings.list()).single;
    expect(imported.source, Recording.sourceVoiceNote);
    expect(imported.title, 'Voice note from Nils');
    expect(
      imported.contact,
      MessageChannels.displayName(MessageChannels.whatsapp),
    );
    expect(imported.originRef, 'voice_note:${media1.id}');
    expect(imported.transcriptStatus, Recording.statusNone);
    expect(imported.startedAt, t0);
    expect(imported.audioPath, startsWith(recordingsDir));
    expect(p.extension(imported.audioPath), '.ogg');
    expect(await File(imported.audioPath).readAsBytes(), [1, 2, 3, 4, 5]);
    expect(await File(media1.filePath).exists(), isTrue);

    // A second sync is a no-op, as is clearing the cursor: origin_ref dedupes.
    expect(
      (await service.sync(
        now: now1.add(const Duration(minutes: 1)),
      )).voiceNotes,
      0,
    );
    await settings.removeValue(SettingsRepository.recordingsVoiceNoteCursorKey);
    expect(
      (await service.sync(
        now: now1.add(const Duration(minutes: 2)),
      )).voiceNotes,
      0,
    );
    expect(await recordings.list(), hasLength(1));

    // Background transcription finishing later is copied onto the recording.
    await mediaRepo.recordTranscription(
      media1.id,
      text: 'Call the supplier before Friday.',
      status: InboundMedia.statusDone,
    );
    final updated = await service.sync(
      now: now1.add(const Duration(minutes: 3)),
    );
    expect(updated.transcriptsSynced, 1);
    final completed = (await recordings.get(imported.id))!;
    expect(completed.transcriptStatus, Recording.statusDone);
    expect(completed.transcriptText, 'Call the supplier before Friday.');
    expect(completed.hasTranscript, isTrue);

    // A disabled capture stays out until enabled, then arrives pre-transcribed.
    final m2 = await addMessage('e-2', t0.add(const Duration(minutes: 1)));
    final media2 = await attachVoiceNote(
      m2,
      name: 'second.ogg',
      bytes: const [9, 8, 7],
      createdAt: t0.add(const Duration(minutes: 1)),
    );
    await mediaRepo.recordTranscription(
      media2.id,
      text: 'Send the quote on Friday.',
      status: InboundMedia.statusDone,
    );
    await settings.setRecordingsEnabled(false);
    expect(
      (await service.sync(
        now: now1.add(const Duration(minutes: 4)),
      )).voiceNotes,
      0,
    );
    await settings.setRecordingsEnabled(true);
    final second = await service.sync(
      now: now1.add(const Duration(minutes: 5)),
    );
    expect(second.voiceNotes, 1);
    final imported2 = await recordings.getByOriginRef(
      'voice_note:${media2.id}',
    );
    expect(imported2, isNotNull);
    expect(imported2!.transcriptStatus, Recording.statusDone);
    expect(imported2.transcriptText, 'Send the quote on Friday.');
    expect(imported2.audioPath, isNot(media2.filePath));

    // A missing sidecar is skipped and the cursor advances past it; a later
    // voice note still arrives.
    final m3 = await addMessage('e-3', t0.add(const Duration(minutes: 2)));
    final media3 = await attachVoiceNote(
      m3,
      name: 'gone.ogg',
      bytes: const [4, 4],
      createdAt: t0.add(const Duration(minutes: 2)),
    );
    await File(media3.filePath).delete();
    final m4 = await addMessage('e-4', t0.add(const Duration(minutes: 3)));
    final media4 = await attachVoiceNote(
      m4,
      name: 'last.ogg',
      bytes: const [6, 6],
      createdAt: t0.add(const Duration(minutes: 3)),
    );
    final skipped = await service.sync(
      now: now1.add(const Duration(minutes: 6)),
    );
    expect(skipped.voiceNotes, 1);
    expect(await recordings.getByOriginRef('voice_note:${media3.id}'), isNull);
    expect(
      await recordings.getByOriginRef('voice_note:${media4.id}'),
      isNotNull,
    );
  });

  test(
    'delete removes owned copies but never chat sidecars or shared files',
    () async {
      await settings.setRecordingsEnabled(true);
      final m1 = await addMessage('e-delete', t0);
      final media = await attachVoiceNote(m1, createdAt: t0);
      await service.sync(now: t0.add(const Duration(minutes: 1)));
      final imported = (await recordings.list()).single;

      expect(await service.deleteRecording(imported), isTrue);
      expect(await recordings.get(imported.id), isNull);
      expect(await File(imported.audioPath).exists(), isFalse);
      // The original captured sidecar belongs to chat capture, not recordings.
      expect(await File(media.filePath).exists(), isTrue);

      // A recording pointed at an external file only loses its row.
      final external = Recording(
        id: 'external-row',
        source: Recording.sourceVoiceNote,
        audioPath: media.filePath,
        durationMs: 0,
        sizeBytes: 5,
        startedAt: t0,
        endedAt: t0,
        createdAt: t0,
        updatedAt: t0,
      );
      expect(await recordings.add(external), isTrue);
      expect(await service.deleteRecording(external), isTrue);
      expect(await File(media.filePath).exists(), isTrue);

      // Two rows naming one owned file: the last delete removes the file.
      final ownedPath = p.join(recordingsDir, 'shared.wav');
      await File(ownedPath).writeAsBytes(wavBytes(), flush: true);
      Recording row(String id) => Recording(
        id: id,
        source: Recording.sourceConversation,
        audioPath: ownedPath,
        durationMs: 1000,
        sizeBytes: wavBytes().length,
        startedAt: t0,
        endedAt: t0,
        createdAt: t0,
        updatedAt: t0,
      );
      expect(await recordings.add(row('shared-1')), isTrue);
      expect(await recordings.add(row('shared-2')), isTrue);
      expect(await service.deleteRecording(row('shared-1')), isTrue);
      expect(await File(ownedPath).exists(), isTrue);
      expect(await recordings.countByAudioPath(ownedPath), 1);
      expect(await service.deleteRecording(row('shared-2')), isTrue);
      expect(await File(ownedPath).exists(), isFalse);
    },
  );
}
