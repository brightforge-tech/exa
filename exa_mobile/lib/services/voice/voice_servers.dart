import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Keep a single idle HTTPS connection per origin between nearby turns.
/// Each in-flight request exclusively owns its client so cancellation can
/// close it immediately without interrupting another request.
class VoiceConnections {
  static final _idle = <String, (http.Client, Timer)>{};
  static const _reuseFor = Duration(minutes: 1);

  static http.Client take(Uri uri) {
    final saved = _idle.remove(uri.origin);
    if (saved == null) {
      // Leave headroom beyond the pool timer. Dart's default socket idle
      // timeout would otherwise force another handshake between turns.
      return IOClient(HttpClient()..idleTimeout = const Duration(seconds: 75));
    }
    saved.$2.cancel();
    return saved.$1;
  }

  static void release(Uri uri, http.Client client) {
    final origin = uri.origin;
    if (_idle.containsKey(origin)) {
      client.close();
      return;
    }
    _idle[origin] = (
      client,
      Timer(_reuseFor, () {
        _idle.remove(origin);
        client.close();
      }),
    );
  }

  static void closeIdle() {
    for (final (client, timer) in _idle.values) {
      timer.cancel();
      client.close();
    }
    _idle.clear();
  }
}

/// Saved as one record in platform secure storage. Never follow a redirect
/// with either a voice transcript or a bearer credential.
class VoiceServers {
  VoiceServers({
    required String qwenUrl,
    required String phononUrl,
    required String qwenKey,
    required String phononKey,
  }) : qwen = _base(qwenUrl, ''),
       phonon = _base(phononUrl, '/v1'),
       _qwenKey = _key(qwenKey),
       _phononKey = _key(phononKey);

  final Uri qwen;
  final Uri phonon;
  final String _qwenKey;
  final String _phononKey;

