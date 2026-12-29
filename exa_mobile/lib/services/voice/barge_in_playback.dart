import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../agent/orchestrator/local_schedule.dart';
import 'speech_output.dart';
import 'utterance_listener.dart';

enum InterruptKind {
  /// "Wait", "hold on", "Hey Exa": stop talking and listen.
  pause,

  /// "Stop", or "no" to an announcement: end the conversation.
  stop,

  /// A schedule correction, already rewritten as a complete request.
  correction,

  /// Anything else the user started saying. [Interruption.text] is what
  /// was heard so far; the turn continues from it.
  request,
}

class Interruption {
  const Interruption(this.kind, [this.text = '']);
  final InterruptKind kind;
  final String text;

  @override
  bool operator ==(Object other) =>
      other is Interruption && other.kind == kind && other.text == text;

  @override
  int get hashCode => Object.hash(kind, text);

  @override
  String toString() => 'Interruption($kind, $text)';
}

/// Speaks with the microphone open, so the user can talk over Exa.
///
/// Speech heard during playback only ever stops playback or becomes the
/// next turn, which goes through the normal pipeline - it never approves a
/// tool by itself, because approvals are asked for and answered separately.
/// Exa's own voice coming back through the microphone, and listening noises
/// ("yeah", "mm-hm"), do not interrupt.
class BargeInPlayback {
  BargeInPlayback(this._mic, this._speech);

  final RecognizerPort _mic;
  final SpeechOutput _speech;
  Completer<bool>? _stop;

  /// Stops listening for interruptions; [play] returns null.
  void cancel() {
    final stop = _stop;
    if (stop != null && !stop.isCompleted) stop.complete(false);
  }

  static String _words(String text) => text
      .toLowerCase()
      .replaceAll('’', "'")
      .replaceAll(RegExp(r"[^\p{L}\p{N}']+", unicode: true), ' ')
      .trim();

  static const _numbers = [
    'zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight',
    'nine', 'ten', 'eleven', 'twelve', 'thirteen', 'fourteen', 'fifteen',
    'sixteen', 'seventeen', 'eighteen', 'nineteen', 'twenty',
  ];

  /// [_words] as a recogniser writes them: Exa's text says "3:00 PM", the
  /// recogniser hears "three pm".
  static String _spoken(String text) => _words(text
      .replaceAllMapped(RegExp(r'\b(\d{1,2}):00\b'), (m) => m[1]!)
      .replaceAllMapped(RegExp(r'\b\d{1,2}\b'), (m) {
        final n = int.parse(m[0]!);
        return n < _numbers.length ? _numbers[n] : m[0]!;
      }));

  static const _stopWords = {
    'stop',
    'stop it',
    'stop listening',
    'stop talking',
    'be quiet',
    'quiet',
    'shut up',
    'enough',
    "that's enough",
  };

  /// Said to an announcement: not now, and end the conversation.
  static const _declines = {
    'no',
    'nope',
    'no thanks',
    'no thank you',
    'not now',
    'later',
    'maybe later',
    'not right now',
    'dismiss',
  };

  static const _pauses = {
    'wait',
    'wait a second',
    'hold on',
    'hang on',
    'pause',
    'one second',
    'hey exa',
    'hi exa',
    'exa',
  };

  /// Listening noises and lone approvals: neither interrupts.
  static const _backchannel = {
    'yes',
    'yeah',
    'yep',
    'yup',
    'ok',
    'okay',
    'sure',
    'right',
    'alright',
    'all right',
    'mm',
    'mhm',
    'mm hm',
    'mm hmm',
    'uh huh',
    'hmm',
    'huh',
    'uh',
    'um',
    'no',
    'cool',
    'great',
    'nice',
    'got it',
    'thanks',
    'thank you',
    'i see',
  };

