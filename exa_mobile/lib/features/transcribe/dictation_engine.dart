import 'dart:async';

import 'package:exa_voice/exa_voice.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

import '../../services/voice/native_listening.dart';

/// One update from a dictation engine, already assembled into document
/// segments.
///
/// A [DictationPartial] replaces the live words of the segment being spoken;
/// a [DictationFinal] finishes that segment and should be appended to the
/// document, with the next partial starting a new segment.
sealed class DictationEvent {
  const DictationEvent(this.text);

  final String text;
}

final class DictationPartial extends DictationEvent {
  const DictationPartial(super.text);
}

final class DictationFinal extends DictationEvent {
  const DictationFinal(super.text);
}

/// A recognizer that can feed a continuous dictation document.
abstract interface class DictationSource {
  /// Starts listening and reports events until [stop] or [onFailed].
  ///
  /// Returns false when the source could not start (missing model,
  /// permission, initialization failure). [onFailed] reports an engine that
  /// stopped unexpectedly after a successful start.
  Future<bool> start({
    required void Function(DictationEvent event) onEvent,
    required void Function() onFailed,
  });

  /// Ends listening and releases the microphone. Idempotent.
  Future<void> stop();
}

typedef DictationSourceFactory = Future<DictationSource?> Function();

/// The bundled model recognizer: one streaming model for live words
/// and finished sentences, in an isolated practice session so it never joins a live
/// conversation. It feeds one continuous session, which means segments never
/// vanish when Android's recognizer would otherwise restart.
class NativeDictationSource implements DictationSource {
  NativeDictationSource._(this._mic);

  final NativeListening _mic;
  bool _stopped = false;

