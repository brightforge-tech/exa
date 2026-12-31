import 'dart:async';

import 'package:exa_voice/exa_voice.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'turn_end.dart';

/// The recogniser calls, behind a seam so the timing rules can be tested
/// without a microphone.
abstract class RecognizerPort {
  bool get isListening;

  /// Starts one recognition session. [onWords] gets the words heard so far
  /// in this session, and whether the engine considers them final.
  Future<void> start(void Function(String words, bool isFinal) onWords);

  Future<void> stop();
}

/// Optional cleanup for recogniser ports that hold an audio route between
/// [RecognizerPort.start] and [RecognizerPort.stop] calls. Kept separate so
/// ports with nothing to release do not have to implement it.
abstract class RecognizerCleanup {
  Future<void> finish();
}

/// Optional, for ports whose engine may still be busy with a sentence when
/// the turn ends on it. [settle] says that the words delivered so far have
/// been used: only what is added to them is news.
abstract class RecognizerSettle {
  void settle();
}

class SpeechToTextPort implements RecognizerPort, RecognizerCleanup {
  SpeechToTextPort(this._stt, {this.onDevice = false});

  final SpeechToText _stt;
  final bool onDevice;
  bool _speakerRoute = false;

  Future<void> _beginSpeakerRoute() async {
    if (_speakerRoute) return;
    _speakerRoute = true;
    await const ExaVoice().beginSpeakerAudio();
  }

  Future<void> _endSpeakerRoute() async {
    if (!_speakerRoute) return;
    _speakerRoute = false;
    await const ExaVoice().endSpeakerAudio();
  }

  @override
  bool get isListening => _stt.isListening;

  @override
  Future<void> start(void Function(String words, bool isFinal) onWords) async {
    await _beginSpeakerRoute();
    try {
      await _stt.listen(
        onResult: (r) => onWords(r.recognizedWords, r.finalResult),
        listenOptions: SpeechListenOptions(
          onDevice: onDevice,
          partialResults: true,
          listenMode: ListenMode.dictation,
          // As long as the engine allows: ending the turn is decided here,
          // by [UtteranceListener.endSilence], not by the engine.
          pauseFor: const Duration(seconds: 30),
          listenFor: const Duration(seconds: 120),
        ),
      );
    } catch (_) {
      await _endSpeakerRoute();
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _stt.stop();
    } finally {
      await _endSpeakerRoute();
    }
  }

  @override
  Future<void> finish() => _endSpeakerRoute();
}

/// Hears one whole thing the user says, however many breaths it takes.
///
/// Android's recogniser ends its session at the first short pause - often
/// under a second, whatever `pauseFor` asks for - and treating that as the
/// end of the turn cut people off mid-sentence. So the session is restarted
/// whenever the engine stops, the words from every session are kept, and
/// the turn ends only after [endSilence] with no new words.
class UtteranceListener {
  UtteranceListener(
    this._recognizer, {
    this.endSilence = const Duration(milliseconds: 2500),
    this.noSpeech = const Duration(seconds: 8),
    this.maxLength = const Duration(seconds: 90),
    this.pollEvery = const Duration(milliseconds: 250),
    this.restartAfter = const Duration(milliseconds: 300),
  });

  final RecognizerPort _recognizer;

  /// Quiet after the last new word that ends the turn.
  final Duration endSilence;

  /// How long to wait for the first word before giving up.
  final Duration noSpeech;

  /// A hard ceiling on one turn.
  final Duration maxLength;

  final Duration pollEvery;
  final Duration restartAfter;

  Completer<String?>? _done;
  bool _cancelled = false;