  /// Whether [heard] is Exa's own voice coming back: every word of it in
  /// what is being said, or nearly every word of a longer stretch, since
  /// the recogniser mishears an echo as often as a person.
  static bool isEcho(String heard, String spoken) {
    final words = _spoken(heard);
    if (words.isEmpty) return true;
    final said = ' ${_spoken(spoken)} ';
    if (said.contains(' $words ')) return true;
    final list = words.split(' ');
    if (list.length < 3) return false;
    // Word breaks heard in other places: "to day" for "today".
    if (said.replaceAll(' ', '').contains(words.replaceAll(' ', ''))) {
      return true;
    }
    final vocabulary = said.trim().split(' ').toSet();
    final shared = list.where(vocabulary.contains).length;
    return shared / list.length >= 0.8;
  }

  /// What [heard], said over [spoken], asks for - or null to keep talking.
  static Interruption? classify(
    String heard,
    String spoken, {
    bool isFinal = false,
    bool allowSchedule = true,
    bool announcement = false,
  }) {
    final words = _words(heard);
    // Exa's own words first: a reply that says "wait" must not pause itself.
    if (words.isEmpty || isEcho(heard, spoken)) return null;
    if (_stopWords.contains(words)) {
      return const Interruption(InterruptKind.stop);
    }
    if (announcement && _declines.contains(words)) {
      return const Interruption(InterruptKind.stop);
    }
    if (_pauses.contains(words)) {
      return const Interruption(InterruptKind.pause);
    }
    if (allowSchedule) {
      final request = NextSchedule.parse(heard, followUp: true);
      if (request != null) {
        // An explicit standalone request remains a read even if context expires.
        return Interruption(InterruptKind.correction, request.question);
      }
    }
    if (_backchannel.contains(words)) return null;
    // Without working echo cancellation the phone hears Exa, misheard:
    // "you're supplier" for "your supplier review". Someone cutting in
    // brings words Exa is not saying; an echo does not.
    if (newWords(heard, spoken) < 2) return null;
    return Interruption(InterruptKind.request, heard.trim());
  }

  /// Words of three letters or more in [heard] that are not, nor nearly,
  /// a word of [spoken].
  static int newWords(String heard, String spoken) {
    String bare(String w) => w.replaceAll("'", '');
    final vocabulary = {
      for (final w in _spoken(spoken).split(' ')) bare(w),
    };
    var count = 0;
    for (final raw in _spoken(heard).split(' ')) {
      final word = bare(raw);
      if (word.length < 3) continue;
      final slack = word.length >= 7 ? 2 : 1;
      if (!vocabulary.any((v) => _distance(word, v, slack) <= slack)) count++;
    }
    return count;
  }

  /// Whether [word] is, or nearly is, one of the words of [spoken].
  static bool isEchoWord(String word, String spoken) {
    final heard = _spoken(word).replaceAll("'", '');
    if (heard.isEmpty) return true;
    final slack = heard.length < 3 ? 0 : (heard.length >= 7 ? 2 : 1);
    return _spoken(spoken)
        .split(' ')
        .any((v) => _distance(heard, v.replaceAll("'", ''), slack) <= slack);
  }

  /// Edit distance, giving up past [limit].
  static int _distance(String a, String b, int limit) {
    if ((a.length - b.length).abs() > limit) return limit + 1;
    var previous = List<int>.generate(b.length + 1, (i) => i);
    for (var i = 1; i <= a.length; i++) {
      final current = List<int>.filled(b.length + 1, 0)..[0] = i;
      var best = current[0];
      for (var j = 1; j <= b.length; j++) {
        final cost = a[i - 1] == b[j - 1] ? 0 : 1;
        current[j] = [
          previous[j] + 1,
          current[j - 1] + 1,
          previous[j - 1] + cost,
        ].reduce((x, y) => x < y ? x : y);
        if (current[j] < best) best = current[j];
      }
      if (best > limit) return limit + 1;
      previous = current;
    }
    return previous[b.length];
  }

