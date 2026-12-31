import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../data/repositories/settings_repository.dart';

/// Where media generation goes and with which models. Resolved from
/// settings by [MediaGenerationService.fromSettings]; a test can build
/// one directly.
class MediaGenerationConfig {
  const MediaGenerationConfig({
    required this.baseUrl,
    required this.apiKey,
    required this.imageModel,
    required this.videoModel,
  });

  /// Root of the API, without a trailing slash, e.g.
  /// `https://api.openai.com/v1`. Any OpenAI-compatible endpoint that
  /// implements `/images/generations` and/or `/videos` works.
  final String baseUrl;

  final String? apiKey;
  final String imageModel;
  final String videoModel;

  String get _origin => baseUrl.replaceFirst(RegExp(r'/+$'), '');

  Uri uri(String path) => Uri.parse('$_origin$path');

  /// Read from settings. Returns null when no key is set: generation is
  /// not available yet, and the tool says so instead of failing obscurely.
  static Future<MediaGenerationConfig?> fromSettings(
    SettingsRepository settings,
  ) async {
    final apiKey = await settings.getMediaApiKey();
    if (apiKey == null || apiKey.isEmpty) return null;
    return MediaGenerationConfig(
      baseUrl: await settings.getMediaBaseUrl(),
      apiKey: apiKey,
      imageModel: await settings.getMediaImageModel(),
      videoModel: await settings.getMediaVideoModel(),
    );
  }
}

/// One generated image or video, ready to store on disk.
class GeneratedMedia {
  const GeneratedMedia({
    required this.bytes,
    required this.mimeType,
    required this.extension,
    required this.prompt,
    required this.model,
    this.revisedPrompt,
  });

  final Uint8List bytes;
  final String mimeType;

  /// File extension without the dot, e.g. `png` or `mp4`.
  final String extension;
  final String prompt;
  final String model;

  /// The prompt the provider actually used, when it revised ours.
  final String? revisedPrompt;
}

/// A generation failure the user can act on. [message] is written for the
/// chat, not for a log.
class MediaGenerationException implements Exception {
  const MediaGenerationException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Generates images and videos through an OpenAI-compatible media
/// endpoint (Settings > Media generation).
///
/// Images: `POST /images/generations` - GPT image models always return
/// base64; legacy models may return a short-lived URL, which is fetched
/// and stored like any other result.
/// Videos: `POST /videos` creates an async job; `GET /videos/{id}` is
/// polled until `completed`/`failed`, then `GET /videos/{id}/content`
/// downloads the MP4. A video can take minutes, so the poll interval
/// and ceiling are constructor parameters - tests inject a no-op
/// sleeper and a couple of attempts.
class MediaGenerationService {
  MediaGenerationService({
    required SettingsRepository settings,
    http.Client? httpClient,
    this.pollInterval = const Duration(seconds: 15),
    this.maxPollAttempts = 40,
    Future<void> Function(Duration)? sleeper,
  })
     // ignore: prefer_initializing_formals
     : _settings = settings,
       _configOverride = null,
       _http = httpClient ?? http.Client(),
       _sleeper = sleeper ?? _defaultSleep;

  /// Builds a service over an already-resolved [config]. [config] may be
  /// null (no key configured); the generate calls then fail with the
  /// settings message instead of making a request.
  MediaGenerationService.fromConfig({
    MediaGenerationConfig? config,
    http.Client? httpClient,
    this.pollInterval = const Duration(seconds: 15),
    this.maxPollAttempts = 40,
    Future<void> Function(Duration)? sleeper,
  }) : _settings = null,
       _configOverride = config,
       _http = httpClient ?? http.Client(),
       _sleeper = sleeper ?? _defaultSleep;

  final SettingsRepository? _settings;
  final MediaGenerationConfig? _configOverride;
  final http.Client _http;
  final Future<void> Function(Duration) _sleeper;

