import 'dart:convert';
import 'dart:typed_data';

import 'package:exa_mobile/services/media/media_generation_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

MediaGenerationService _service(http.Client client) =>
    MediaGenerationService.fromConfig(
      config: const MediaGenerationConfig(
        baseUrl: 'https://media.example.test/v1/',
        apiKey: 'test-key',
        imageModel: 'test-image-model',
        videoModel: 'test-video-model',
      ),
      httpClient: client,
      pollInterval: Duration.zero,
      maxPollAttempts: 5,
      sleeper: (_) async {},
    );

void main() {
  group('generateImage', () {
    test('decodes base64 results and sends the prompt', () async {
      final seen = <http.Request>[];
      final client = MockClient((request) async {
        seen.add(request);
        return http.Response(
          jsonEncode({
            'data': [
              {
                'b64_json': base64Encode([1, 2, 3, 4]),
                'revised_prompt': 'A revised prompt',
              },
            ],
          }),
          200,
          headers: {'Content-Type': 'application/json'},
        );
      });
      final images = await _service(
        client,
      ).generateImage(prompt: 'A red fox in snow', size: '1024x1536', n: 1);
      expect(images, hasLength(1));
      expect(images.single.bytes, Uint8List.fromList([1, 2, 3, 4]));
      expect(images.single.mimeType, 'image/png');
      expect(images.single.extension, 'png');
      expect(images.single.revisedPrompt, 'A revised prompt');
      expect(images.single.model, 'test-image-model');

      final body = jsonDecode(seen.single.body) as Map;
      expect(body['prompt'], 'A red fox in snow');
      expect(body['size'], '1024x1536');
      expect(seen.single.url.path, '/v1/images/generations');
      expect(seen.single.headers['Authorization'], 'Bearer test-key');
    });

    test('fetches a URL result instead of decoding base64', () async {
      final client = MockClient((request) async {
        if (request.url.path == '/v1/images/generations') {
          return http.Response(
            jsonEncode({
              'data': [
                {'url': 'https://cdn.example.test/pic.webp'},
              ],
            }),
            200,
            headers: {'Content-Type': 'application/json'},
          );
        }
        return http.Response.bytes(
          Uint8List.fromList([9, 9]),
          200,
          headers: {'Content-Type': 'image/webp'},
        );
      });
      final images = await _service(client).generateImage(prompt: 'x');
      expect(images.single.bytes, Uint8List.fromList([9, 9]));
      expect(images.single.extension, 'webp');
      expect(images.single.mimeType, 'image/webp');
    });

    test('surfaces the server error message', () async {
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'error': {'message': 'Invalid size for this model'},
          }),
          400,
          headers: {'Content-Type': 'application/json'},
        ),
      );
      await expectLater(
        _service(client).generateImage(prompt: 'x'),
        throwsA(
          predicate<MediaGenerationException>(
            (e) => e.message.contains('Invalid size for this model'),
          ),
        ),
      );
    });

    test('rejects an empty prompt and an out-of-range count', () async {
      final client = MockClient((_) async => http.Response('{}', 200));
      await expectLater(
        _service(client).generateImage(prompt: '  '),
        throwsA(isA<MediaGenerationException>()),
      );
      await expectLater(
        _service(client).generateImage(prompt: 'x', n: 5),
        throwsA(isA<MediaGenerationException>()),
      );
    });
  });

  group('generateVideo', () {
    test('creates, polls and downloads until completed', () async {
      var polls = 0;
      final client = MockClient((request) async {
        switch (request.url.path) {
          case '/v1/videos':
            // MockClient hands over a finalized Request, so check the
            // encoded multipart body rather than the MultipartRequest.
            expect(request.headers['content-type'], contains('multipart'));
            expect(request.body, contains('A lighthouse in a storm'));
            expect(request.body, contains('test-video-model'));
            expect(request.body, contains('seconds'));
            expect(request.body, contains('720x1280'));
            return http.Response(
              jsonEncode({'id': 'vid_1', 'status': 'queued'}),
              200,
              headers: {'Content-Type': 'application/json'},
            );
          case '/v1/videos/vid_1':
            polls++;
            return http.Response(
              jsonEncode({
                'id': 'vid_1',
                'status': polls < 2 ? 'in_progress' : 'completed',
              }),
              200,
              headers: {'Content-Type': 'application/json'},
            );
          case '/v1/videos/vid_1/content':
            return http.Response.bytes(
              Uint8List.fromList([5, 6, 7]),
              200,
              headers: {'Content-Type': 'video/mp4'},
            );
          default:
            return http.Response('unexpected ${request.url}', 404);
        }
      });
      final video = await _service(client).generateVideo(
        prompt: 'A lighthouse in a storm',
        seconds: '8',
        size: '720x1280',
      );
      expect(video.bytes, Uint8List.fromList([5, 6, 7]));
      expect(video.mimeType, 'video/mp4');
      expect(video.extension, 'mp4');
      expect(polls, 2);
    });

    test('a failed job throws with the service reason', () async {
      final client = MockClient((request) async {
        if (request.url.path == '/v1/videos') {
          return http.Response(
            jsonEncode({'id': 'vid_2', 'status': 'queued'}),
            200,
            headers: {'Content-Type': 'application/json'},
          );
        }
        return http.Response(
          jsonEncode({
            'id': 'vid_2',
            'status': 'failed',
            'error': {'message': 'Prompt rejected by safety filter'},
          }),
          200,
          headers: {'Content-Type': 'application/json'},
        );
      });
      await expectLater(
        _service(client).generateVideo(prompt: 'x'),
        throwsA(
          predicate<MediaGenerationException>(
            (e) => e.message.contains('safety filter'),
          ),
        ),
      );
    });

    test('an invalid length fails before any request', () async {
      var called = false;
      final client = MockClient((_) async {
        called = true;
        return http.Response('{}', 200);
      });
      await expectLater(
        _service(client).generateVideo(prompt: 'x', seconds: '30'),
        throwsA(isA<MediaGenerationException>()),
      );
      expect(called, isFalse);
    });

    test('a missing job id is a clear failure', () async {
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({'status': 'queued'}),
          200,
          headers: {'Content-Type': 'application/json'},
        ),
      );
      await expectLater(
        _service(client).generateVideo(prompt: 'x'),
        throwsA(
          predicate<MediaGenerationException>(
            (e) => e.message.contains('job id'),
          ),
        ),
      );
    });
  });

  test('a null config says to set up media generation', () async {
    final service = MediaGenerationService.fromConfig(
      config: null,
      httpClient: MockClient((_) async => http.Response('{}', 200)),
    );
    await expectLater(
      service.generateImage(prompt: 'x'),
      throwsA(
        predicate<MediaGenerationException>(
          (e) => e.message.contains('Settings > Media generation'),
        ),
      ),
    );
  });
}
