import 'dart:async';

import 'package:clock/clock.dart';

import '../../agent/services/tool_progress.dart';
import 'barge_in_playback.dart';
import 'utterance_listener.dart';

/// When Exa speaks up while it works, and how often.
class ProgressTiming {
  const ProgressTiming({
    this.firstLine = const Duration(milliseconds: 1500),
    this.noTool = const Duration(seconds: 4),
    this.betweenLines = const Duration(seconds: 4),
    this.stillWorking = const [Duration(seconds: 8), Duration(seconds: 20)],
    this.unheard = const Duration(milliseconds: 400),
    this.finishLine = const Duration(milliseconds: 2500),
    this.echo = const Duration(seconds: 2),
    this.tick = const Duration(milliseconds: 100),
  });

  /// Nothing is said before this: a quick answer needs no introduction.
  final Duration firstLine;

  /// With no tool started by now, a plain "One moment."
  final Duration noTool;

  /// Quiet between one line and the next.
  final Duration betweenLines;

  /// Quiet before "Still working on it", the second time longer.
  final List<Duration> stillWorking;

  /// A line this young when the answer arrives has hardly been heard yet,
  /// so it is dropped rather than waited for.
  final Duration unheard;

  /// The longest an answer waits for the end of a line.
  final Duration finishLine;

  /// How long after a line its echo may still reach the recogniser.
  final Duration echo;

  final Duration tick;
}

/// Says what Exa is doing while the user waits for one spoken request.
///
/// The lines come from the tools that really start ([ToolProgress]), not
/// from the model: its private reasoning is unchecked, may be wrong and
/// may hold things that should not be said aloud. They cost no model time.
/// At most [maxLines] per request, none twice, and never while the user is
/// talking or being asked to approve something.
class SpokenProgress {
  SpokenProgress({
    required this._speak,
    required this._stopSpeaking,
    required this._userTalking,
    this.aloud = true,
    this.onChanged,
    this.timing = const ProgressTiming(),
  }) : _started = clock.now() {
    if (aloud) _ticker = Timer.periodic(timing.tick, (_) => _consider());
  }

  static const maxLines = 3;
  static const waiting = 'One moment.';
  static const still = 'Still working on it.';

  final Future<bool> Function(String line) _speak;
  final Future<void> Function() _stopSpeaking;
  final bool Function() _userTalking;

  /// Off leaves only [status], for the screen.
  final bool aloud;
  final void Function()? onChanged;
  final ProgressTiming timing;

  final DateTime _started;
  Timer? _ticker;
  bool _closed = false;
  bool _paused = false;

  final _said = <String>{};
  int _count = 0;
  int _stills = 0;
  String? _pending;

  String? _line;
  DateTime? _lineAt;
  DateTime? _quietSince;
  Future<void>? _playing;

  /// What Exa is doing, for the screen; null before the first tool.
  String? get status => _status;
  String? _status;

  bool get isSpeaking => _playing != null;

  /// The line whose echo the microphone may be hearing now, or null.
  String? get audible {
    if (_playing != null) return _line;
    final since = _quietSince;
    return since != null && clock.now().difference(since) < timing.echo
        ? _line
        : null;
  }

  /// A tool has started.
  void toolStarted(String toolName) {
    if (_closed) return;
    final line = ToolProgress.lineFor(toolName);
    _status = line;
    onChanged?.call();
    if (ToolProgress.isSilent(toolName)) {
      unawaited(stop());
      return;
    }
    // The newest step is the one worth hearing about.
    _pending = _said.contains(line) ? null : line;
  }

  void _consider() {
    if (_closed || _paused || _playing != null) return;
    if (_count >= maxLines) {
      _ticker?.cancel();
      return;
    }
    if (_userTalking()) return;
    final now = clock.now();
    final waited = now.difference(_started);
    final quiet = now.difference(_quietSince ?? _started);
    final pending = _pending;
    if (pending != null) {
      final ready = _count == 0
          ? waited >= timing.firstLine
          : quiet >= timing.betweenLines;
      if (ready) _say(pending);
    } else if (_count == 0) {
      if (waited >= timing.noTool) _say(waiting);
    } else if (_stills < timing.stillWorking.length &&
        quiet >= timing.stillWorking[_stills]) {
      _stills++;
      _say(still);
    }
  }