  /// `--dart-define=EXA_VOICE_DEBUG=true` logs what was heard over Exa and
  /// what it was taken for. Transcripts reach logcat: diagnostics only.
  static const _debug = bool.fromEnvironment('EXA_VOICE_DEBUG');

  /// Speaks [text] and returns what interrupted it, or null when it played
  /// to the end or was cancelled. The caller owns the session and may also
  /// interrupt by tapping or exiting. A recogniser that fails to start
  /// leaves ordinary playback and tapping intact. [justSaid] is a line Exa
  /// spoken right before this one, whose echo may still be arriving.
  Future<Interruption?> play(
    String text, {
    bool allowSchedule = true,
    bool announcement = false,
    String? justSaid,
  }) async {
    final spoken = [?justSaid, SpeechOutput.forSpeech(text)].join(' ');
    final stop = _stop = Completer<bool>();
    Interruption? latest;
    var interrupted = false;
    Timer? settle;
    Future<void>? stopping;
    // Words the user is saying that were not enough to cut Exa off ("thank
    // you" over its voice), and when they were last heard. If Exa finishes
    // while they are still talking, the floor is theirs: the sentence is
    // kept as their next turn instead of being cut off with the mic.
    String? talking;
    DateTime? talkingAt;
    var finished = false;

    void takeTurn() {
      settle?.cancel();
      settle = Timer(const Duration(milliseconds: 1500), () {
        if (stop.isCompleted) return;
        final words = talking?.trim() ?? '';
        if (words.isNotEmpty && !isEcho(words, spoken)) {
          latest = Interruption(InterruptKind.request, words);
          stop.complete(true);
        } else {
          stop.complete(false);
        }
      });
    }

    void onWords(String words, bool isFinal) {
      if (stop.isCompleted) return;
      final verdict = classify(words, spoken,
          isFinal: isFinal,
          allowSchedule: allowSchedule,
          announcement: announcement);
      if (_debug) {
        debugPrint('exa-barge-in final=$isFinal heard="$words" -> $verdict');
      }
      if (verdict == null && !interrupted) {
        if (words.trim().isEmpty || isEcho(words, spoken)) return;
        if (!finished && isFinal) {
          // A finished "okay" over Exa's voice was only listening.
          talking = null;
          return;
        }
        talking = words;
        talkingAt = DateTime.now();
        if (finished) {
          if (isFinal) {
            settle?.cancel();
            latest = Interruption(InterruptKind.request, words.trim());
            stop.complete(true);
          } else {
            takeTurn();
          }
        }
        return;
      }
      // Once interrupted, the words keep growing: keep the latest reading,
      // unless they have shrunk to nothing the user meant.
      if (verdict != null) latest = verdict;
      if (!interrupted) {
        interrupted = true;
        stopping = _speech.stop();
      }
      settle?.cancel();
      if (isFinal) {
        stop.complete(true);
      } else {
        // A request is still being said: wait for the recogniser's pause.
        // The rest are short and complete as soon as the words settle.
        settle = Timer(
            latest?.kind == InterruptKind.request
                ? const Duration(milliseconds: 2500)
                : const Duration(milliseconds: 400), () {
          if (!stop.isCompleted) stop.complete(true);
        });
      }
    }

    final playback = _speech.speak(text);
    unawaited(
      playback.then((_) {
        if (interrupted || stop.isCompleted) return;
        final at = talkingAt;
        if (talking != null &&
            at != null &&
            DateTime.now().difference(at) < const Duration(seconds: 2)) {
          finished = true;
          takeTurn();
        } else {
          stop.complete(false);
        }
      }),
    );
    try {
      try {
        await _mic.start(onWords);
      } catch (_) {
        // Some devices have a recognizer but no local language pack.
      }
      final accept = await stop.future;
      await stopping;
      return accept ? latest : null;
    } finally {
      settle?.cancel();
      _stop = null;
      try {
        await _mic.stop();
      } catch (_) {
        // The engine may already have stopped on its final transcript.
      }
    }
  }
}