  /// Listens until the user has finished, and returns what they said - or
  /// null when they said nothing. [onWords] sees the text as it grows.
  /// [initial] is what they already said - the words that interrupted Exa -
  /// and the turn carries on from it if they keep talking.
  ///
  /// [soundsComplete] may end the turn before the engine calls the sentence
  /// final: [quickSilence] after the last change, when it says yes.
  Future<String?> listen({
    String? initial,
    void Function(String text)? onWords,
    void Function(String text)? onStablePartial,
    bool Function(String text)? fastFinal,
    bool Function(String text)? needsMoreTime,
    Duration? finalSilence,
    Duration? noSpeechFor,
    bool Function(String text)? soundsComplete,
    Duration quickSilence = TurnEnd.quickPause,
  }) async {
    _cancelled = false;
    final done = Completer<String?>();
    _done = done;
    var banked = initial?.trim() ?? '';
    var current = '';
    var restarting = false;
    Timer? quiet;
    Timer? stable;
    Timer? poll;
    Timer? ceiling;

    String text() => _join(banked, current);

    void finish() {
      if (done.isCompleted) return;
      quiet?.cancel();
      poll?.cancel();
      ceiling?.cancel();
      final heard = text().trim();
      if (current.isNotEmpty && _recognizer is RecognizerSettle) {
        (_recognizer as RecognizerSettle).settle();
      }
      done.complete(heard.isEmpty ? null : heard);
    }

    void armQuiet({bool isFinal = false}) {
      quiet?.cancel();
      final words = text().trim();
      // Keep the full pause budget for partial and unfinished phrases,
      // even when the recognizer has marked a segment final.
      var delay = endSilence;
      if (words.isEmpty) {
        delay = noSpeechFor ?? noSpeech;
      } else if (isFinal && needsMoreTime?.call(words) != true) {
        delay = fastFinal?.call(words) == true
            ? const Duration(milliseconds: 200)
            : finalSilence ?? endSilence;
      } else if (!isFinal && soundsComplete?.call(words) == true) {
        delay = quickSilence;
      }
      quiet = Timer(delay, finish);
    }

    void onResult(String words, bool isFinal) {
      if (done.isCompleted) return;
      final changed = words != current;
      current = words;
      if (isFinal) {
        // Kept now: the next session starts from nothing.
        banked = _join(banked, current);
        current = '';
      }
      if (changed || isFinal) {
        stable?.cancel();
        if (!isFinal && onStablePartial != null && current.isNotEmpty) {
          stable = Timer(const Duration(milliseconds: 150), () {
            if (!done.isCompleted) onStablePartial(text());
          });
        }
        onWords?.call(text());
        if (!done.isCompleted) armQuiet(isFinal: isFinal);
      }
    }

    Future<void> startSession() async {
      try {
        await _recognizer.start(onResult);
      } catch (_) {
        // A refused start is retried by the poll, within the same limits.
      }
    }

    armQuiet(isFinal: banked.isNotEmpty);
    ceiling = Timer(maxLength, finish);
    await startSession();
    poll = Timer.periodic(pollEvery, (_) async {
      if (done.isCompleted || restarting || _recognizer.isListening) return;
      // The engine stopped on its own - a pause, not the end of the turn.
      restarting = true;
      if (current.isNotEmpty) {
        banked = _join(banked, current);
        current = '';
      }
      await Future<void>.delayed(restartAfter);
      if (!done.isCompleted && !_cancelled) await startSession();
      restarting = false;
    });

    final heard = await done.future;
    // Also reached through [cancel], which completes without [finish].
    stable?.cancel();
    quiet?.cancel();
    poll.cancel();
    ceiling.cancel();
    try {
      if (_recognizer.isListening) {
        try {
          await _recognizer.stop();
        } catch (_) {}
      }
    } finally {
      // Even when the engine stopped itself at a pause, the listener may be
      // ending here via silence, cancel or a ceiling: let the port release
      // its audio route in every case.
      if (_recognizer is RecognizerCleanup) {
        await (_recognizer as RecognizerCleanup).finish();
      }
    }
    _done = null;
    return _cancelled ? null : heard;
  }

  /// Ends the turn now and discards it.
  void cancel() {
    _cancelled = true;
    final done = _done;
    if (done != null && !done.isCompleted) done.complete(null);
  }

  static String _join(String a, String b) {
    final left = a.trim();
    final right = b.trim();
    if (left.isEmpty) return right;
    if (right.isEmpty) return left;
    return '$left $right';
  }
}
