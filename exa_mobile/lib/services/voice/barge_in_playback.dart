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

  String? _reply;
  DateTime? _replyEnded;

  /// How long after Exa stops its last words may still be arriving.
  static const _tail = Duration(milliseconds: 1500);

  /// The last check before [heard] becomes the user's turn: what is left of
  /// it without Exa's latest reply, or null when it was only that reply and
  /// must be dropped. Only looks at a turn that began over the reply
  /// ([interrupted]) or right behind it - later, the same words are the
  /// user's own answer. [firstWords] is when the turn's first words came.
  String? userTurn(String heard, {bool interrupted = false, DateTime? firstWords}) {
    final reply = _reply, ended = _replyEnded;
    if (reply == null || ended == null) return heard;
    if (!interrupted &&
        (firstWords == null || firstWords.difference(ended) > _tail)) {
      return heard;
    }
    // A word or two of it, heard on its own: "The". A question gets its
    // answer quickly, so short words that answer it are kept.
    if (isEcho(heard, reply) &&
        !(reply.trimRight().endsWith('?') && _words(heard).split(' ').length <= 3)) {
      return null;
    }
    return withoutReply(heard, reply);
  }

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

  static const _tens = [
    '', '', 'twenty', 'thirty', 'forty', 'fifty', 'sixty', 'seventy',
    'eighty', 'ninety',
  ];

  static const _ordinals = {
    'one': 'first', 'two': 'second', 'three': 'third', 'five': 'fifth',
    'eight': 'eighth', 'nine': 'ninth', 'twelve': 'twelfth',
  };

  static const _written = {
    'jan': 'january', 'feb': 'february', 'mar': 'march', 'apr': 'april',
    'jun': 'june', 'jul': 'july', 'aug': 'august', 'sep': 'september',
    'sept': 'september', 'oct': 'october', 'nov': 'november',
    'dec': 'december', 'mon': 'monday', 'tue': 'tuesday',
    'wed': 'wednesday', 'thu': 'thursday', 'fri': 'friday',
    r'$': ' dollars ', '%': ' percent ', '&': ' and ',
  };

  /// A number as it is read out: 31 is "thirty one", 2026 "twenty twenty
  /// six", 0 to 99 in a time "oh five".
  static String _number(int n) {
    if (n <= 20) return _numbers[n];
    if (n < 100) {
      return n % 10 == 0 ? _tens[n ~/ 10] : '${_tens[n ~/ 10]} ${_numbers[n % 10]}';
    }
    String rest(int r) => r == 0 ? '' : ' ${_number(r)}';
    if (n < 1000) return '${_numbers[n ~/ 100]} hundred${rest(n % 100)}';
    if (n < 10000) {
      final inPairs = n % 1000 >= 100 || n % 1000 >= 10 && n < 3000;
      if (inPairs) {
        return n % 100 == 0
            ? '${_number(n ~/ 100)} hundred'
            : '${_number(n ~/ 100)} ${n % 100 < 10 ? 'oh ' : ''}'
                '${_number(n % 100)}';
      }
      return '${_numbers[n ~/ 1000]} thousand${rest(n % 1000)}';
    }
    return n.toString().split('').map((d) => _numbers[int.parse(d)]).join(' ');
  }

  static String _ordinal(int n) {
    final words = _number(n).split(' ');
    final last = words.removeLast();
    return [
      ...words,
      _ordinals[last] ??
          (last.endsWith('y')
              ? '${last.substring(0, last.length - 1)}ieth'
              : '${last}th'),
    ].join(' ');
  }

  /// [_words] as a recogniser writes them: Exa's text says "Dec 31 at 3:00
  /// PM", the recogniser hears "december thirty one at three pm".
  static String _spoken(String text) => _words(text
      .replaceAllMapped(RegExp(r'(\d),(?=\d{3}\b)'), (m) => m[1]!)
      .replaceAllMapped(RegExp(r'\b(\d{1,2}):(\d{2})\b'), (m) {
        final minutes = int.parse(m[2]!);
        return minutes == 0
            ? m[1]!
            : '${m[1]} ${minutes < 10 ? 'oh ' : ''}$minutes';
      })
      .replaceAllMapped(RegExp(r'(\d{1,4})(?:st|nd|rd|th)\b'),
          (m) => _ordinal(int.parse(m[1]!)))
      .replaceAllMapped(RegExp(r'\d{1,9}'), (m) => ' ${_number(int.parse(m[0]!))} ')
      .replaceAllMapped(RegExp(r'\b[A-Za-z]{3,4}\b|[$%&]'),
          (m) => _written[m[0]!.toLowerCase()] ?? m[0]!));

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

  /// Words that change what a repeated sentence asks: "don't set the
  /// reminder for Thursday" is the user, however much of it Exa just said.
  static const _changes = {
    'no', 'not', "don't", 'dont', 'never', 'stop', 'wait', 'cancel',
    'delete', 'remove', 'change', 'move', 'instead', 'actually', 'why',
    'what', 'when', 'where', 'who', 'how', 'which',
  };

  /// What the user said in [heard], with Exa's own sentence taken off the
  /// front - or null when that was all of it.
  ///
  /// [isEcho] asks whether the words are Exa's; this asks whether they run
  /// in Exa's order, which holds up when several are misheard and when the
  /// user starts talking at the end of it.
  static String? withoutReply(String heard, String spoken) {
    final raw = heard.trim().split(RegExp(r'\s+'));
    final said = _spoken(spoken).split(' ');
    // Each heard token with the written word it came from ("31" is two).
    final tokens = [
      for (final (i, word) in raw.indexed)
        for (final t in _spoken(word).split(' '))
          if (t.isNotEmpty) (t, i),
    ];
    if (tokens.length < 4) return heard.trim();
    var best = 0, bestLast = -1;
    for (var start = 0; start < said.length; start++) {
      // It may begin with one word heard wrong or out of nowhere.
      if (!_near(tokens[0].$1, said[start]) &&
          !_near(tokens[1].$1, said[start])) {
        continue;
      }
      var at = start, matched = 0, last = -1, misses = 0;
      for (var i = 0; i < tokens.length && misses <= 2; i++) {
        var found = -1;
        for (var k = at; k < said.length && k <= at + 3; k++) {
          if (_near(tokens[i].$1, said[k])) {
            found = k;
            break;
          }
        }
        if (found < 0) {
          misses++;
        } else {
          matched++;
          misses = 0;
          last = i;
          at = found + 1;
        }
      }
      if (matched > best) (best, bestLast) = (matched, last);
    }
    if (best < 4 || best / (bestLast + 1) < 0.7) return heard.trim();
    final own = {for (final w in said) w};
    if (tokens
        .take(bestLast + 1)
        .any((t) => _changes.contains(t.$1) && !own.contains(t.$1))) {
      return heard.trim();
    }
    final rest = raw.skip(tokens[bestLast].$2 + 1).join(' ');
    final words = _words(rest);
    if (words.isEmpty) return null;
    final meant = _stopWords.contains(words) ||
        _pauses.contains(words) ||
        words.split(' ').any((w) => _changes.contains(w)) ||
        newWords(rest, spoken) >= 2;
    return meant ? rest : null;
  }

  static bool _near(String a, String b) {
    if (a == b) return true;
    if (a.length < 4 || b.length < 4) return false;
    final slack = a.length >= 7 ? 2 : 1;
    return _distance(a, b, slack) <= slack;
  }

  /// What [heard], said over [spoken], asks for - or null to keep talking.
  static Interruption? classify(
    String heard,
    String spoken, {
    bool isFinal = false,
    bool allowSchedule = true,
    bool announcement = false,
  }) {
    // Exa's own words first: a reply that says "wait" must not pause itself.
    if (_words(heard).isEmpty || isEcho(heard, spoken)) return null;
    final mine = withoutReply(heard, spoken);
    if (mine == null) return null;
    heard = mine;
    final words = _words(heard);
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
    _reply = spoken;
    _replyEnded = null;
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
        if (words.trim().isEmpty) return;
        final mine =
            isEcho(words, spoken) ? null : withoutReply(words, spoken);
        if (mine == null) {
          // More of the sentence shows it was Exa: so was its beginning.
          talking = null;
          return;
        }
        words = mine;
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
      _replyEnded = DateTime.now();
      try {
        await _mic.stop();
      } catch (_) {
        // The engine may already have stopped on its final transcript.
      }
    }
  }
}
