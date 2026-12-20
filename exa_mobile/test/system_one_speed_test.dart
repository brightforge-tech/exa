import 'dart:convert';

import 'package:exa_mobile/agent/brain/fast_decisions.dart';
import 'package:exa_mobile/agent/orchestrator/fast_router.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/data/repositories/system_one_decision_repository.dart';
import 'package:exa_mobile/features/voice/voice_session.dart';
import 'package:exa_mobile/services/ai_client/ai_client.dart';
import 'package:exa_mobile/services/ai_client/model_calls.dart';
import 'package:exa_mobile/services/ai_client/system_one_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The speed decisions System One makes on a turn: small talk, careful
/// reasoning, a draft that already answers, and speech while thinking.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase database;
  setUp(() async {
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
  });
  tearDown(() => database.close());

  SystemOneClient client(Map<String, Object?> answers, List<Object?> asked) =>
      SystemOneClient(
        baseUrl: 'http://pc:8010',
        apiKey: 'k',
        httpClient: MockClient((request) async {
          asked.add(jsonDecode(request.body));
          return http.Response(
              jsonEncode({'model': 'd1-3b', 'answers': answers}), 200);
        }),
      );

  Map<String, Object?> choice(String c, double p) =>
      {'type': 'choice', 'choice': c, 'probabilities': {c: p}};
  Map<String, Object?> noul(double p) => {'type': 'noul', 'noul': p};

  FastRouter router(SystemOneClient c) => FastRouter(
      settings: SettingsRepository(database), database: database, client: c);

  group('the quick questions go on their own, before the group pick', () {
    test('"tools" goes on its own and first, then "careful"', () async {
      final asked = <Object?>[];
      final picks = router(client({
        'tools': noul(0.02),
        'careful': noul(0.1),
      }, asked))
          .startSpeed('thanks, that is all');
      final quiet = await picks.quiet;
      expect(quiet!.needsTools, closeTo(0.02, 1e-9));
      expect(quiet.careful, isNull);
      final speed = await picks.speed;
      expect(speed!.needsTools, closeTo(0.02, 1e-9));
      expect(speed.careful, closeTo(0.1, 1e-9));
      expect([for (final a in asked) ((a as Map)['questions'] as Map).keys.toList()],
          [['tools'], ['careful']]);
    });

    test('startAll asks tools, then careful, then the group - in order',
        () async {
      final asked = <Object?>[];
      final picks = router(client({
        'tools': noul(0.9),
        'careful': noul(0.2),
        'route': choice('calendar', 0.8),
      }, asked))
          .startAll('what is on tomorrow');
      final route = await picks.route;
      expect(route!.choice, 'calendar');
      expect((await picks.speed)!.careful, closeTo(0.2, 1e-9));
      expect([for (final a in asked) ((a as Map)['questions'] as Map).keys.single],
          ['tools', 'careful', 'route']);
    });

    test('a failed "careful" still leaves the tools answer', () async {
      var calls = 0;
      final c = SystemOneClient(
        baseUrl: 'http://pc:8010',
        apiKey: 'k',
        httpClient: MockClient((request) async {
          calls++;
          final keys = ((jsonDecode(request.body) as Map)['questions'] as Map).keys;
          if (keys.contains('careful')) return http.Response('busy', 503);
          return http.Response(
              jsonEncode({'model': 'd1-3b', 'answers': {'tools': noul(0.9)}}),
              200);
        }),
      );
      final speed = await router(c).pickSpeed('add a task');
      expect(calls, 2);
      expect(speed!.needsTools, closeTo(0.9, 1e-9));
      expect(speed.careful, isNull);
    });

    test('pick asks only the group question', () async {
      final asked = <Object?>[];
      await router(client({'route': choice('email', 0.9)}, asked))
          .pick('any new mail?');
      expect(((asked.single as Map)['questions'] as Map).keys, ['route']);
    });

    test('speed off: no quick questions', () async {
      final asked = <Object?>[];
      final settings = SettingsRepository(database);
      await settings.setValue(FastRouter.keySpeed, 'off');
      final speed = await FastRouter(
              settings: settings,
              database: database,
              client: client({'tools': noul(0.01)}, asked))
          .pickSpeed('thanks');
      expect(speed, isNull);
      expect(asked, isEmpty);
    });
  });

  group('turn hints', () {
    FastRoute speed(double tools, {double careful = 0.1}) => FastRoute(
        choice: '', probability: 0, needsTools: tools, careful: careful);
    const noneRoute =
        FastRoute(choice: FastRouter.none, probability: 0.9);

    test('all but sure, small talk on the quick answer alone', () {
      expect(TurnHints.from(speed(0.02), lastAssistant: 'Done.').smallTalk,
          isTrue);
    });

    test('less sure, small talk only with a confident "none" group', () {
      expect(TurnHints.from(speed(0.08), lastAssistant: 'Done.').smallTalk,
          isFalse);
      expect(
          TurnHints.from(speed(0.08),
                  route: noneRoute, lastAssistant: 'Done.')
              .smallTalk,
          isTrue);
      expect(
          TurnHints.from(speed(0.3), route: noneRoute, lastAssistant: 'Done.')
              .smallTalk,
          isFalse);
    });

    test('never after a question: a "yes" there is an approval', () {
      expect(
          TurnHints.from(speed(0.01),
                  lastAssistant: 'Shall I delete the past ones?')
              .smallTalk,
          isFalse);
    });

    test('a short reply to a question is its answer; a full sentence is not',
        () {
      for (final reply in ['Yes', 'No thanks', 'sure, do it', 'yes please do that']) {
        expect(
            TurnHints.from(speed(0.01),
                    lastAssistant: 'Hi! How can I help?', message: reply)
                .smallTalk,
            isFalse,
            reason: reply);
      }
      expect(
          TurnHints.from(speed(0.01),
                  lastAssistant: 'Hi! How can I help?',
                  message: 'Thank you, you have been really helpful today.')
              .smallTalk,
          isTrue);
    });

    test('careful comes from the quick answer', () {
      expect(
          TurnHints.from(speed(0.9, careful: 0.85), lastAssistant: null)
              .careful,
          isTrue);
    });
  });

  group('tool step levels', () {
    test('small talk skips thinking on the first step only', () {
      expect(
          ModelCalls.toolStep(
              escalated: false, domains: {'core'}, smallTalk: true),
          ModelCall.smallTalk);
      expect(ModelCall.smallTalk.effort, ReasoningEffort.none);
      expect(
          ModelCalls.toolStep(
              escalated: false,
              domains: {'core'},
              smallTalk: true,
              firstStep: false),
          ModelCall.actEveryday);
    });

    test('careful raises an everyday step; nothing lowers a complex one', () {
      expect(
          ModelCalls.toolStep(
              escalated: false, domains: {'tasks'}, careful: true),
          ModelCall.actComplex);
      expect(
          ModelCalls.toolStep(
              escalated: false, domains: {'apps'}, smallTalk: true),
          ModelCall.actComplex);
      expect(
          ModelCalls.toolStep(
              escalated: true, domains: {'core'}, smallTalk: true),
          ModelCall.actComplex);
    });
  });

  group('draft check', () {
    test('a confident yes is returned and recorded', () async {
      final asked = <Object?>[];
      final p = await router(client({'complete': noul(0.93)}, asked))
          .draftAnswers(
              request: "what's next on my schedule",
              draft: 'Dentist at 10.',
              reason: 'too_short');
      expect(p, closeTo(0.93, 1e-9));
      expect((asked.single as Map)['state'], contains('Dentist at 10.'));
      final rows = await SystemOneDecisionRepository(database)
          .list(purpose: FastDecisions.purposeDraftComplete);
      expect(rows.single.applied, isTrue);
    });

    test('hard reasons are never offered to it', () {
      expect(FastRouter.softRewriteReasons,
          isNot(contains(anyOf('tool_failed', 'changed_something',
              'escalated', 'not_prose', 'names_a_tool'))));
    });

    test('unreachable: null, so the reply is rewritten as before', () async {
      final r = FastRouter(
          settings: SettingsRepository(database),
          database: database,
          client: SystemOneClient(
              baseUrl: 'http://pc:8010',
              httpClient:
                  MockClient((_) async => http.Response('nope', 500))));
      expect(
          await r.draftAnswers(request: 'x', draft: 'y', reason: 'too_short'),
          isNull);
    });
  });

  group('speech while thinking', () {
    test('a sure answer is used, an unsure one falls back', () async {
      final asked = <Object?>[];
      expect(
          await router(client({'speech': choice('new_request', 0.9)}, asked))
              .speechWhileWorking(
                  request: 'text Flo', said: 'actually what is the weather'),
          'new_request');
      expect(
          await router(client({'speech': choice('cancel', 0.5)}, asked))
              .speechWhileWorking(request: 'text Flo', said: 'hmm no'),
          isNull);
    });

    test('maps onto the session\'s actions', () {
      expect(whileThinkingFrom('addition'), WhileThinking.amend);
      expect(whileThinkingFrom('new_request'), WhileThinking.replace);
      expect(whileThinkingFrom('cancel'), WhileThinking.cancel);
      expect(whileThinkingFrom('not_for_assistant'), WhileThinking.ignore);
      expect(whileThinkingFrom(null), isNull);
    });
  });

  group('warm-up', () {
    test('opens the connection with a request that does no model work',
        () async {
      final seen = <String>[];
      final client = SystemOneClient(
        baseUrl: 'https://pc:10000/',
        apiKey: 'k',
        httpClient: MockClient((request) async {
          seen.add('${request.method} ${request.url.path}');
          return http.Response('404 page not found', 404);
        }),
      );
      await client.warmUp();
      expect(seen, ['GET /health']);
    });

    test('an unreachable model does not fail it', () async {
      final client = SystemOneClient(
        baseUrl: 'https://pc:10000',
        httpClient: MockClient((_) async => throw Exception('no route')),
      );
      await client.warmUp();
    });
  });
}
