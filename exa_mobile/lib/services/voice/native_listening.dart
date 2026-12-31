import 'dart:async';

import 'package:exa_voice/exa_voice.dart';

import 'utterance_listener.dart';

/// The phone's own streaming recogniser, on the microphone that heard
/// "Hey Exa".
///
/// The microphone stays open for the whole conversation, so nothing said
/// between turns - while Exa thinks, or the moment it stops speaking - is
/// lost: words that arrive while no one is listening are kept and handed to
/// the next [start]. The exception is [discard], for speech that overlapped
/// something that must not be answered early, such as an approval prompt.
class NativeListening implements RecognizerPort, RecognizerSettle {
  NativeListening(
    this.session,
    Stream<AsrEvent> events, {
    Future<void> Function(int session)? renew,
    Future<void> Function(int session)? release,
    Duration renewEvery = const Duration(seconds: 20),
    this.removeWake = true,
  }) : _onClose = release {
    _sub = events.listen(_on);
    _renewal = Timer.periodic(renewEvery, (_) => renew?.call(session));
  }

  /// `--dart-define=EXA_NATIVE_ASR=false` hands the microphone back to
  /// Android's recogniser after the wake word, as before.
  static const enabled = bool.fromEnvironment(
    'EXA_NATIVE_ASR',
    defaultValue: true,
  );

  /// Takes the microphone, or joins the session "Hey Exa" already started.
  /// Null when the model or the microphone is unavailable.
  static Future<NativeListening?> open([
    ExaVoice voice = const ExaVoice(),
  ]) async {
    if (!await voice.hasNativeAsr()) return null;
    if (!enabled) {
      // "Hey Exa" may already have started transcribing: let go of the
      // microphone so Android's recogniser can have it.
      final id = await voice.beginListening();
      if (id > 0) await voice.endListening(id);
      return null;
    }
    return _open(voice);
  }

  static Future<NativeListening?> practice(
    ExaVoice voice, {
    bool removeWake = true,
  }) async {
    // Never attach an event sink over another conversation. The native
    // service queues events for this new session until we subscribe.
    final id = await voice.beginPractice();
    return id <= 0
        ? null
        : _open(voice, practiceId: id, removeWake: removeWake);
  }

  static Future<NativeListening?> _open(
    ExaVoice voice, {
    int? practiceId,
    bool removeWake = true,
  }) async {
    // Listen before asking, so nothing sent in between is dropped: the
    // controller holds events until the session subscribes.
    final events = StreamController<AsrEvent>();
    final sub = voice.transcripts.listen(events.add);
    final id = practiceId ?? await voice.beginListening();
    if (id <= 0) {
      await sub.cancel();
      return null;
    }
    return NativeListening(
      id,
      events.stream,
      renew: voice.renewListening,
      release: (session) async {
        await sub.cancel();
        await voice.endListening(session);
      },
      removeWake: removeWake,
    );
  }

  final int session;

  /// Whether a leading "Hey Exa" is treated as a wake phrase and removed.
  /// Dictation disables this so the spoken words are kept literally.
  final bool removeWake;
  final Future<void> Function(int session)? _onClose;
  late final StreamSubscription<AsrEvent> _sub;
  late final Timer _renewal;

  void Function(String words, bool isFinal)? _handler;
  final _backlog = <(String, bool)>[];
  int _segment = -1;
  bool _segmentOpen = false;
  int? _dropped;

  /// The words last delivered from the open sentence, and those of a
  /// sentence whose turn has already been taken (see [settle]).
  String _latest = '';
  ({int segment, List<String> words})? _settled;
  bool _closed = false;

  final _failure = Completer<void>();

  /// Completes if the recogniser could not start for this session.
  Future<void> get failed => _failure.future;

  @override
  bool get isListening => _handler != null && !_closed;

  void _on(AsrEvent event) {
    if (_closed || event.session != session) return;
    if (event.error) {
      if (!_failure.isCompleted) _failure.complete();
      return;
    }
    if (event.segment == _dropped) return;
    _segment = event.segment;
    final text = removeWake ? stripWake(event.text) : event.text.trim();
    _segmentOpen = !event.isFinal && text.isNotEmpty;
    if (text.isEmpty) return;
    _latest = text;
    final settled = _settled;
    final news = settled != null && settled.segment == event.segment
        ? _added(settled.words, text)
        : text;
    if (news.isEmpty) return;
    final handler = _handler;
    if (handler != null) {
      handler(news, event.isFinal);
    } else {
      _backlog.add((news, event.isFinal));
    }
  }

  /// The open sentence has been taken as a turn before it was final. Its
  /// final text is on its way and is not said twice; anything the user adds
  /// to it is passed on alone.
  @override
  void settle() {
    if (!_segmentOpen) return;
    _settled = (segment: _segment, words: _split(_latest));
  }

  static List<String> _split(String text) => text.trim().split(RegExp(r'\s+'));

  static String _bare(String word) =>
      word.toLowerCase().replaceAll(RegExp(r"[^\p{L}\p{N}]", unicode: true), '');

  /// What [text] adds to the words already [used]. A final that only spells
  /// them differently adds nothing.
  static String _added(List<String> used, String text) {
    final words = _split(text);
    if (words.length <= used.length) return '';
    var same = 0;
    while (same < used.length && _bare(words[same]) == _bare(used[same])) {
      same++;
    }
    return words.skip(same).join(' ');
  }

  @override
  Future<void> start(void Function(String words, bool isFinal) onWords) async {
    if (_closed) return;
    _handler = onWords;
    final pending = List.of(_backlog);
    _backlog.clear();
    for (final (text, isFinal) in pending) {
      if (_handler != onWords) return;
      onWords(text, isFinal);
    }
  }

  @override
  Future<void> stop() async => _handler = null;

  /// Forgets what was heard since the last [stop], including the rest of a
  /// sentence still being spoken.
  void discard() {
    _backlog.clear();
    if (_segmentOpen) _dropped = _segment;
    _segmentOpen = false;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _handler = null;
    _backlog.clear();
    _renewal.cancel();
    await _sub.cancel();
    await _onClose?.call(session);
  }

  static final _wakePrefix = RegExp(
    r"^\s*(?:(?:hey|hi|hay|ok(?:ay)?)[\s,]+(?:exa|exo|exe|eksa|ekza|exah|"
    r"axa|extra|ecsa|excel|exel)|exa|axa)\b[\s,.!?]*",
    caseSensitive: false,
  );

  /// "Hey Exa, what's next?" is "What's next?". The phrase on its own is
  /// kept: in the middle of an answer it means "wait".
  /// Whether [text] is nothing but the wake phrase: "Hey, Exa." - the
  /// user calling for attention, with the request still to come.
  static bool isWakeOnly(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return false;
    return trimmed.replaceFirst(_wakePrefix, '').trim().isEmpty;
  }

  static String stripWake(String text) {
    final rest = text.replaceFirst(_wakePrefix, '');
    if (rest.trim().isEmpty) return text.trim();
    return rest.length == text.length
        ? text.trim()
        : rest[0].toUpperCase() + rest.substring(1).trim();
  }
}
