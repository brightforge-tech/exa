import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tts/flutter_tts.dart';

import 'phonon_playback.dart';
import 'voice_preferences.dart';
import 'voice_servers.dart';

/// Use Android speech by default and when an opted-in server is unreachable.
class SpeechOutput {
  SpeechOutput({FlutterTts? tts, Future<VoiceServers?> Function()? servers,
      PhononPlayback Function()? playback})
      : _tts = tts ?? FlutterTts(),
        _servers = servers ?? VoicePreferences.read,
        _playback = playback ?? PhononPlayback.new;

  final FlutterTts _tts;
  final Future<VoiceServers?> Function() _servers;
  final PhononPlayback Function() _playback;
  PhononPlayback? _current;
  bool _ready = false;
  bool _speaking = false;
  int _generation = 0;

  /// The most characters read aloud from one reply. A long reply (a digest,
  /// a list of twenty tasks) is a screen's worth of text, and listening to
  /// all of it is worse than glancing at it.
  static const maxSpokenChars = 1200;

  bool get isSpeaking => _speaking;

  Future<void> _ensureReady() async {
    if (_ready) return;
    // The session needs a reliable playback boundary for mic handover.
    await _tts.awaitSpeakCompletion(true);
    await _tts.setSpeechRate(0.5);
    await _tts.setPitch(1.0);
    _ready = true;
  }

  /// Reads [text] aloud and completes when it has been spoken (or stopped).
  /// Returns false when there was nothing to say or the engine failed.
  Future<bool> speak(String text) async {
    final spoken = forSpeech(text);
    if (spoken.isEmpty) return false;
    final generation = ++_generation;
    try {
      await _halt();
      if (generation != _generation) return false;
      _speaking = true;
      final servers = await _servers();
      if (generation != _generation) return false;
      if (servers != null) {
        final playback = _current = _playback();
        final result = await playback.play(servers, spoken);
        if (generation != _generation) return false;
        _current = null;
        if (result != PlaybackResult.unavailable) {
          return result == PlaybackResult.complete;
        }
      }
      await _ensureReady();
      if (generation != _generation) return false;
      final result = await _tts.speak(spoken);
      return generation == _generation && result == 1;
    } catch (_) {
      return false;
    } finally {
      if (generation == _generation) _speaking = false;
    }
  }

  Future<void> stop() {
    _generation++;
    _speaking = false;
    return _halt();
  }

  Future<void> _halt() async {
    final playback = _current;
    _current = null;
    await playback?.stop();
    if (!_ready) return;
    try {
      await _tts.stop();
    } catch (_) {
      // Nothing playing is not an error worth surfacing.
    }
  }

  /// A reply written for a screen, rewritten to be heard: no markdown, no
  /// addresses read out character by character, bullets as pauses, and a
  /// long reply cut at a sentence with a pointer to the rest.
  static String forSpeech(String text) {
    var out = text
        .replaceAll(RegExp(r'```.*?```', dotAll: true), ' ')
        .replaceAll(RegExp(r'https?://\S+'), 'a link')
        .replaceAll(RegExp(r'[*_`#>|]+'), '')
        .replaceAll(RegExp(r'^\s*[-•]\s+', multiLine: true), '')
        .replaceAll(RegExp(r'^\s*\d+[.)]\s+', multiLine: true), '');
    final lines = [
      for (final line in out.split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    // A line that does not end a sentence still needs a pause after it.
    out = lines
        .map((line) => RegExp(r'[.!?:;,]$').hasMatch(line) ? line : '$line.')
        .join(' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (out.length <= maxSpokenChars) return out;
    final cut = out.substring(0, maxSpokenChars);
    final lastStop = cut.lastIndexOf(RegExp(r'[.!?]\s'));
    final space = cut.lastIndexOf(' ');
    final head = lastStop > maxSpokenChars ~/ 2
        ? cut.substring(0, lastStop + 1)
        : '${space > 0 ? cut.substring(0, space) : cut}...';
    return '$head The rest is on your screen.';
  }

  void dispose() {
    unawaited(stop());
  }
}

final speechOutputProvider = Provider<SpeechOutput>((ref) {
  final output = SpeechOutput();
  ref.onDispose(output.dispose);
  return output;
});
