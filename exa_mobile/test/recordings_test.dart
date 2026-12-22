import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/recording.dart';
import 'package:exa_mobile/data/repositories/recording_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase database;
  late RecordingRepository repository;

  setUp(() async {
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    repository = RecordingRepository(database);
  });

  tearDown(() async {
    await database.close();
  });

  Recording sample({
    String id = 'rec-1',
    String source = Recording.sourceConversation,
    String? title,
    String? contact,
    String audioPath = '/tmp/rec-1.wav',
    DateTime? startedAt,
    String? originRef,
    String transcriptStatus = Recording.statusNone,
    String? transcriptText,
  }) {
    final at = startedAt ?? DateTime(2026, 12, 22, 9);
    return Recording(
      id: id,
      source: source,
      title: title,
      contact: contact,
      audioPath: audioPath,
      mimeType: 'audio/wav',
      durationMs: 12000,
      sizeBytes: 384044,
      startedAt: at,
      endedAt: at.add(const Duration(seconds: 12)),
      transcriptStatus: transcriptStatus,
      transcriptText: transcriptText,
      originRef: originRef,
      createdAt: at,
      updatedAt: at,
    );
  }

  group('Recording model', () {
    test('derives useful default titles from source and contact', () {
      expect(
        Recording.defaultTitle(source: Recording.sourceConversation),
        'Conversation',
      );
      expect(
        Recording.defaultTitle(source: Recording.sourceCall, contact: 'Nils'),
        'Call with Nils',
      );
      expect(
        Recording.defaultTitle(
          source: Recording.sourceVoiceNote,
          contact: 'Nils',
        ),
        'Voice note from Nils',
      );
      expect(
        Recording.defaultTitle(source: Recording.sourceVoiceNote),
        'Voice note',
      );
    });

    test('stored title wins over the derived one, blank title does not', () {
      expect(sample(title: 'Standup notes').displayTitle, 'Standup notes');
      expect(
        sample(title: '   ', contact: 'Nils').displayTitle,
        'Conversation',
      );
      expect(
        sample(
          source: Recording.sourceCall,
          title: '  ',
          contact: 'Nils',
        ).displayTitle,
        'Call with Nils',
      );
      expect(
        sample(source: Recording.sourceVoiceNote, contact: 'Nils').displayTitle,
        'Voice note from Nils',
      );
    });

    test('row round-trip keeps every field and nullable timestamp', () {
      final at = DateTime(2026, 12, 22, 14, 30, 5);
      final original = Recording(
        id: 'rec-9',
        source: Recording.sourceVoiceNote,
        title: 'Voice note from Nils',
        contact: 'WhatsApp',
        audioPath: '/data/recordings/rec-9.ogg',
        mimeType: 'audio/ogg',
        durationMs: 0,
        sizeBytes: 18432,
        startedAt: at,
        endedAt: at,
        transcriptText: 'Call the supplier tomorrow.',
        transcriptStatus: Recording.statusDone,
        transcriptId: 't-1',
        originRef: 'voice_note:m-1',
        notifiedAt: at,
        seenAt: at.add(const Duration(minutes: 1)),
        createdAt: at,
        updatedAt: at,
      );
      final restored = Recording.fromRow(original.toRow());
      expect(restored.id, original.id);
      expect(restored.source, Recording.sourceVoiceNote);
      expect(restored.title, original.title);
      expect(restored.contact, original.contact);
      expect(restored.audioPath, original.audioPath);
      expect(restored.mimeType, original.mimeType);
      expect(restored.durationMs, 0);
      expect(restored.sizeBytes, original.sizeBytes);
      expect(restored.startedAt, at);
      expect(restored.endedAt, at);
      expect(restored.transcriptText, original.transcriptText);
      expect(restored.transcriptStatus, Recording.statusDone);
      expect(restored.transcriptId, 't-1');
      expect(restored.originRef, 'voice_note:m-1');
      expect(restored.notifiedAt, at);
      expect(restored.seenAt, original.seenAt);
      expect(restored.isVoiceNote, isTrue);
      expect(restored.hasTranscript, isTrue);
      expect(restored.isUnseen, isFalse);

      final fresh = Recording.fromRow(sample().toRow());
      expect(fresh.seenAt, isNull);
      expect(fresh.notifiedAt, isNull);
      expect(fresh.isUnseen, isTrue);
      expect(fresh.hasTranscript, isFalse);
    });
  });

  group('RecordingRepository', () {
    test('add is idempotent on id and unique on non-null origin_ref', () async {
      expect(await repository.add(sample(id: 'a', originRef: 'vn:1')), isTrue);
      expect(await repository.add(sample(id: 'a', originRef: 'vn:1')), isFalse);

      // A second row claiming the same captured voice note is dropped.
      expect(await repository.add(sample(id: 'b', originRef: 'vn:1')), isFalse);
      // Native rows have no origin_ref and never collide with each other.
      expect(await repository.add(sample(id: 'c')), isTrue);
      expect(await repository.add(sample(id: 'd')), isTrue);
      final list = await repository.list();
      expect(list.map((r) => r.id).toSet(), {'a', 'c', 'd'});
      expect(await repository.getByOriginRef('vn:1'), isNotNull);
      expect((await repository.getByOriginRef('vn:1'))!.id, 'a');
    });

    test('lists newest started first and counts unseen rows', () async {
      await repository.add(sample(id: 'old', startedAt: DateTime(2026, 12, 1)));
      await repository.add(
        sample(id: 'new', startedAt: DateTime(2026, 12, 22)),
      );
      await repository.add(
        sample(id: 'mid', startedAt: DateTime(2026, 12, 10)),
      );
      final list = await repository.list();
      expect(list.map((r) => r.id), ['new', 'mid', 'old']);
      expect(await repository.unseenCount(), 3);

      await repository.markSeen('new');
      expect(await repository.unseenCount(), 2);
      final firstSeen = (await repository.get('new'))!.seenAt;
      expect(firstSeen, isNotNull);

      // Opening again keeps the original first-seen time.
      final later = firstSeen!.add(const Duration(hours: 1));
      await repository.markSeen('new', at: later);
      expect((await repository.get('new'))!.seenAt, firstSeen);
    });

    test('transcription state and transcript link persist', () async {
      await repository.add(sample(id: 'r'));

      await repository.recordTranscription(
        'r',
        text: '  Move the review to Thursday.  ',
        status: Recording.statusDone,
      );
      var row = await repository.get('r');
      expect(row!.transcriptStatus, Recording.statusDone);
      expect(row.transcriptText, 'Move the review to Thursday.');
      expect(row.transcriptError, isNull);
      expect(row.hasTranscript, isTrue);
      expect(row.updatedAt.isAfter(row.createdAt), isTrue);

      await repository.linkTranscript('r', 'transcript-1');
      expect((await repository.get('r'))!.transcriptId, 'transcript-1');

      // A later failure clears the old transcript text so status and text can
      // never disagree, and keeps the explicit explanation.
      await repository.recordTranscription(
        'r',
        status: Recording.statusFailed,
        error: 'Server unreachable',
      );
      row = await repository.get('r');
      expect(row!.transcriptStatus, Recording.statusFailed);
      expect(row.transcriptText, isNull);
      expect(row.transcriptError, 'Server unreachable');
      expect(row.hasTranscript, isFalse);
      // Linking was not lost by recording an outcome without an id.
      expect(row.transcriptId, 'transcript-1');
    });

    test('notified marker, voice-note queue and delete/count', () async {
      await repository.add(
        sample(
          id: 'vn-1',
          source: Recording.sourceVoiceNote,
          originRef: 'voice_note:m1',
          transcriptStatus: Recording.statusFailed,
        ),
      );
      await repository.add(
        sample(
          id: 'vn-2',
          source: Recording.sourceVoiceNote,
          originRef: 'voice_note:m2',
          transcriptStatus: Recording.statusDone,
          transcriptText: 'Already done',
        ),
      );
      await repository.add(
        sample(
          id: 'native',
          source: Recording.sourceCall,
          audioPath: '/recordings/a.wav',
        ),
      );

      final at = DateTime(2026, 12, 22, 10);
      await repository.markNotified('vn-1', at: at);
      expect((await repository.get('vn-1'))!.notifiedAt, at);

      final pending = await repository.voiceNotesAwaitingTranscript();
      expect(pending.map((r) => r.id), ['vn-1']);

      expect(await repository.countByAudioPath('/recordings/a.wav'), 1);
      expect(await repository.delete('native'), isTrue);
      expect(await repository.delete('native'), isFalse);
      expect(await repository.countByAudioPath('/recordings/a.wav'), 0);
    });

    test('alert notification ids are stable and above native ids', () {
      final a = RecordingRepository.stableNotificationId('rec-a');
      expect(a, RecordingRepository.stableNotificationId('rec-a'));
      expect(a, isNot(RecordingRepository.stableNotificationId('rec-b')));
      expect(a, greaterThanOrEqualTo(1100000));
      expect(a, lessThan(1100000 + 0x10000000));
    });

    test('clearAllData removes saved recordings', () async {
      await repository.add(sample(id: 'r'));
      await database.clearAllData();
      expect(await repository.list(), isEmpty);
    });
  });
}