  /// How long to wait between video status polls.
  final Duration pollInterval;

  /// Poll ceiling before giving up on a video job. At the default 15 s
  /// this is ten minutes - long enough for a normal clip.
  final int maxPollAttempts;

  static Future<void> _defaultSleep(Duration duration) =>
      Future<void>.delayed(duration);

  Future<MediaGenerationConfig> _config() async {
    final override = _configOverride;
    if (override != null) return override;
    final settings = _settings;
    if (settings == null) {
      throw const MediaGenerationException(
        'Media generation is not set up yet: add a media API key in '
        'Settings > Media generation. The chat AI key does not work '
        'for images and videos.',
      );
    }
    final resolved = await MediaGenerationConfig.fromSettings(settings);
    if (resolved == null) {
      throw const MediaGenerationException(
        'Media generation is not set up yet: add a media API key in '
        'Settings > Media generation. The chat AI key does not work '
        'for images and videos.',
      );
    }
    return resolved;
  }

  /// Generates [n] images for [prompt] and returns one [GeneratedMedia]
  /// per image. [size] is `WxH`, e.g. `1024x1024`.
  Future<List<GeneratedMedia>> generateImage({
    required String prompt,
    String size = '1024x1024',
    int n = 1,
  }) async {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty) {
      throw const MediaGenerationException('Describe the image to generate.');
    }
    if (n < 1 || n > 4) {
      throw const MediaGenerationException(
        'Generate between 1 and 4 images at a time.',
      );
    }
    final config = await _config();
    final response = await _http.post(
      config.uri('/images/generations'),
      headers: {
        'Authorization': 'Bearer ${config.apiKey}',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'model': config.imageModel,
        'prompt': trimmed,
        'n': n,
        'size': size,
        'output_format': 'png',
      }),
    );
    _throwIfError(response, 'image generation');
    final decoded = _decodeJson(response.body, 'image generation');
    final items = decoded['data'];
    if (items is! List || items.isEmpty) {
      throw const MediaGenerationException(
        'The media service returned no images.',
      );
    }
    final results = <GeneratedMedia>[];
    for (final item in items) {
      if (item is! Map) continue;
      final b64 = item['b64_json'];
      final url = item['url'];
      final Uint8List bytes;
      final String extension;
      if (b64 is String && b64.isNotEmpty) {
        try {
          bytes = base64Decode(b64);
        } on FormatException {
          throw const MediaGenerationException(
            'The media service returned an unreadable image.',
          );
        }
        extension = 'png';
      } else if (url is String && url.isNotEmpty) {
        final fetched = await _http.get(Uri.parse(url));
        if (fetched.statusCode < 200 || fetched.statusCode >= 300) {
          throw MediaGenerationException(
            'The generated image could not be downloaded '
            '(${fetched.statusCode}).',
          );
        }
        bytes = fetched.bodyBytes;
        extension = _extensionFromUrl(url) ?? 'png';
      } else {
        throw const MediaGenerationException(
          'The media service returned an image with no data.',
        );
      }
      results.add(
        GeneratedMedia(
          bytes: bytes,
          mimeType: 'image/$extension',
          extension: extension,
          prompt: trimmed,
          model: config.imageModel,
          revisedPrompt: item['revised_prompt'] as String?,
        ),
      );
    }
    if (results.isEmpty) {
      throw const MediaGenerationException(
        'The media service returned no usable images.',
      );
    }
    return results;
  }

  /// Generates one video for [prompt] and waits for it. [seconds] is the
  /// clip length and [size] its `WxH` resolution; both are validated
  /// here so the server's error never has to explain them.
  Future<GeneratedMedia> generateVideo({
    required String prompt,
    String seconds = '4',
    String size = '1280x720',
  }) async {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty) {
      throw const MediaGenerationException('Describe the video to generate.');
    }
    if (!const {'4', '8', '12', '16', '20'}.contains(seconds)) {
      throw const MediaGenerationException(
        'Video length must be 4, 8, 12, 16 or 20 seconds.',
      );
    }
    final config = await _config();
    final request = http.MultipartRequest('POST', config.uri('/videos'))
      ..headers['Authorization'] = 'Bearer ${config.apiKey}'
      ..fields['prompt'] = trimmed
      ..fields['model'] = config.videoModel
      ..fields['seconds'] = seconds
      ..fields['size'] = size;
    final streamed = await _http.send(request);
    final response = await http.Response.fromStream(streamed);
    _throwIfError(response, 'video generation');
    var created = _decodeJson(response.body, 'video generation');
    final id = created['id'];
    if (id is! String || id.isEmpty) {
      throw const MediaGenerationException(
        'The media service did not return a video job id.',
      );
    }

    var status = _videoStatus(created);
    for (var attempt = 0; status != 'completed'; attempt++) {
      if (status == 'failed') {
        throw MediaGenerationException(
          'Video generation failed: ${_videoError(created)}',
        );
      }
      if (attempt >= maxPollAttempts) {
        throw const MediaGenerationException(
          'Video generation is still running after a long wait. '
          'It may still finish on the service; try again with a '
          'shorter clip.',
        );
      }
      await _sleeper(pollInterval);
      final poll = await _http.get(
        config.uri('/videos/$id'),
        headers: {'Authorization': 'Bearer ${config.apiKey}'},
      );
      _throwIfError(poll, 'checking video progress');
      final state = _decodeJson(poll.body, 'checking video progress');
      created = state;
      status = _videoStatus(state);
    }

    final content = await _http.get(
      config.uri('/videos/$id/content'),
      headers: {'Authorization': 'Bearer ${config.apiKey}'},
    );
    if (content.statusCode < 200 || content.statusCode >= 300) {
      throw MediaGenerationException(
        'The finished video could not be downloaded '
        '(${content.statusCode}).',
      );
    }
    return GeneratedMedia(
      bytes: content.bodyBytes,
      mimeType: 'video/mp4',
      extension: 'mp4',
      prompt: trimmed,
      model: config.videoModel,
    );
  }

  /// The lifecycle state a video object reports, or '' when absent.
  static String _videoStatus(Map<String, Object?> video) =>
      video['status'] is String ? video['status'] as String : '';

  static String _videoError(Map<String, Object?> video) {
    final error = video['error'];
    if (error is Map) {
      final message = error['message'];
      if (message is String && message.isNotEmpty) return message;
    }
    return 'the service reported a failure.';
  }

  static String? _extensionFromUrl(String url) {
    final segment = Uri.tryParse(url)?.pathSegments.lastOrNull ?? '';
    final dot = segment.lastIndexOf('.');
    if (dot < 0 || dot == segment.length - 1) return null;
    return segment.substring(dot + 1).toLowerCase();
  }

  static void _throwIfError(http.Response response, String what) {
    if (response.statusCode >= 200 && response.statusCode < 300) return;
    final detail = _serverMessage(response.body);
    throw MediaGenerationException(
      'Media service $what failed (${response.statusCode})'
      '${detail == null ? '' : ': $detail'}',
    );
  }

  static String? _serverMessage(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final error = decoded['error'];
        if (error is Map && error['message'] is String) {
          return (error['message'] as String).trim();
        }
        if (decoded['message'] is String) {
          return (decoded['message'] as String).trim();
        }
      }
    } catch (_) {
      // Not JSON - fall through to the raw body, trimmed.
    }
    final trimmed = body.trim();
    return trimmed.isEmpty || trimmed.length > 200 ? null : trimmed;
  }

  static Map<String, Object?> _decodeJson(String body, String what) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) return decoded.cast<String, Object?>();
    } catch (_) {
      // Fall through to the error below.
    }
    throw MediaGenerationException(
      'The media service returned an unreadable response for $what.',
    );
  }
}
