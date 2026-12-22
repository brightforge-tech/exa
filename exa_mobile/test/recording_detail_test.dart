import 'dart:io';
import 'dart:typed_data';

import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/recording.dart';
import 'package:exa_mobile/data/repositories/recording_repository.dart';
import 'package:exa_mobile/features/recordings/recording_detail_screen.dart';
import 'package:exa_mobile/services/transcription/audio_transcriber.dart';
import 'package:exa_mobile/shared/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class FakeTranscriber implements AudioTranscriber {
  FakeTranscriber(this.result, {required this.configured});

  final TranscriptionResult result;
  final bool configured;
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
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory work;
  late AppDatabase database;
  late RecordingRepository repository;

  setUp(() async {
    work = await Directory.systemTemp.createTemp('exa_recording_detail_ui');
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    repository = RecordingRepository(database);
  });

  tearDown(() async {
    await database.close();
    if (await work.exists()) await work.delete(recursive: true);
  });

  Future<Recording> seed() async {
    final at = DateTime(2026, 12, 22, 10, 15);
    final audio = File('${work.path}/call.wav');
    await audio.writeAsBytes(List<int>.filled(2048, 0), flush: true);
    final recording = Recording(
      id: 'call-1',
      source: Recording.sourceCall,
      title: 'Call with Nils',
      contact: 'Phone',
      audioPath: audio.path,
      mimeType: 'audio/wav',
      durationMs: 65000,
      sizeBytes: 2048,
      startedAt: at,
      endedAt: at.add(const Duration(seconds: 65)),
      createdAt: at,
      updatedAt: at,
    );
    expect(await repository.add(recording), isTrue);
    return recording;
  }

  /// Lets a screen's real I/O (sqflite, files) finish, then rebuilds. When
  /// [ready] names what is being waited for, real-async windows stay open
  /// until it is on screen. Never pumpAndSettle while a spinner is up.
  Future<void> settle(WidgetTester tester, {Finder? ready}) async {
    for (var attempt = 0; ; attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      await tester.pump();
      if (ready == null || tester.any(ready) || attempt >= 19) return;
    }
  }

  Future<void> pumpDetail(
    WidgetTester tester,
    AudioTranscriber transcriber,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(database),
          recordingAudioTranscriberProvider.overrideWithValue(transcriber),
        ],
        child: MaterialApp(home: RecordingDetailScreen(recordingId: 'call-1')),
      ),
    );
    await settle(tester, ready: find.text('Transcribe'));
  }

  testWidgets('shows call disclosure and marks the recording seen', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await seed();
      expect(await repository.unseenCount(), 1);
    });
    final fake = FakeTranscriber(
      const TranscriptionResult(
        status: TranscriptionStatus.done,
        text: 'unused',
      ),
      configured: true,
    );
    await pumpDetail(tester, fake);

    expect(find.text('Call with Nils'), findsWidgets);
    expect(find.textContaining('mutes the other side'), findsOneWidget);
    expect(find.textContaining('transcribe this shortly'), findsOneWidget);
    expect(find.text('Transcribe'), findsOneWidget);
    expect(find.text('Transcribe again'), findsNothing);
    expect(find.text('Open in Transcribe'), findsOneWidget);
    await tester.runAsync(() async {
      expect(await repository.unseenCount(), 0);
    });
  });

  testWidgets('transcribing reveals the words and enables task extraction', (
    tester,
  ) async {
    late Recording seeded;
    await tester.runAsync(() async {
      seeded = await seed();
    });
    final fake = FakeTranscriber(
      const TranscriptionResult(
        status: TranscriptionStatus.done,
        text: 'Team agreed to ship on Friday.',
      ),
      configured: true,
    );
    await pumpDetail(tester, fake);

    await tester.tap(find.text('Transcribe'));
    await settle(tester, ready: find.text('Transcribe again'));

    expect(fake.lastPath, seeded.audioPath);
    expect(fake.lastMime, 'audio/wav');
    expect(find.text('Team agreed to ship on Friday.'), findsOneWidget);
    expect(find.text('Transcribe again'), findsOneWidget);
    expect(find.textContaining('Not transcribed yet'), findsNothing);
    await tester.runAsync(() async {
      final stored = await repository.get('call-1');
      expect(stored!.transcriptStatus, Recording.statusDone);
      expect(stored.hasTranscript, isTrue);
    });
  });

  testWidgets('an unconfigured local server explains what to do', (
    tester,
  ) async {
    await tester.runAsync(() => seed());
    final fake = FakeTranscriber(
      const TranscriptionResult(status: TranscriptionStatus.unavailable),
      configured: false,
    );
    await pumpDetail(tester, fake);

    await tester.tap(find.text('Transcribe'));
    await settle(tester, ready: find.textContaining('Settings > AI provider'));

    expect(fake.lastPath, isNull);
    expect(find.textContaining('Settings > AI provider'), findsOneWidget);
    await tester.runAsync(() async {
      expect(
        (await repository.get('call-1'))!.transcriptStatus,
        Recording.statusNone,
      );
    });
  });
}
