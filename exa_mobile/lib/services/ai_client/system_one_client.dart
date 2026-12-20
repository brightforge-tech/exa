import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../../data/repositories/settings_repository.dart';

/// One typed question for a System One model.
///
/// A System One model (TypeSafe's Jev, or Kev run locally) does not write
/// text. It reads a state and answers each question in one forward pass with
/// a probability: a yes/no, a pick from named options, or a level on a scale.
/// That is what makes it usable inside code - the answer is already a value,
/// and the probability says how far to trust it.
sealed class SystemOneQuestion {
  const SystemOneQuestion(this.instructions);

  final String instructions;

  Map<String, Object?> toJson();
}

/// Yes or no. The answer is the probability of yes.
class NoulQuestion extends SystemOneQuestion {
  const NoulQuestion(super.instructions, {this.yesMeans, this.noMeans});

  /// What counts as yes, and as no, when the instruction alone is not enough.
  final String? yesMeans;
  final String? noMeans;

  @override
  Map<String, Object?> toJson() => {
        'type': 'noul',
        'instructions': instructions,
        if (yesMeans != null || noMeans != null)
          'criteria': {
            'true': ?yesMeans,
            'false': ?noMeans,
          },
      };
}

/// One of up to [maxOptions] named options, each with an optional
/// description. Option order can sway the answer, so callers keep it stable.
class ChoiceQuestion extends SystemOneQuestion {
  const ChoiceQuestion(super.instructions, this.options);

  static const maxOptions = 255;

  /// Option name -> what it means (or null when the name says it).
  final Map<String, String?> options;

  @override
  Map<String, Object?> toJson() => {
        'type': 'choice',
        'instructions': instructions,
        'criteria': options,
      };
}

/// A level on an ordered scale, lowest first.
class ScoreQuestion extends SystemOneQuestion {
  const ScoreQuestion(super.instructions, this.levels);

  final List<String> levels;

  @override
  Map<String, Object?> toJson() => {
        'type': 'score',
        'instructions': instructions,
        'criteria': levels,
      };
}

/// One answer. Which fields are set depends on [type].
class SystemOneAnswer {
  const SystemOneAnswer({
    required this.type,
    this.noul,
    this.choice,
    this.score,
    this.confidence,
    this.probabilities = const {},
  });

  /// `noul`, `choice` or `score`.
  final String type;

  /// For a yes/no: the probability of yes.
  final double? noul;

  /// For a choice: the option that won.
  final String? choice;

  /// For a score: the expected level, counted from 0.
  final double? score;

  /// The model's own margin over a guess, 0..1. Not a measured accuracy.
  final double? confidence;

  /// Option (or level index) -> probability.
  final Map<String, double> probabilities;

  /// The probability of the winning option.
  double get choiceProbability =>
      choice == null ? 0 : probabilities[choice] ?? 0;

  factory SystemOneAnswer.fromJson(Map<String, Object?> json) {
    double? num_(Object? v) => v is num ? v.toDouble() : null;
    final probs = json['probabilities'];
    return SystemOneAnswer(
      type: '${json['type'] ?? ''}',
      noul: num_(json['noul']),
      choice: json['choice'] is String ? json['choice'] as String : null,
      score: num_(json['score']),
      confidence: num_(json['confidence']),
      probabilities: {
        if (probs is Map)
          for (final e in probs.entries)
            if (e.value is num) '${e.key}': (e.value as num).toDouble(),
      },
    );
  }
}

/// What one decision call returned.
class SystemOneResult {
  const SystemOneResult({
    required this.answers,
    this.model,
    this.latencyMs,
  });

  final Map<String, SystemOneAnswer> answers;
  final String? model;

  /// The server's own timing; the round trip adds to it.
  final double? latencyMs;
}

class SystemOneException implements Exception {
  const SystemOneException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => 'SystemOneException: $message';
}

/// Talks to a System One model over the TypeSafe `/v1/systemone` API.
///
/// Kev (github.com/jaredpalmer/kev) serves the same API locally, so one
/// client covers a model on the user's own PC and TypeSafe's hosted Jev:
/// only the base URL and key differ.
class SystemOneClient {
  SystemOneClient({
    required this.baseUrl,
    this.apiKey,
    this.model = defaultModel,
    http.Client? httpClient,
    this.timeout = defaultTimeout,
  }) : _http = httpClient ?? _shared;

  final String baseUrl;
  final String? apiKey;
  final String model;
  final Duration timeout;
  final http.Client _http;

