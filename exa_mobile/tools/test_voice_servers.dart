import 'dart:io';
import 'package:exa_mobile/services/voice/voice_servers.dart';

/// Uses only synthetic text. Supply the four values via process environment.
Future<void> main() async {
  final vars = Platform.environment;
  final servers = VoiceServers(
    qwenUrl: vars['EXA_QWEN_URL']!,
    qwenKey: vars['EXA_QWEN_KEY']!,
    phononUrl: vars['EXA_PHONON_URL']!,
    phononKey: vars['EXA_PHONON_KEY']!,
  );
  await servers.warmUp();
  for (final text in [
    'Hello Exa',
    'How are you today?',
    'Tell me a joke',
    'Thank you',
    'Are you there?',
  ]) {
    final watch = Stopwatch()..start();
    final route = VoiceTurn.instant(text) == null ? 'Qwen' : 'local';
    final answer = await VoiceTurn(servers.reply).reply(text);
    final elapsed = watch.elapsedMilliseconds;
    final client = VoiceConnections.take(servers.phonon);
    try {
      int? first;
      var count = 0;
      var audible = false;
      await for (final chunk in servers.audio(
        client,
        answer ?? 'One moment.',
      )) {
        first ??= watch.elapsedMilliseconds;
        count += chunk.length;
        audible |= chunk.any((sample) => sample != 0);
      }
      stdout.writeln(
        '$text -> $answer, $route $elapsed ms, first PCM '
        '$first ms, $count bytes',
      );
      if (answer == null || !audible || count < 4800) exitCode = 1;
    } finally {
      VoiceConnections.release(servers.phonon, client);
    }
  }
  VoiceConnections.closeIdle();
}