  void _say(String line) {
    _pending = null;
    _said.add(line);
    _count++;
    _line = line;
    _lineAt = clock.now();
    late final Future<void> playing;
    playing = _play(line).whenComplete(() {
      if (!identical(_playing, playing)) return;
      _playing = null;
      _quietSince = clock.now();
    });
    _playing = playing;
  }

  Future<void> _play(String line) async {
    try {
      await _speak(line);
    } catch (_) {
      // The answer is what matters; it has its own fallback voice.
    }
  }

  Future<void> _silence() async {
    if (_playing == null) return;
    _playing = null;
    _quietSince = clock.now();
    try {
      await _stopSpeaking();
    } catch (_) {}
  }

  Future<void> _letFinish() async {
    final playing = _playing;
    if (playing == null) return;
    final age = clock.now().difference(_lineAt!);
    if (age >= timing.unheard) {
      await playing.timeout(timing.finishLine, onTimeout: () {});
    }
    if (identical(_playing, playing)) await _silence();
  }

  /// Exa is about to ask for approval: nothing more is said until
  /// [resume], and a line under way gets to end first.
  Future<void> pause() async {
    _paused = true;
    await _letFinish();
  }

  void resume() {
    _paused = false;
    // The question broke the silence, so the wait counts from here.
    _quietSince = clock.now();
  }

  /// The user started talking: give them the floor.
  void yieldFloor() => unawaited(_silence());

  void _close() {
    _closed = true;
    _pending = null;
    _ticker?.cancel();
  }

  /// The answer is ready. Completes when it may be spoken.
  Future<void> finish() async {
    _close();
    await _letFinish();
  }

  /// The request was dropped or replaced: silent at once.
  Future<void> stop() async {
    _close();
    await _silence();
  }
}

/// The recogniser with Exa's own progress lines taken out of what it hears.
///
/// The microphone stays open while Exa works, so a correction is heard at
/// once. Without this, "Checking your schedule" coming back through the
/// speaker would be taken for one. Echo cancellation removes most of it;
/// this handles what is left, and mishearings of it.
class ProgressEchoFilter implements RecognizerPort, RecognizerSettle {
  ProgressEchoFilter(
    this._inner, {
    required this._audible,
    required this._isCommand,
  });

  final RecognizerPort _inner;
  final String? Function() _audible;
  final bool Function(String words) _isCommand;

  /// The line the sentence being heard overlapped. Kept until that sentence
  /// ends: each update repeats it from the start, echo included.
  String? _over;

  @override
  bool get isListening => _inner.isListening;

  @override
  Future<void> start(void Function(String words, bool isFinal) onWords) {
    _over = null;
    return _inner.start((words, isFinal) {
      final line = _over = _audible() ?? _over;
      if (isFinal) _over = null;
      final kept =
          line == null ? words : withoutEcho(words, line, isCommand: _isCommand);
      if (kept != null) onWords(kept, isFinal);
    });
  }

  @override
  Future<void> stop() => _inner.stop();

  @override
  void settle() {
    final inner = _inner;
    if (inner is RecognizerSettle) (inner as RecognizerSettle).settle();
  }

  /// What the user said in [heard] while Exa said [line], or null when it
  /// was only Exa. A short command counts by itself; anything else needs
  /// two words Exa was not saying, as when talking over a reply.
  static String? withoutEcho(
    String heard,
    String line, {
    required bool Function(String words) isCommand,
  }) {
    if (BargeInPlayback.isEcho(heard, line)) return null;
    final words = heard.trim().split(RegExp(r'\s+'));
    var echoed = 0;
    while (echoed < words.length &&
        BargeInPlayback.isEchoWord(words[echoed], line)) {
      echoed++;
    }
    // One matching word may well be the user's own.
    final rest = (echoed >= 2 ? words.skip(echoed) : words).join(' ');
    if (isCommand(rest)) return rest;
    return BargeInPlayback.newWords(rest, line) >= 2 ? rest : null;
  }
}
