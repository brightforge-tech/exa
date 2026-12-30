import 'dart:convert';

import 'package:exa_mobile/agent/services/context_budget.dart';
import 'package:exa_mobile/services/ai_client/local_endpoint_client.dart';
import 'package:flutter_test/flutter_test.dart';

/// A screenshot taken by a tool must reach the model as a picture. Sent as
/// text, its base64 was hundreds of thousands of tokens: every scheduled
/// job that looked at the screen was refused by the server.
void main() {
  // Big enough to look like a real phone screenshot when counted as text.
  final data = base64Encode(List<int>.filled(300000, 7));

  Map<String, Object?> screenshotResult(String id, {String? image}) => {
    'type': 'tool_result',
    'tool_use_id': id,
    'content': [
      {'type': 'text', 'text': 'Screenshot captured (664x1440).'},
      {
        'type': 'image',
        'source': {
          'type': 'base64',
          'media_type': 'image/png',
          'data': image ?? data,
        },
      },
    ],
  };

  List<Map<String, Object?>> turn(List<Map<String, Object?>> results) => [
    {'role': 'user', 'content': 'Scroll the feed'},
    {
      'role': 'assistant',
      'content': [
        for (final r in results)
          {
            'type': 'tool_use',
            'id': r['tool_use_id'],
            'name': 'screen_screenshot',
            'input': <String, Object?>{},
          },
      ],
    },
    {'role': 'user', 'content': results},
  ];

  group('an OpenAI-style server', () {
    final client = LocalEndpointClient(baseUrl: 'http://localhost:1234');

    test('gets the picture as an image part, not as text', () {
      final out = client.toOpenAiMessages(
        'system',
        turn([screenshotResult('c1')]),
      );
      final tool = out.firstWhere((m) => m['role'] == 'tool');
      expect(tool['tool_call_id'], 'c1');
      expect(tool['content'], 'Screenshot captured (664x1440).');
      expect(jsonEncode(tool), isNot(contains(data)));

      // The picture follows the tool message, as a user image part.
      final index = out.indexOf(tool);
      final next = out[index + 1];
      expect(next['role'], 'user');
      final parts = next['content'] as List;
      final image =
          parts.firstWhere((p) => (p as Map)['type'] == 'image_url') as Map;
      expect((image['image_url'] as Map)['url'], 'data:image/png;base64,$data');
    });

    test(
      'several screenshots in one step keep their tool messages together',
      () {
        final out = client.toOpenAiMessages(
          'system',
          turn([
            screenshotResult('a', image: 'AAAA'),
            screenshotResult('b', image: 'BBBB'),
          ]),
        );
        final roles = out.map((m) => m['role']).toList();
        expect(roles, ['system', 'user', 'assistant', 'tool', 'tool', 'user']);
        final parts = out.last['content'] as List;
        expect(
          parts.where((p) => (p as Map)['type'] == 'image_url'),
          hasLength(2),
        );
      },
    );

    test('a text tool result is unchanged', () {
      final out = client.toOpenAiMessages('system', [
        {'role': 'user', 'content': 'hi'},
        {
          'role': 'assistant',
          'content': [
            {
              'type': 'tool_use',
              'id': 't',
              'name': 'read_screen',
              'input': <String, Object?>{},
            },
          ],
        },
        {
          'role': 'user',
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': 't',
              'content': '{"app":"Facebook"}',
            },
          ],
        },
      ]);
      expect(out.last, {
        'role': 'tool',
        'tool_call_id': 't',
        'content': '{"app":"Facebook"}',
      });
    });
  });

  group('the conversation budget', () {
    test('counts a picture as a picture, not as its base64', () {
      final tokens = MessageWindow.tokensOf(turn([screenshotResult('c1')]));
      expect(tokens, lessThan(MessageWindow.imageTokens + 500));
      expect(tokens, greaterThanOrEqualTo(MessageWindow.imageTokens));
    });

    test('keeps only the newest pictures', () {
      final messages = <Map<String, Object?>>[];
      for (var i = 0; i < 5; i++) {
        messages.addAll(
          turn([screenshotResult('s$i', image: 'IMG$i')]).skip(i == 0 ? 0 : 1),
        );
      }
      MessageWindow.keepLatestImages(messages, keep: 2);
      final encoded = jsonEncode(messages);
      expect(encoded, isNot(contains('IMG0')));
      expect(encoded, isNot(contains('IMG2')));
      expect(encoded, contains('IMG3'));
      expect(encoded, contains('IMG4'));
      expect(encoded, contains('older picture removed'));
      // The note that went with each picture stays.
      expect('Screenshot captured'.allMatches(encoded), hasLength(5));
    });

    test('an old screenshot can be dropped to fit like any other result', () {
      final messages = [
        ...turn([screenshotResult('old')]),
        {'role': 'assistant', 'content': 'next'},
        {'role': 'user', 'content': 'go on'},
      ];
      MessageWindow.trim(messages, 50);
      expect(jsonEncode(messages), isNot(contains(data)));
    });
  });
}
