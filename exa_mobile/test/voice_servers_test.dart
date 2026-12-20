import 'dart:async';
import 'dart:convert';

import 'package:exa_mobile/features/settings/voice_servers_screen.dart';
import 'package:exa_mobile/services/voice/phonon_playback.dart';
import 'package:exa_mobile/services/voice/speech_output.dart';
import 'package:exa_mobile/services/voice/voice_servers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Tts extends Fake implements FlutterTts {
  final spoken = <String>[];
  @override
  Future<dynamic> awaitSpeakCompletion(bool value) async => 1;
  @override
  Future<dynamic> setSpeechRate(double value) async => 1;
  @override
  Future<dynamic> setPitch(double value) async => 1;
  @override
  Future<dynamic> stop() async => 1;
  @override
  Future<dynamic> speak(String text, {bool focus = false}) async {
    spoken.add(text);
    return 1;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const pcm = MethodChannel('com.brightforge.exa/pcm');
  final servers = VoiceServers(
    qwenUrl: 'https://chat.test/',
    phononUrl: 'https://voice.test:8443/v1/',
    qwenKey: 'chat-token',
    phononKey: 'voice-token',
  );
  final calls = <MethodCall>[];
  late _Tts local;

  setUp(() {
    local = _Tts();
    calls.clear();
    messenger.setMockMethodCallHandler(pcm, (call) async {
      calls.add(call);
      return null;
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(pcm, null));

  testWidgets('idle connections expire and never cross server origins', (
    tester,
  ) async {
    final a = Uri.parse('https://test.local/v1');
    final b = Uri.parse('https://test.local:8443');
    final client = MockClient((_) async => http.Response('', 200));
    VoiceConnections.release(a, client);
    final other = VoiceConnections.take(b);
    expect(other, isNot(same(client)));
    other.close();
    expect(VoiceConnections.take(a), same(client));
    VoiceConnections.release(a, client);
    await tester.pump(const Duration(seconds: 13));
    expect(VoiceConnections.take(a), same(client));
    VoiceConnections.release(a, client);
    await tester.pump(const Duration(seconds: 61));
    final fresh = VoiceConnections.take(a);
    expect(fresh, isNot(same(client)));
    fresh.close();
  });

  test(
    'HTTPS origins only, no queries, credentials in URI or custom paths',
    () {
      for (final url in [
        'http://chat.test',
        'https://abc@chat.test',
        'https://chat.test/chat',
        'https://chat.test?key=abc',
        '',
      ]) {
        expect(
          () => VoiceServers(
            qwenUrl: url,
            phononUrl: 'https://voice.test',
            qwenKey: 'k',
            phononKey: 'p',
          ),
          throwsFormatException,
        );
      }
      expect(
        VoiceServers.decode(servers.encode()).phonon.toString(),
        'https://voice.test:8443/v1',
      );
    },
  );

  http.Response decision(Object content) => http.Response(
    jsonEncode({
      'done': true,
      'message': {'content': jsonEncode(content)},
    }),
    200,
  );

  test('a prepared reply is reused only for the unchanged utterance', () async {
    final calls = <String>[];
    final turn = VoiceTurn((text) async {
      calls.add(text);
      return 'Hi!';
    });
    expect(turn.prepare('How are you'), isTrue);
    expect(turn.prepare('How are you?'), isTrue);
    expect(await turn.reply('How are you?'), 'Hi!');
    expect(await turn.reply('Hello, check my email'), isNull);
    expect(turn.prepare('check my email'), isFalse);
    expect(calls, ['How are you']);
  });

  test('only isolated greetings and acknowledgements skip Qwen', () async {
    final turn = VoiceTurn((_) => fail('unnecessary request'));
    expect(await turn.reply('Hello, Exa!'), 'Hi! How can I help?');
    expect(await turn.reply('Thank you'), "You're welcome.");
    expect(await turn.reply('Are you there?'), "Yes, I'm here.");
    expect(await turn.reply('Hello Exa, email Jim'), isNull);
    expect(await turn.reply('Thanks, now delete that'), isNull);
  });

  test('Qwen receives only the social turn and its own credential', () async {
    var sent = 0;
    final answer = await servers.reply(
      'Hello, Exa!',
      createClient: () => MockClient((r) async {
        sent++;
        expect(r.url.toString(), 'https://chat.test/api/chat');
        expect(r.followRedirects, isFalse);
        expect(r.headers['authorization'], 'Bearer chat-token');
        final body = jsonDecode(r.body);
        expect(body['model'], 'qwen3:0.6b');
        expect(body['think'], isFalse);
        expect(body['keep_alive'], -1);
        expect(body['options']['num_ctx'], 2048);
        expect(body['messages'].last['content'], 'Hello, Exa!');
        expect(body['format']['required'], ['action', 'reply']);
        return decision({'action': 'reply', 'reply': 'Hi there!'});
      }),
    );
    expect(answer, 'Hi there!');
    expect(sent, 1);
    for (final words in [
      'Hello, send it',
      'hey exa check email',
      'yes',
      'Actually, tomorrow',
      'call Sam',
      'What is my next event?',
      'okay',
    ]) {
      expect(
        await servers.reply(words, createClient: () => fail('leaked')),
        isNull,
      );
    }
  });

  test(
    'bad schema, handoff, timeout and outages return control to Exa',
    () async {
      for (final response in [
        decision({'action': 'delegate', 'reply': 'I sent it.'}),
        decision({'action': 'delete', 'reply': 'Done'}),
        decision({'action': 'reply', 'reply': '<think>hidden'}),
        http.Response('broken', 200),
        http.Response('unauthorized', 401),
      ]) {
        expect(
          await servers.reply(
            'Hello',
            createClient: () => MockClient((_) async => response),
          ),
          isNull,
        );
      }
      expect(
        await servers.reply(
          'Hello',
          timeout: const Duration(milliseconds: 5),
          createClient: () =>
              MockClient((_) => Completer<http.Response>().future),
        ),
        isNull,
      );
    },
  );

  SpeechOutput output(http.Client client) => SpeechOutput(
    tts: local,
    servers: () async => servers,
    playback: () => PhononPlayback(client),
  );

  test(
    'Phonon plays aligned samples across packets and drains before completing',
    () async {
      final client = MockClient.streaming((r, body) async {
        expect(r.url.toString(), 'https://voice.test:8443/v1/audio/speech');
        expect(r.headers['authorization'], 'Bearer voice-token');
        expect(r.followRedirects, isFalse);
        final request = jsonDecode(await body.bytesToString());
        expect(request['response_format'], 'pcm');
        expect(request['input'], 'Hi.');
        return http.StreamedResponse(
          Stream.fromIterable([
            [1],
            [2, 3, 4, 5],
            [6],
          ]),
          200,
          headers: {'content-type': 'audio/pcm'},
        );
      });
      expect(await output(client).speak('**Hi**'), isTrue);
      expect(calls.map((c) => c.method), ['write', 'write', 'drain', 'stop']);
      expect(calls.first.arguments['data'], [1, 2, 3, 4]);
      expect(calls[1].arguments['data'], [5, 6]);
      expect(local.spoken, isEmpty);
    },
  );

  test('unavailable before first sample falls back exactly once', () async {
    final voice = output(MockClient((_) async => http.Response('busy', 429)));
    expect(await voice.speak('Please wait.'), isTrue);
    expect(local.spoken, ['Please wait.']);
    expect(calls, isEmpty);
  });

  test('disconnect mid-sentence never replays on the phone', () async {
    final client = MockClient(
      (_) async => http.Response.bytes(
        [1, 2, 3],
        200,
        headers: {'content-type': 'audio/pcm'},
      ),
    );
    expect(await output(client).speak('Hello'), isFalse);
    expect(calls.map((c) => c.method), ['write', 'stop']);
    expect(local.spoken, isEmpty);
  });

  test(
    'stop while waiting for headers suppresses late speech and fallback',
    () async {
      final pending = Completer<http.Response>();
      final sent = Completer<void>();
      final voice = output(
        MockClient((_) {
          sent.complete();
          return pending.future;
        }),
      );
      final result = voice.speak('Hello');
      await sent.future;
      await voice.stop();
      pending.complete(http.Response('failed', 500));
      expect(await result, isFalse);
      expect(calls, isEmpty);
      expect(local.spoken, isEmpty);
    },
  );

  test(
    'an interruption during playback flushes PCM and drops late chunks',
    () async {
      final bytes = StreamController<List<int>>();
      final written = Completer<void>();
      messenger.setMockMethodCallHandler(pcm, (call) async {
        calls.add(call);
        if (call.method == 'write') written.complete();
        return null;
      });
      final voice = output(
        MockClient.streaming(
          (_, _) async => http.StreamedResponse(
            bytes.stream,
            200,
            headers: {'content-type': 'audio/pcm'},
          ),
        ),
      );
      final result = voice.speak('Hello');
      bytes.add([1, 2]);
      await written.future;
      await voice.stop();
      bytes.add([3, 4]);
      unawaited(bytes.close());
      expect(await result, isFalse);
      expect(calls.map((c) => c.method), ['write', 'stop']);
      expect(local.spoken, isEmpty);
    },
  );

  testWidgets('paste, opt in and disconnect with secure storage', (
    tester,
  ) async {
    const secure = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    String? saved;
    messenger.setMockMethodCallHandler(secure, (call) async {
      if (call.method == 'write') saved = call.arguments['value'];
      if (call.method == 'delete') saved = null;
      return call.method == 'read' ? saved : null;
    });
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData'
          ? {
              'text':
                  'Phonon\nhttps://voice.test:8443/v1\nph-example\nqwen3:0.6b\nhttps://chat.test\nsk-qwen-example',
            }
          : null,
    );
    addTearDown(() {
      messenger.setMockMethodCallHandler(secure, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });
    await tester.pumpWidget(const MaterialApp(home: VoiceServersScreen()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste both server details'));
    await tester.pumpAndSettle();
    expect(saved, isNull);
    expect(
      tester
          .widgetList<TextField>(find.byType(TextField))
          .where((e) => e.obscureText),
      hasLength(2),
    );
    await tester.ensureVisible(find.text('Save and enable'));
    await tester.tap(find.text('Save and enable'));
    await tester.pumpAndSettle();
    expect(VoiceServers.decode(saved!).phonon, servers.phonon);
    expect(find.text('Test both servers'), findsOneWidget);
    expect(find.text('Test quick reply'), findsOneWidget);
    await tester.ensureVisible(find.text('Disconnect and remove keys'));
    await tester.tap(find.text('Disconnect and remove keys'));
    await tester.pumpAndSettle();
    expect(saved, isNull);
  });
}
