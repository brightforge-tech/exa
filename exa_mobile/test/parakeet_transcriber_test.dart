import 'dart:io';

import 'package:exa_mobile/services/files/file_service.dart';
import 'package:exa_mobile/services/transcription/audio_transcriber.dart';
import 'package:exa_mobile/services/transcription/parakeet_transcriber.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeTranscriber implements AudioTranscriber {
  FakeTranscriber({
    required this.configured,
    this.result = const TranscriptionResult(
      status: TranscriptionStatus.done,
      text: 'server text',
    ),
    this.throwOnFile = false,
  });

  bool configured;
  TranscriptionResult result;
  bool throwOnFile;
  int fileCalls = 0;
  int byteCalls = 0;
  String? lastPath;

  @override
  Future<bool> get isConfigured async => configured;

  @override
  Future<TranscriptionResult> transcribeFile(
    String path, {
    String? mimeType,
    Duration? timeout,
  }) async {
    fileCalls++;
    lastPath = path;
    if (throwOnFile) throw StateError('boom');
    return result;
  }

  @override
  Future<TranscriptionResult> transcribeBytes(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
    Duration? timeout,
  }) async {
    byteCalls++;
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.brightforge.exa/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory work;
  late File audio;

  setUp(() async {
    work = await Directory.systemTemp.createTemp('exa_parakeet_test');
    audio = File('${work.path}/call.wav');
    await audio.writeAsBytes([0, 1, 2, 3], flush: true);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    if (await work.exists()) await work.delete(recursive: true);
  });

  test('on-device transcription checks model, path and parses done', () async {
    String? seenPath;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'hasParakeet':
          return true;
        case 'transcribeRecording':
          seenPath = call.arguments['path'] as String?;
          return {'status': 'done', 'text': '  Team agreed on Friday.  '};
        default:
          fail('Unexpected voice method ${call.method}');
      }
    });
    final transcriber = ParakeetAudioTranscriber();
    expect(await transcriber.isConfigured, isTrue);
    final result = await transcriber.transcribeFile(
      audio.path,
      mimeType: 'audio/wav',
    );
    expect(seenPath, audio.path);
    expect(result.status, TranscriptionStatus.done);
    expect(result.text, 'Team agreed on Friday.');
    expect(result.detail, isNull);
  });

  test(
    'non-done native statuses and missing platform map to results',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'hasParakeet') return true;
        return {'status': 'empty', 'detail': 'Only silence was heard.'};
      });
      final transcriber = ParakeetAudioTranscriber();
      var result = await transcriber.transcribeFile(audio.path);
      expect(result.status, TranscriptionStatus.empty);
      expect(result.detail, 'Only silence was heard.');
      expect(result.text, isNull);

      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'hasParakeet') return true;
        return {'status': 'unsupported', 'detail': 'Format could not be read.'};
      });
      result = await transcriber.transcribeFile(audio.path);
      expect(result.status, TranscriptionStatus.unsupported);
      expect(result.detail, 'Format could not be read.');

      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'hasParakeet') return true;
        return {'status': 'failed', 'detail': 'Model failed.'};
      });
      result = await transcriber.transcribeFile(audio.path);
      expect(result.status, TranscriptionStatus.failed);
      expect(result.detail, 'Model failed.');

      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'hasParakeet') return true;
        return {'status': 'done', 'text': '   '};
      });
      result = await transcriber.transcribeFile(audio.path);
      expect(result.status, TranscriptionStatus.empty);

      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'hasParakeet') return true;
        return {'status': 'surprise'};
      });
      result = await transcriber.transcribeFile(audio.path);
      expect(result.status, TranscriptionStatus.failed);

      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'hasParakeet') return true;
        return null;
      });
      result = await transcriber.transcribeFile(audio.path);
      expect(result.status, TranscriptionStatus.unavailable);
      expect(result.detail, contains('not available'));
    },
  );

  test('file gates answer before invoking the native transcriber', () async {
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'transcribeRecording') calls++;
      return true;
    });
    final transcriber = ParakeetAudioTranscriber();

    var result = await transcriber.transcribeFile('${work.path}/missing.wav');
    expect(result.status, TranscriptionStatus.unsupported);
    expect(result.detail, contains('missing.wav'));
    expect(calls, 0);

    final empty = File('${work.path}/empty.wav');
    await empty.writeAsBytes(const [], flush: true);
    result = await transcriber.transcribeFile(empty.path);
    expect(result.status, TranscriptionStatus.unsupported);
    expect(result.detail, contains('empty'));

    final large = File('${work.path}/large.wav');
    await large.writeAsBytes(
      Uint8List(FileService.maxMediaAudioBytes + 1),
      flush: true,
    );
    result = await transcriber.transcribeFile(large.path);
    expect(result.status, TranscriptionStatus.unsupported);
    expect(result.detail, contains('too large'));
    expect(calls, 0);

    final bytesResult = await transcriber.transcribeBytes(
      Uint8List.fromList([1, 2, 3]),
      fileName: 'note.ogg',
    );
    expect(bytesResult.status, TranscriptionStatus.unavailable);
    expect(bytesResult.detail, contains('only reads saved recording files'));
  });

  test(
    'fallback prefers on-device and uses server when on-device fails',
    () async {
      final primary = FakeTranscriber(
        configured: true,
        result: const TranscriptionResult(
          status: TranscriptionStatus.done,
          text: 'on device',
        ),
      );
      final fallback = FakeTranscriber(configured: true);
      final both = FallbackAudioTranscriber(
        primary: primary,
        fallback: fallback,
      );
      expect(await both.isConfigured, isTrue);

      var result = await both.transcribeFile('a.wav');
      expect(result.text, 'on device');
      expect(primary.fileCalls, 1);
      expect(fallback.fileCalls, 0);
      expect(result.detail, isNull);

      // Empty is terminal too: a server cannot produce speech from silence.
      primary.result = const TranscriptionResult(
        status: TranscriptionStatus.empty,
      );
      result = await both.transcribeFile('a.wav');
      expect(result.status, TranscriptionStatus.empty);
      expect(fallback.fileCalls, 0);

      // An unreadable format falls back to the configured local server.
      primary.result = const TranscriptionResult(
        status: TranscriptionStatus.unsupported,
        detail: 'format could not be read',
      );
      fallback.result = const TranscriptionResult(
        status: TranscriptionStatus.done,
        text: 'server text',
      );
      result = await both.transcribeFile('a.ogg', mimeType: 'audio/ogg');
      expect(result.status, TranscriptionStatus.done);
      expect(result.text, 'server text');
      expect(fallback.lastPath, 'a.ogg');
      expect(fallback.fileCalls, 1);

      // A failing primary uses the server when the server itself failed too
      // only one clear failure remains.
      primary.result = const TranscriptionResult(
        status: TranscriptionStatus.failed,
        detail: 'on-device failed',
      );
      fallback.result = const TranscriptionResult(
        status: TranscriptionStatus.unavailable,
        detail: 'server unavailable',
      );
      result = await both.transcribeFile('a.wav');
      expect(result.status, TranscriptionStatus.failed);
      expect(result.detail, 'on-device failed');

      // Primary exception is handled like a failed attempt.
      primary.throwOnFile = true;
      fallback.result = const TranscriptionResult(
        status: TranscriptionStatus.done,
        text: 'server recovered',
      );
      result = await both.transcribeFile('a.wav');
      expect(result.status, TranscriptionStatus.done);
      expect(result.text, 'server recovered');

      // Bytes bypass the file-only on-device path.
      final filesBefore = primary.fileCalls;
      result = await both.transcribeBytes(
        Uint8List.fromList([1, 2]),
        fileName: 'note.ogg',
      );
      expect(result.status, TranscriptionStatus.done);
      expect(fallback.byteCalls, 1);
      expect(primary.fileCalls, filesBefore);
    },
  );

  test(
    'fallback without on-device model uses server or answers unavailable',
    () async {
      final primary = FakeTranscriber(configured: false);
      final fallback = FakeTranscriber(configured: false);
      final none = FallbackAudioTranscriber(
        primary: primary,
        fallback: fallback,
      );
      expect(await none.isConfigured, isFalse);

      fallback.result = const TranscriptionResult(
        status: TranscriptionStatus.unavailable,
        detail:
            'No local AI server is configured. Set its address in '
            'Settings > AI provider to transcribe voice notes.',
      );
      var result = await none.transcribeFile('a.wav');
      expect(result.status, TranscriptionStatus.unavailable);
      expect(result.detail, contains('Settings > AI provider'));
      expect(primary.fileCalls, 0);
      expect(fallback.fileCalls, 1);

      fallback.configured = true;
      fallback.result = const TranscriptionResult(
        status: TranscriptionStatus.unavailable,
        detail: 'server unavailable',
      );
      result = await none.transcribeFile('a.wav');
      expect(result.status, TranscriptionStatus.unavailable);
      expect(result.detail, 'server unavailable');
      expect(fallback.fileCalls, 2);

      fallback.result = const TranscriptionResult(
        status: TranscriptionStatus.done,
        text: 'server voice',
      );
      result = await none.transcribeFile('a.wav');
      expect(result.status, TranscriptionStatus.done);
      expect(result.text, 'server voice');
      expect(primary.fileCalls, 0);
    },
  );
}
