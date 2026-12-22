import 'package:exa_voice/exa_voice.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.brightforge.exa/voice');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    // Keep the shared route counter clean if a test failed mid-way.
    for (var i = 0; i < 4; i++) {
      await const ExaVoice().endSpeakerAudio();
    }
  });

  test('speaker route calls are shared and released once', () async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'beginSpeakerAudio' ? true : null;
    });
    const voice = ExaVoice();
    await voice.beginSpeakerAudio();
    await voice.beginSpeakerAudio();
    expect(calls, ['beginSpeakerAudio']);

    await voice.endSpeakerAudio();
    expect(calls, [
      'beginSpeakerAudio',
    ], reason: 'a second listener still holds it');

    await voice.endSpeakerAudio();
    expect(calls, ['beginSpeakerAudio', 'endSpeakerAudio']);

    // Extra releases do not send unbalanced native calls.
    await voice.endSpeakerAudio();
    expect(calls, ['beginSpeakerAudio', 'endSpeakerAudio']);
  });

  test(
    'speaker route calls are safe when the native plugin is absent',
    () async {
      const voice = ExaVoice();
      await voice.beginSpeakerAudio();
      await voice.endSpeakerAudio();
    },
  );
}
