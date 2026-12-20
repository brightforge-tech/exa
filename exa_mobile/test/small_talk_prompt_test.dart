import 'dart:convert';

import 'package:exa_mobile/agent/orchestrator/agent_orchestrator.dart';
import 'package:exa_mobile/agent/orchestrator/fast_router.dart';
import 'package:exa_mobile/agent/prompts/system_prompt.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/chat_message.dart';
import 'package:exa_mobile/data/repositories/behavior_repository.dart';
import 'package:exa_mobile/data/repositories/chat_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/services/ai_client/claude_client.dart';
import 'package:exa_mobile/services/ai_client/system_one_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'domain_scoping_test.dart' show buildRegistry, jsonResponse;

/// Small talk goes to the main AI with a short prompt of its own, no tools
/// and only the last few messages - not the full prompt and turn context.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase database;
  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => call.method == 'read' ? 'sk-test-key' : null,
    );
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
  });
  tearDown(() async {
    await database.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      null,
    );
  });

  String systemOf(Map<String, Object?> body) {
    final system = body['system'];
    if (system is String) return system;
    return (system as List)
        .map((b) => (b as Map)['text'] as String? ?? '')
        .join('\n');
  }

  // What happened, in order: 'main' for each main-AI request, 'tools' when
  // System One's "tools" answer comes back.
  late List<String> events;

  Future<List<Map<String, Object?>>> run(String said, double needsTools,
      {Duration toolsDelay = Duration.zero}) async {
    events = [];
    final base = DateTime(2026, 12, 18, 20);
    for (var i = 0; i < 12; i++) {
      await database.db.insert(
          'chat_messages',
          ChatMessage(
            id: 'h$i',
            role: i.isEven ? 'user' : 'assistant',
            content: 'Earlier message $i. ${'words ' * 300}',
            createdAt: base.add(Duration(minutes: i)),
          ).toRow());
    }
    final bodies = <Map<String, Object?>>[];
    final main = MockClient((request) async {
      final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
      bodies.add(body);
      events.add('main');
      return jsonResponse({
        'stop_reason': 'end_turn',
        'content': [
          {'type': 'text', 'text': "You're welcome."},
        ],
      });
    });
    final systemOne = SystemOneClient(
      baseUrl: 'http://pc:8010',
      apiKey: 'k',
      httpClient: MockClient((request) async {
        final keys =
            ((jsonDecode(request.body) as Map)['questions'] as Map).keys;
        if (keys.contains('tools')) {
          await Future<void>.delayed(toolsDelay);
          events.add('tools');
        }
        return http.Response(
            jsonEncode({
              'model': 'd1-3b',
              'answers': {
                if (keys.contains('tools'))
                  'tools': {'type': 'noul', 'noul': needsTools},
                if (keys.contains('careful'))
                  'careful': {'type': 'noul', 'noul': 0.05},
                if (keys.contains('route'))
                  'route': {
                    'type': 'choice',
                    'choice': 'tasks',
                    'probabilities': {'tasks': 0.5},
                  },
              },
            }),
            200);
      }),
    );
    final settings = SettingsRepository(database);
    await AgentOrchestrator(
      client: ClaudeClient(httpClient: main),
      registry: buildRegistry(database),
      chat: ChatRepository(database),
      behaviors: BehaviorRepository(database),
      settings: settings,
      fastRouter: FastRouter(
          settings: settings, database: database, client: systemOne),
    ).run(said);
    return bodies;
  }

  test('a thank-you is one short reply: no tools, little history', () async {
    final bodies =
        await run('Thank you, you have been really helpful today.', 0.01);
    // The router starts beside System One's answer and is stopped by it, so
    // at most the router and the reply are sent - never a tool loop.
    expect(bodies.where((b) => b['tools'] != null), isEmpty,
        reason: 'no tool loop');
    final small = bodies
        .where((b) => systemOf(b).contains('This message is conversation'))
        .toList();
    expect(small, hasLength(1));
    final body = small.single;
    expect(body['tools'], isNull);
    final system = systemOf(body);
    expect(system, contains('This message is conversation'));
    expect(system.length, lessThan(buildSmallTalkPrompt().length + 200));
    final messages = (body['messages'] as List).cast<Map>();
    expect(messages.last['content'],
        'Thank you, you have been really helpful today.',
        reason: 'no turn context block');
    expect(messages.length, lessThanOrEqualTo(3),
        reason: 'only the last couple of messages of a long history');
  });

  test('a request still gets the full prompt and its tools', () async {
    final bodies = await run('Add a task to call the bank tomorrow', 0.95);
    final loop = bodies.firstWhere((b) => b['tools'] != null);
    expect(systemOf(loop), isNot(contains('This message is conversation')));
    expect(systemOf(loop), contains('Operating rules'));
  });

  test('the router is not held back for System One\'s "tools" answer',
      () async {
    await run('Add a task to call the bank tomorrow', 0.95,
        toolsDelay: const Duration(milliseconds: 400));
    expect(events.first, 'main',
        reason: 'the router went out before the fast answer came back');
    expect(events, contains('tools'));
  });

  test('a slow System One does not hold the turn', () async {
    final watch = Stopwatch()..start();
    await run('Add a task to call the bank tomorrow', 0.95,
        toolsDelay: const Duration(milliseconds: 2500));
    expect(events.first, 'main',
        reason: 'the router started before the late answer');
    // This harness's router answers in prose, so routing fails and the
    // group pick gets System One's whole timeout, by design.
    expect(watch.elapsed, lessThan(const Duration(seconds: 6)));
  });

  test('small talk decided while the router runs still skips its answer',
      () async {
    final bodies = await run('Thank you, you have been really helpful today.',
        0.01,
        toolsDelay: FastRouter.smallTalkGrace ~/ 2);
    expect(bodies.where((b) => b['tools'] != null), isEmpty,
        reason: 'no tool loop');
    expect(
        bodies.where(
            (b) => systemOf(b).contains('This message is conversation')),
        hasLength(1));
  });
}
