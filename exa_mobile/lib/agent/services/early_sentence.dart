import 'draft_delivery.dart';

/// The first sentence of a reply that is still being written, for saying
/// aloud before the rest is ready.
///
/// Only the wording is judged here. Whether the turn is one whose draft
/// will be the reply at all is the orchestrator's question.
class EarlySentence {
  const EarlySentence._();

  static const _shortest = 15;
  static const _longest = 300;

  static final _end = RegExp(r'''[.!?]["')\]]?(?=\s+\S)''');

  /// "Dr.", "p.m.", "J." and "1." do not end a sentence.
  static final _abbreviation = RegExp(
      r'(?:^|[\s(])(?:mr|mrs|ms|dr|st|jr|sr|prof|vs|etc|no|approx|'
      r'e\.g|i\.e|a\.m|p\.m|\w|\d+)\.$',
      caseSensitive: false);

  static final _markup = RegExp(r'^\s*(?:[#>|{\[<`]|[-•*+]\s|\d+[.)]\s)|```|\|');

  /// What a model says before it goes and looks: not part of the answer.
  static final _preamble = RegExp(
      r"\b(?:let me|let's|i'll|i will|i'm going|i am going|i'm about|i need to|"
      r"i'm (?:checking|looking|getting|pulling)|checking|looking (?:up|into|"
      r"for|at)|one moment|one second|give me a|hold on|hang on)\b",
      caseSensitive: false);

  /// The opening sentence of [written], once the next one has begun; null
  /// while there is none to say. A short opening ("Yes.") is taken together
  /// with what follows it.
  static String? of(String written) {
    final text = written.trimLeft();
    for (final match in _end.allMatches(text)) {
      final sentence = text.substring(0, match.end);
      if (sentence.length > _longest) return null;
      if (_abbreviation.hasMatch(sentence)) continue;
      if (sentence.length < _shortest) continue;
      return sentence;
    }
    return null;
  }

  /// Whether [sentence] may be said before the turn is over: plain prose
  /// that neither promises anything nor says that something was done.
  static bool isSafe(String sentence) =>
      !sentence.contains('\n') &&
      !_markup.hasMatch(sentence) &&
      !_preamble.hasMatch(sentence.replaceAll('’', "'")) &&
      !DraftDelivery.claimsDone(sentence);

  /// What is left of [reply] after [said], or null when the reply turned
  /// out not to begin with it.
  static String? remainder(String reply, String said) {
    final words = said.trim().split(RegExp(r'\s+')).map(RegExp.escape);
    final match = RegExp('^\\s*${words.join(r'\s+')}').firstMatch(reply);
    return match == null ? null : reply.substring(match.end).trim();
  }
}