  static Uri _base(String value, String path) {
    final uri = Uri.tryParse(value.trim().replaceFirst(RegExp(r'/+$'), ''));
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != path)) {
      throw const FormatException('Check the HTTPS server addresses.');
    }
    return uri.replace(path: path);
  }

  static String _key(String value) {
    if (!RegExp(r'^[!-~]+$').hasMatch(value.trim())) {
      throw const FormatException('Enter both access keys without spaces.');
    }
    return value.trim();
  }

  String encode() => jsonEncode({
    'qwen': qwen.toString(),
    'phonon': phonon.toString(),
    'qwenKey': _qwenKey,
    'phononKey': _phononKey,
  });

  factory VoiceServers.decode(String value) {
    final json = jsonDecode(value) as Map;
    return VoiceServers(
      qwenUrl: json['qwen'],
      phononUrl: json['phonon'],
      qwenKey: json['qwenKey'],
      phononKey: json['phononKey'],
    );
  }

  http.Request _request(Uri uri, String key, Map<String, Object> body) =>
      http.Request('POST', uri)
        ..followRedirects = false
        ..headers.addAll({
          'Authorization': 'Bearer $key',
          'Content-Type': 'application/json',
        })
        ..bodyBytes = utf8.encode(jsonEncode(body));

  static const model = 'qwen3:0.6b';
  static const _schema = {
    'type': 'object',
    'properties': {
      'action': {
        'type': 'string',
        'enum': ['reply', 'delegate'],
      },
      'reply': {'type': 'string'},
    },
    'required': ['action', 'reply'],
    'additionalProperties': false,
  };

  Future<Map> _chat(http.Client client, String? text) async {
    final request = _request(qwen.resolve('/api/chat'), _qwenKey, {
      'model': model,
      'think': false,
      'stream': false,
      'keep_alive': -1,
      'options': {
        'num_ctx': 2048,
        // Prime the shared prompt as well as loading the weights.
        'num_predict': text == null ? 1 : 64,
        'temperature': 0,
        'top_k': 20,
        'top_p': 0.8,
        'min_p': 0,
        'repeat_penalty': 1.05,
      },
      'format': _schema,
      'messages': [
        {
          'role': 'system',
          'content':
              'You are Exa. For greetings, thanks, small talk or jokes, output '
              '{"action":"reply","reply":"one friendly sentence under 15 words"}. '
              'For tasks, questions requiring facts or personal data, corrections '
              'and all other requests output {"action":"delegate","reply":""}. '
              'Never claim to have done anything. No emoji or markdown.',
        },
        {'role': 'user', 'content': text ?? 'Hello'},
      ],
    });
    final response = await client.send(request);
    if (response.statusCode != 200) throw const FormatException();
    final body = BytesBuilder();
    await for (final chunk in response.stream) {
      if (body.length + chunk.length > 16384) throw const FormatException();
      body.add(chunk);
    }
    final result = jsonDecode(utf8.decode(body.takeBytes())) as Map;
    if (result['done'] != true ||
        result['error'] != null ||
        (text != null && result['done_reason'] == 'length')) {
      throw const FormatException();
    }
    return result;
  }

  Future<void> warmUp() async {
    await Future.wait([_prime(qwen, true), _prime(phonon, false)]);
  }

  Future<void> _prime(Uri uri, bool chat) async {
    final client = VoiceConnections.take(uri);
    try {
      if (chat) {
        await _chat(client, null).timeout(const Duration(seconds: 12));
      } else {
        final request = http.Request('GET', phonon.resolve('/v1/models'))
          ..followRedirects = false
          ..headers['Authorization'] = 'Bearer $_phononKey';
        final response = await client
            .send(request)
            .timeout(const Duration(seconds: 3));
        if (response.statusCode != 200) throw const FormatException();
        await response.stream.drain<void>().timeout(const Duration(seconds: 3));
      }
      VoiceConnections.release(uri, client);
    } catch (_) {
      // A cold or unavailable server must not delay mic startup.
      client.close();
    }
  }

  // Only complete social utterances can bypass the existing agent.
  static final _social = RegExp(
    r"^(?:(?:hey|hi|hello|good (?:morning|afternoon|evening))"
    r"(?: exa)?(?: there)?(?: |$))?"
    r"(?:how (?:are you(?: doing)?|is it going|s it going)(?: today)?|"
    r"what s up|can you hear me|are you (?:there|listening)|"
    r"thank(?:s| you)(?: very much| so much)?(?: exa)?|"
    r"(?:tell me |can you tell me )(?:a |another )(?:short |funny )?joke|"
    r"nice to meet you|let s chat|i m bored)?$",
  );

  static String _normalize(String text) => text
      .toLowerCase()
      .replaceAll(RegExp(r"[,.!?’']+"), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  static bool social(String text) {
    final words = _normalize(text);
    return words.isNotEmpty && _social.hasMatch(words);
  }

  Future<String?> reply(
    String text, {
    http.Client Function()? createClient,
    Duration timeout = const Duration(milliseconds: 1800),
  }) async {
    if (!social(text)) return null;
    final client = createClient?.call() ?? VoiceConnections.take(qwen);
    var reusable = false;
    try {
      final result = await _chat(client, text).timeout(timeout);
      reusable = createClient == null;
      final decision = jsonDecode(result['message']['content']);
      if (decision is! Map ||
          decision['action'] != 'reply' ||
          decision['reply'] is! String) {
        return null;
      }
      final answer = (decision['reply'] as String).trim();
      if (answer.isEmpty ||
          answer.length > 180 ||
          RegExp(r'[\r\n<>{}\x60]|https?://').hasMatch(answer)) {
        return null;
      }
      return answer;
    } catch (_) {
      return null;
    } finally {
      if (reusable) {
        VoiceConnections.release(qwen, client);
      } else {
        client.close();
      }
    }
  }

  /// 24 kHz mono PCM16. A transport packet may end halfway through a sample.
  Stream<Uint8List> audio(http.Client client, String text) async* {
    final request = _request(phonon.resolve('/v1/audio/speech'), _phononKey, {
      'voice': 'default',
      'model': 'tts-1',
      'input': text,
      'response_format': 'pcm',
    });
    const wait = Duration(seconds: 3);
    final response = await client.send(request).timeout(wait);
    final type = response.headers['content-type']?.split(';').first.trim();
    if (response.statusCode != 200 || type != 'audio/pcm') {
      throw const FormatException('Phonon did not return PCM.');
    }
    int? odd;
    var total = 0;
    await for (final bytes in response.stream.timeout(wait)) {
      if (bytes.isEmpty) continue;
      total += bytes.length;
      if (total > 48000 * 180) throw const FormatException();
      final data = Uint8List.fromList([?odd, ...bytes]);
      odd = data.length.isOdd ? data.last : null;
      final end = data.length - data.length % 2;
      for (var offset = 0; offset < end; offset += 4800) {
        yield Uint8List.sublistView(
          data,
          offset,
          (offset + 4800).clamp(0, end),
        );
      }
    }
    if (odd != null || total == 0) {
      throw const FormatException('Incomplete PCM.');
    }
  }
}

/// During the endpoint grace period, prepare only a recognized social
/// utterance. Never start a tool, write chat or play audio speculatively.
class VoiceTurn {
  VoiceTurn(this._ask);
  final Future<String?> Function(String) _ask;
  String? _heard;
  Future<String?>? _pending;

  // These complete English phrases have no dependence on personal data
  // or model reasoning. Keep them usable even on a cold Ollama server.
  static String? instant(String text) =>
      switch (VoiceServers._normalize(text)) {
        'hi' ||
        'hey' ||
        'hello' ||
        'hi exa' ||
        'hey exa' ||
        'hello exa' ||
        'hi there' ||
        'hello there' => 'Hi! How can I help?',
        'are you there' ||
        'are you listening' ||
        'can you hear me' => "Yes, I'm here.",
        'thanks' ||
        'thank you' ||
        'thanks exa' ||
        'thank you exa' ||
        'thank you very much' ||
        'thank you so much' => "You're welcome.",
        'good morning' => 'Good morning!',
        'good afternoon' => 'Good afternoon!',
        'good evening' => 'Good evening!',
        _ => null,
      };

  Future<String?> _answer(String text) async =>
      instant(text) ?? await _ask(text);

  bool prepare(String text) {
    if (!VoiceServers.social(text)) return false;
    final normalized = VoiceServers._normalize(text);
    if (_heard != normalized) {
      _heard = normalized;
      _pending = _answer(text);
    }
    return true;
  }

  Future<String?> reply(String text) async {
    if (!VoiceServers.social(text)) return null;
    return _heard == VoiceServers._normalize(text) ? _pending! : _answer(text);
  }
}