  static Future<NativeDictationSource?> open({
    ExaVoice voice = const ExaVoice(),
  }) async {
    if (!NativeListening.enabled) return null;
    try {
      if (!await voice.hasNativeAsr()) return null;
      final mic = await NativeListening.practice(voice, removeWake: false);
      return mic == null ? null : NativeDictationSource._(mic);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> start({
    required void Function(DictationEvent event) onEvent,
    required void Function() onFailed,
  }) async {
    if (_stopped) return false;
    try {
      unawaited(
        _mic.failed.then((_) {
          if (!_stopped) onFailed();
        }),
      );
      await _mic.start((text, isFinal) {
        if (_stopped) return;
        final words = text.trim();
        if (words.isEmpty) return;
        onEvent(isFinal ? DictationFinal(words) : DictationPartial(words));
      });
      return !_stopped;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    try {
      await _mic.close();
    } catch (_) {
      // The session may already have been released.
    }
  }
}

/// How a platform result should be interpreted for dictation.
///
/// `intermediate` is Android's `onPartialResults` with `final_result=true`:
/// Google's on-device recognizers use it for a finalized sentence even though
/// speech_to_text doesn't mark it as `finalResult`.
enum SpeechRecognitionKind { partial, intermediate, finalResult }

/// Thin seam over speech_to_text so segment assembly can be tested without
/// platform channels.
abstract class SpeechToTextDriver {
  bool get isListening;

  Future<bool> initialize({
    required void Function(String status) onStatus,
    required void Function() onError,
  });

  Future<void> listen(
    void Function(String words, SpeechRecognitionKind kind) onResult,
  );

  Future<void> stop();

  Future<void> cancel();
}

class PluginSpeechToTextDriver implements SpeechToTextDriver {
  final SpeechToText _speech = SpeechToText();

  @override
  bool get isListening => _speech.isListening;

  @override
  Future<bool> initialize({
    required void Function(String status) onStatus,
    required void Function() onError,
  }) => _speech.initialize(onStatus: onStatus, onError: (_) => onError());

  @override
  Future<void> listen(
    void Function(String words, SpeechRecognitionKind kind) onResult,
  ) async {
    await _speech.listen(
      onResult: (result) {
        final kind = switch (result.resultTypeValue) {
          ResultType.partial => SpeechRecognitionKind.partial,
          ResultType.intermediate => SpeechRecognitionKind.intermediate,
          ResultType.finalResult => SpeechRecognitionKind.finalResult,
        };
        onResult(result.recognizedWords, kind);
      },
      listenOptions: SpeechListenOptions(
        partialResults: true,
        listenMode: ListenMode.dictation,
        // Generous pause; the source auto-restarts anyway, so this just
        // reduces churn.
        pauseFor: const Duration(seconds: 8),
      ),
    );
  }

  @override
  Future<void> stop() => _speech.stop();

  @override
  Future<void> cancel() => _speech.cancel();
}

/// Fallback dictation engine over Android's speech recognizer.
///
/// The platform can finish a sentence in a `final_result=true` partial
/// (`intermediate`), send an empty final, reset its hypothesis mid-session
/// after a pause, or end a session and immediately accept a new one. The
/// source therefore:
/// - treats `partial` as a revision of the live segment and `intermediate` /
///   `finalResult` as finished segments,
/// - banks a live segment when the engine stops, errors, or starts a divergent
///   hypothesis after a pause,
/// - restarts the engine while the user still wants to record, keeping all
///   finished segments in the document.
class SpeechToTextDictationSource implements DictationSource {
  SpeechToTextDictationSource({
    SpeechToTextDriver? driver,
    this.restartDelay = const Duration(milliseconds: 250),
    this.resetGap = const Duration(milliseconds: 1200),
    DateTime Function()? clock,
  }) : _driver = driver ?? PluginSpeechToTextDriver(),
       _clock = clock ?? DateTime.now;

  final SpeechToTextDriver _driver;
  final Duration restartDelay;
  final Duration resetGap;
  final DateTime Function() _clock;

  bool _initialized = false;
  bool _active = false;
  bool _wantListening = false;
  int _epoch = 0;
  int _sessionToken = 0;
  int _startFailures = 0;
  int _restartSeq = 0;
  int _restartPendingToken = 0;

  void Function(DictationEvent event)? _onEvent;
  void Function()? _onFailed;

  // Segments finalized in the current listen session, and the live partial
  // of the segment currently being spoken.
  final List<String> _sessionFinals = [];
  List<String> _previousFinals = [];
  String _current = '';
  DateTime _lastChange = DateTime.fromMillisecondsSinceEpoch(0);
  bool _sessionSawResult = false;

  // Cross-session dedupe for a late final delivered by the previous session.
  String _lastFinal = '';
  DateTime _lastFinalAt = DateTime.fromMillisecondsSinceEpoch(0);

  static final _wordPattern = RegExp(r"[\w']+");

  bool _isCurrent(int epoch) => _active && _wantListening && epoch == _epoch;

  @override
  Future<bool> start({
    required void Function(DictationEvent event) onEvent,
    required void Function() onFailed,
  }) async {
    if (_active) return true;
    _onEvent = onEvent;
    _onFailed = onFailed;
    _active = true;
    _wantListening = true;
    _startFailures = 0;
    _restartPendingToken = 0;
    _restartSeq++;
    final epoch = ++_epoch;
    _resetSession();

    if (!_initialized) {
      bool ok = false;
      try {
        ok = await _driver.initialize(onStatus: _onStatus, onError: _onError);
      } catch (_) {
        ok = false;
      }
      if (!_isCurrent(epoch)) return false;
      if (!ok) {
        _active = false;
        _wantListening = false;
        _onEvent = null;
        _onFailed = null;
        return false;
      }
      _initialized = true;
    }
    if (!_isCurrent(epoch)) return false;
    await _beginListen(epoch);
    return _isCurrent(epoch);
  }

  @override
  Future<void> stop() async {
    // The controller commits the live partial itself when Stop is pressed.
    // Remember it here without emitting so a synthesized final that
    // speech_to_text delivers after stop (its finalTimeout timer) is ignored
    // as a replay when the next listen session starts.
    _rememberStoppedCurrent();
    _active = false;
    _wantListening = false;
    _epoch++;
    _sessionToken++;
    _restartPendingToken = 0;
    _restartSeq++;
    _onEvent = null;
    _onFailed = null;
    if (_initialized) {
      try {
        await _driver.stop();
      } catch (_) {
        // Stopping an already-ended session is harmless.
      }
    }
  }

  void _rememberStoppedCurrent() {
    final text = _current.trim();
    if (text.isEmpty) return;
    _current = '';
    _sessionFinals.add(text);
    _lastFinal = text;
    _lastFinalAt = _clock();
    _sessionSawResult = true;
  }

  void _resetSession() {
    _previousFinals = List.of(_sessionFinals);
    _sessionFinals.clear();
    _current = '';
    _lastChange = _clock();
    _sessionSawResult = false;
  }

  Future<void> _beginListen(int epoch) async {
    if (!_isCurrent(epoch)) return;
    final token = ++_sessionToken;
    _resetSession();
    try {
      await _driver.listen((words, kind) {
        if (!_isCurrent(epoch) || token != _sessionToken) return;
        _handleResult(words, kind);
      });
      if (!_isCurrent(epoch) || token != _sessionToken) return;
      _startFailures = 0;
    } catch (_) {
      if (!_isCurrent(epoch) || token != _sessionToken) return;
      _startFailures++;
      if (_startFailures >= 5) {
        _fail();
      } else {
        _scheduleRestart(epoch);
      }
    }
  }

  void _onStatus(String status) {
    if (!_isCurrent(_epoch)) return;
    if (status == 'done' || status == 'notListening') {
      // The session is over. Bank any words that never got a final (Google's
      // on-device recognizer often ends with an empty onResults) before the
      // next session starts with a fresh hypothesis.
      _commitCurrent();
      _scheduleRestart(_epoch);
    }
  }

  void _onError() {
    if (!_isCurrent(_epoch)) return;
    // An error commonly just ends the session; the restart banks whatever
    // partial was showing before starting fresh.
    _scheduleRestart(_epoch);
  }

  void _scheduleRestart(int epoch) {
    if (!_isCurrent(epoch) || _restartPendingToken != 0) return;
    final timerToken = ++_restartSeq;
    _restartPendingToken = timerToken;
    unawaited(
      Future<void>.delayed(restartDelay).then((_) async {
        if (_restartPendingToken != timerToken) return;
        _restartPendingToken = 0;
        if (!_isCurrent(epoch)) return;
        // The plugin must finish the previous session before listen() again.
        if (_driver.isListening) return;
        _commitCurrent();
        await _beginListen(epoch);
      }),
    );
  }

  void _fail() {
    _commitCurrent();
    _active = false;
    _wantListening = false;
    _epoch++;
    _sessionToken++;
    _restartPendingToken = 0;
    _restartSeq++;
    final failed = _onFailed;
    _onEvent = null;
    _onFailed = null;
    if (_initialized) {
      unawaited(_stopDriverQuietly());
    }
    failed?.call();
  }

  Future<void> _stopDriverQuietly() async {
    try {
      await _driver.stop();
    } catch (_) {
      // The failed session may already be gone.
    }
  }

  void _handleResult(String words, SpeechRecognitionKind kind) {
    final text = words.trim();
    switch (kind) {
      case SpeechRecognitionKind.partial:
        _handlePartial(text);
      case SpeechRecognitionKind.intermediate:
        _handleIntermediate(text);
      case SpeechRecognitionKind.finalResult:
        _handleFinalResult(text);
    }
  }

  /// Removes segments already finalized in this session from a cumulative
  /// result. Matching ignores punctuation/case and allows a final to add
  /// punctuation around an earlier segment.
  String _relative(String words) {
    if (words.isEmpty) return '';
    if (_sessionFinals.isEmpty) return words;

    final prefixWords = <String>[];
    for (final segment in _sessionFinals) {
      for (final m in _wordPattern.allMatches(segment)) {
        prefixWords.add(m.group(0)!.toLowerCase());
      }
    }
    if (prefixWords.isEmpty) return words;

    final matches = _wordPattern.allMatches(words).toList();
    if (matches.length < prefixWords.length) return words;
    for (var i = 0; i < prefixWords.length; i++) {
      if (matches[i].group(0)!.toLowerCase() != prefixWords[i]) {
        return words;
      }
    }

    final lastMatch = matches[prefixWords.length - 1];
    final tail = words.substring(lastMatch.end);
    if (matches.length == prefixWords.length) {
      final leftover = tail.replaceAll(RegExp(r'[\s.,;:!?…—–-]+'), '');
      return leftover.isEmpty ? '' : words;
    }
    return tail.replaceFirst(RegExp(r'^[\s.,;:!?…—–-]+'), '').trim();
  }

  static bool _sameSegment(String a, String b) {
    final x = a.toLowerCase();
    final y = b.toLowerCase();
    return x.startsWith(y) || y.startsWith(x);
  }

  static List<String> _tokens(String text) => _wordPattern
      .allMatches(text)
      .map((m) => m.group(0)!.toLowerCase())
      .toList();

  static bool _sameTokens(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Whether [text] is a revision of the live partial (or its final form).
  bool _currentRelates(String text) {
    if (_current.isEmpty) return false;
    final a = _tokens(_current);
    final b = _tokens(text);
    if (a.isEmpty || b.isEmpty) return false;
    final shared = a.length < b.length ? a.length : b.length;
    for (var i = 0; i < shared; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// A late final from the previous listen session can be routed to the new
  /// listener by speech_to_text. Ignore it while it precedes new speech.
  bool _isPreviousSessionEcho(String text, DateTime now) {
    if (_sessionFinals.isNotEmpty) return false;
    if (now.difference(_lastFinalAt) > const Duration(seconds: 3)) return false;
    final incoming = _tokens(text);
    if (incoming.isEmpty) return false;
    if (_sameTokens(incoming, _tokens(_lastFinal))) return true;

    final expected = <String>[];
    for (final segment in _previousFinals) {
      expected.addAll(_tokens(segment));
    }
    if (expected.isNotEmpty && _sameTokens(incoming, expected)) return true;

    if (!_sessionSawResult) {
      for (final segment in _previousFinals) {
        if (_sameTokens(incoming, _tokens(segment))) return true;
      }
    }
    return false;
  }

  void _handlePartial(String words) {
    // Provisional text is the current utterance only; finalized segments do
    // not repeat at its front, so a new sentence may start with the same
    // words without being stripped.
    if (words.isEmpty) return;
    _sessionSawResult = true;
    final now = _clock();

    if (_current.isNotEmpty && words != _current) {
      final gap = now.difference(_lastChange);
      if (!_sameSegment(_current, words) && gap >= resetGap) {
        // The recognizer threw away its live hypothesis after a pause (or
        // reset mid-session). Keep the old sentence as a finished segment.
        _commitCurrent();
        _current = words;
        _lastChange = now;
        _emit(DictationPartial(words));
        return;
      }
    }
    if (_current == words) return;
    _current = words;
    _lastChange = now;
    _emit(DictationPartial(words));
  }

  void _handleIntermediate(String words) {
    if (words.isEmpty) return;
    final now = _clock();
    // Google's `final_result=true` partial is a finished utterance segment.
    // If the live partial is not already that utterance and it matches the
    // previous session's final, it's a late replay rather than new speech.
    if (!_currentRelates(words) && _isPreviousSessionEcho(words, now)) {
      return;
    }
    _finishSegment(words, now);
  }

  void _handleFinalResult(String words) {
    if (words.isEmpty) return;
    final now = _clock();
    // onResults carries the full session in some recognizers, so remove
    // segments already finalized through intermediate results.
    final rel = _relative(words);
    if (rel.isEmpty) {
      if (_currentRelates(words)) _finishSegment(words, now);
      return;
    }
    if (_currentRelates(rel)) {
      _finishSegment(rel, now);
      return;
    }
    if (_isPreviousSessionEcho(rel, now)) return;
    _finishSegment(rel, now);
  }

  void _finishSegment(String text, DateTime now) {
    _emit(DictationFinal(text));
    _sessionFinals.add(text);
    _lastFinal = text;
    _lastFinalAt = now;
    _sessionSawResult = true;
    _current = '';
  }

  void _commitCurrent() {
    final text = _current.trim();
    if (text.isEmpty) return;
    _current = '';
    _finishSegment(text, _clock());
  }

  void _emit(DictationEvent event) {
    _onEvent?.call(event);
  }
}
