/// Whether what has been heard so far sounds finished, unfinished or
/// neither, from its words alone.
///
/// The recogniser ends a sentence after 1.2 s of quiet, whatever was said.
/// "What's on my calendar tomorrow" needs less than that, and "remind me
/// to" needs more. Anything these lists are not sure of keeps the
/// recogniser's own timing, so a wrong guess can only be a rare one.
class TurnEnd {
  const TurnEnd._();

  /// Quiet after a [complete] sentence that ends the turn: one whole step
  /// of the recogniser (560 ms) with nothing new in it, and a margin.
  static const quickPause = Duration(milliseconds: 750);

  static List<String> _wordsOf(String text) => text
      .toLowerCase()
      .replaceAll('’', "'")
      .replaceAll(RegExp(r"[^\p{L}\p{N}' ]+", unicode: true), ' ')
      .trim()
      .split(RegExp(r'\s+'));

  static const _hangingAlways = {
    'and', 'but', 'or', 'because', 'the', 'a', 'an', 'my', 'your', 'our',
    'his', 'their', 'if', 'um', 'uh', 'erm', 'than',
  };

  /// These end a question ("who's it from") but not a request ("text it to").
  static const _hangingInRequests = {
    'to', 'at', 'for', 'from', 'with', 'about', 'of', 'in', 'by', 'until',
  };

  /// Words after which more may well follow: too open for a quick ending,
  /// though not a reason to wait longer than usual.
  static const _open = {
    'on', 'into', 'near', 'before', 'after', 'since', 'as', 'so', 'then',
    'also', 'plus', 'like', 'not', 'is', 'are', 'was', 'were', 'am', 'be',
    'do', 'does', 'did', 'can', 'could', 'will', 'would', 'should', 'have',
    'has', 'had', 'i', 'we', 'you', 'they', 'he', 'she', 'next', 'last',
    'new', 'every', 'any', 'some', 'which', 'what', 'when', 'where', 'who',
    'how', 'its', "it's", "what's", 'whose', 'between', 'more', 'most',
    // "At five" may be going to be "five thirty".
    'zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight',
    'nine', 'ten', 'eleven', 'twelve', 'twenty', 'thirty', 'forty', 'fifty',
    'hundred', 'thousand',
  };

  static final _question = RegExp(
      r"^(?:(?:what|who|when|where|which|how|why)(?:'s|'re|s)?|is|are|was|"
      r"were|do|does|did|has|any|anything|anyone|am i|have i|have we)\b");

  /// "What I want is", "when I get home": a statement under way.
  static final _statement = RegExp(
      r"^(?:what|who|when|where|which|how|why|is|are|was|were|any)\s+"
      r"(?:i|i'm|i'll|i'd|i've|we|we're|he|she|they|you|you're|ever)\b"
      r"|^do (?:not|it|that|this)\b");

  /// Requests that only look something up. Anything that writes, sends or
  /// changes something is given its full pause.
  static final _lookup = RegExp(
      r"^(?:please )?(?:(?:can|could|would|will) you )?(?:please )?"
      r"(?:show(?: me)?|read(?: me| out)?|check|find|look up|tell me "
      r"(?:what|who|when|where|which|how|if|about)|list)\b");

  static bool _asks(String words) =>
      _question.hasMatch(words) && !_statement.hasMatch(words);

  /// Whether [text] is clearly a whole question or lookup.
  static bool complete(String text) {
    if (RegExp(r'(?:,|-|\.\.|…)\s*$').hasMatch(text)) return false;
    final words = _wordsOf(text);
    if (words.length < 3) return false;
    final joined = words.join(' ');
    if (!_asks(joined) && !_lookup.hasMatch(joined)) return false;
    // A second request may be on its way, or already half said.
    if (words.contains('and') || words.contains('then')) return false;
    final last = words.last;
    return !_hangingAlways.contains(last) &&
        !_hangingInRequests.contains(last) &&
        !_open.contains(last) &&
        !last.endsWith("'s") &&
        !RegExp(r'\d').hasMatch(last);
  }

  /// Whether [text] stops where a sentence cannot: "remind me to".
  static bool trailsOff(String text) {
    final words = _wordsOf(text);
    final last = words.last;
    if (last.isEmpty) return false;
    if (_hangingAlways.contains(last)) return true;
    final joined = words.join(' ');
    if (RegExp(r'^(?:please )?remind me$').hasMatch(joined)) return true;
    return _hangingInRequests.contains(last) && !_asks(joined);
  }
}
