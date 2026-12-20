import 'dart:convert';

import '../../data/secure_storage.dart';

/// Only for conversational requests, never spoken approvals or dictation.
class SpeechProfile {
  const SpeechProfile({this.trinidadian = false, this.corrections = const {}});

  final bool trinidadian;
  final Map<String, String> corrections;

  static const _key = 'conversation_speech_v1';
  static Future<SpeechProfile> read() async {
    try {
      final raw = await appSecureStorage.read(key: _key);
      if (raw != null) return SpeechProfile.decode(raw);
    } catch (_) {
      // Use the original transcript if secure storage is unavailable.
    }
    return const SpeechProfile();
  }

  factory SpeechProfile.decode(String raw) {
    final map = jsonDecode(raw) as Map;
    return SpeechProfile(
      trinidadian: map['trinidadian'] == true,
      corrections: parsePairs(map['pairs'] as String),
    );
  }

  String get pairs =>
      corrections.entries.map((e) => '${e.key} = ${e.value}').join('\n');

  String encode() => jsonEncode({'trinidadian': trinidadian, 'pairs': pairs});

  Future<void> save() => !trinidadian && corrections.isEmpty
      ? appSecureStorage.delete(key: _key)
      : appSecureStorage.write(key: _key, value: encode());

  static Map<String, String> parsePairs(String input) {
    final result = <String, String>{};
    for (final line in const LineSplitter().convert(input)) {
      if (line.trim().isEmpty) continue;
      final parts = line.split('=').map((s) => s.trim()).toList();
      if (parts.length != 2 || parts.any((s) => s.isEmpty || s.length > 120)) {
        throw const FormatException(
          'Use one pair per line, up to 120 characters per side.',
        );
      }
      final from = parts.first.toLowerCase();
      if (parts.any((s) => _control.hasMatch(s) || _negative.hasMatch(s))) {
        throw const FormatException(
          'Keep approvals, stops and negative words out of corrections.',
        );
      }
      if (result.containsKey(from)) {
        throw FormatException('Keep only one correction for “$from”.');
      }
      if (result.length >= 50) {
        throw const FormatException('Keep up to 50 corrections.');
      }
      result[from] = parts.last;
    }
    return result;
  }

  static final _control = RegExp(
    r"^(?:stop(?: listening)?|bye(?: exa)?|goodbye|good ?night|never ?mind|"
    r"wait|hold on|yes|yeah|yep|no|nah|nope|sure|okay|ok|do it|go ahead|"
    r"please do|correct|that'?s right|that's all|end (?:the )?conversation)[.!? ]*$",
    caseSensitive: false,
  );
  static final _negative = RegExp(
    r"\b(?:no|nah|never|not|doh|don['’]?t|cannot|can['’]?t|stop|cancel|without)\b",
    caseSensitive: false,
  );

  // Longest phrase wins. A replacement cannot trigger another replacement.
  String _correct(String text) {
    if (corrections.isEmpty) return text;
    final phrases = corrections.keys.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    final pattern = RegExp(
      r"(?<![\p{L}\p{N}'])(" +
          phrases.map(RegExp.escape).join('|') +
          r")(?![\p{L}\p{N}'])",
      unicode: true,
      caseSensitive: false,
    );
    return text.replaceAllMapped(
      pattern,
      (m) => corrections[m[0]!.toLowerCase()] ?? m[0]!,
    );
  }

  static final _unfinished = RegExp(
    r"\b(?:and|but|because|about|for|from|to|at|with|on|my|de|the|"
    r"remind (?:me|meh)|call|tell|send|ah mean|i meant?)\s*[,.:]?$",
    caseSensitive: false,
  );

  bool needsMoreTime(String words) =>
      trinidadian && _unfinished.hasMatch(words.trim());

  // Only change command prefixes and complete questions. Leave ambiguous
  // time expressions such as "just now" alone.
  String interpret(String raw) {
    if (!trinidadian && corrections.isEmpty) return raw;
    final words = raw.trim();
    if (_control.hasMatch(words)) return raw;
    final text = _correct(words);
    if (!trinidadian) return text;
    final query = text
        .toLowerCase()
        .replaceAll(RegExp(r'[,.?!]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final day = RegExp(
      r"^(?:wah|wha|what) (?:ah|i) (?:have|ha|hav) to do( today| tomorrow)?$",
    ).firstMatch(query);
    if (day != null) return 'What tasks do I have${day[1] ?? ''}?';
    final next = RegExp(
      r"^(?:wah|wha|what|whats|what's) next (?:on|in) (?:meh|mi|my) (?:schedule|calendar)( today| tomorrow)?$",
    ).firstMatch(query);
    if (next != null) {
      return "What's next on my schedule${next[1] ?? ''}?";
    }
    if (RegExp(
      r"^(?:check if )?(?:anybody|anyone) messaged? (?:meh|mi|me)$",
    ).hasMatch(query)) {
      return 'Check if anyone messaged me.';
    }
    final correction = RegExp(
      r'^(?:nah|no)(?: man)? (?:ah|i) mean(?:t)? (today|tomorrow)$',
    ).firstMatch(query);
    if (correction != null) return 'I meant ${correction[1]}.';
    return text
        .replaceFirst(
          RegExp(r'^remind (?:meh|mi)\b', caseSensitive: false),
          'Remind me',
        )
        .replaceFirst(
          RegExp(r'^doh send dat\b', caseSensitive: false),
          'Do not send that',
        )
        .replaceFirst(
          RegExp(
            r'^doh (?=(?:send|call|delete|cancel|do|tell|forget|message|open)\b)',
            caseSensitive: false,
          ),
          'Do not ',
        );
  }
}