  static const defaultModel = 'kev-latest';

  /// One connection for every request, kept open between turns. From the
  /// phone the model is reached through a Funnel, where opening a
  /// connection (TCP and TLS) costs 0.5-0.7 s and a request on an open one
  /// about 0.24 s - more than the model's own answer.
  static final http.Client _shared =
      IOClient(HttpClient()..idleTimeout = const Duration(minutes: 5));

  /// A decision is supposed to take well under a second (Kev-0.8B on a
  /// desktop CPU: about 0.6 s). Past a few seconds it is not a fast path any
  /// more, and it is eating the background pass's time.
  static const defaultTimeout = Duration(seconds: 6);

  /// The configured client, or null when the user has not set one up - the
  /// brain then decides in code and with the main model, as before.
  static Future<SystemOneClient?> fromSettings(
      SettingsRepository settings, {http.Client? httpClient}) async {
    final url = (await settings.getSystemOneBaseUrl())?.trim();
    if (url == null || url.isEmpty) return null;
    return SystemOneClient(
      baseUrl: url,
      apiKey: await settings.getSystemOneApiKey(),
      model: await settings.getSystemOneModel(),
      httpClient: httpClient,
    );
  }

  /// Opens the connection ahead of the first question, so that question
  /// does not pay for it. Any answer will do, even a 404: no model work.
  /// Never throws.
  Future<void> warmUp() async {
    try {
      await _http.get(_uri('/health'), headers: _headers).timeout(timeout);
    } catch (_) {
      // Only an optimisation: the first question opens it instead.
    }
  }

  Uri _uri(String path) {
    final base = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    return Uri.parse('$base$path');
  }

  Map<String, String> get _headers => {
        'content-type': 'application/json',
        if (apiKey != null && apiKey!.isNotEmpty)
          'authorization': 'Bearer $apiKey',
      };

  /// Answers every question in [questions] about [state] - a string, or a
  /// JSON-encodable map or list - in one call.
  Future<SystemOneResult> decide({
    required Object state,
    required Map<String, SystemOneQuestion> questions,
  }) async {
    if (questions.isEmpty) return const SystemOneResult(answers: {});
    final body = jsonEncode({
      'state': state,
      'model': model,
      'questions': {
        for (final e in questions.entries) e.key: e.value.toJson(),
      },
    });
    final http.Response response;
    try {
      response = await _http
          .post(_uri('/v1/systemone'), headers: _headers, body: body)
          .timeout(timeout);
    } on TimeoutException {
      throw SystemOneException(
          'The decision model at $baseUrl did not answer within '
          '${timeout.inSeconds}s.');
    } catch (e) {
      throw SystemOneException(
          'Could not reach the decision model at $baseUrl: $e');
    }
    if (response.statusCode != 200) {
      throw SystemOneException(
        'The decision model answered ${response.statusCode}: '
        '${_short(response.body)}',
        statusCode: response.statusCode,
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      throw SystemOneException(
          'The decision model answered with something other than JSON: '
          '${_short(response.body)}');
    }
    if (decoded is! Map) {
      throw const SystemOneException('The decision model answered no object.');
    }
    final answers = decoded['answers'];
    if (answers is! Map) {
      throw const SystemOneException('The decision model gave no answers.');
    }
    return SystemOneResult(
      answers: {
        for (final e in answers.entries)
          if (e.value is Map)
            '${e.key}': SystemOneAnswer.fromJson(
                (e.value as Map).cast<String, Object?>()),
      },
      model: decoded['model'] is String ? decoded['model'] as String : null,
      latencyMs: decoded['latency_ms'] is num
          ? (decoded['latency_ms'] as num).toDouble()
          : null,
    );
  }

  /// A round trip to check the server is there and the key works: the
  /// loaded model's name and how long one small decision took.
  Future<({String model, Duration roundTrip})> check() async {
    final watch = Stopwatch()..start();
    final result = await decide(
      state: 'The user asked whether the decision model is working.',
      questions: const {
        'ok': NoulQuestion('Is this a question about a model working?'),
      },
    );
    watch.stop();
    if (result.answers['ok']?.noul == null) {
      throw const SystemOneException(
          'The decision model answered, but not with a yes/no.');
    }
    return (model: result.model ?? model, roundTrip: watch.elapsed);
  }

  static String _short(String text) {
    final t = text.trim();
    return t.length > 200 ? '${t.substring(0, 200)}…' : t;
  }
}
