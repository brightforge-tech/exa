import 'dart:convert';

import 'package:exa_mobile/agent/brain/fast_decisions.dart';
import 'package:exa_mobile/agent/models/turn_contract.dart';
import 'package:exa_mobile/agent/orchestrator/domain_router.dart';
import 'package:exa_mobile/agent/orchestrator/fast_router.dart';
import 'package:exa_mobile/agent/tools/tool_domains.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/data/repositories/system_one_decision_repository.dart';
import 'package:exa_mobile/services/ai_client/system_one_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Tool-group routing by the fast decision model, beside the main router:
/// it may add a group or stand in for a failed router, never remove one.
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

  tearDown(() async {
    await database.close();
  });

  DomainRoutingResult routed(Set<String>? domains,
          {Set<String> requiredTools = const {}}) =>
      DomainRoutingResult(
        domains: domains,
        actions: const [],
        responseOutputs: const {ResponseOutputType.rundown},
        requiresConfirmation: true,
        requiresSynthesis: false,
        primaryGoal: 'goal',
        risk: 'high',
        requiredTools: requiredTools,
      );

  Set<String> toolsOf(String domain) => {'${domain}_a', '${domain}_b'};

  FastRoute pick(String choice, [double p = 0.95]) =>
      FastRoute(choice: choice, probability: p);

  group('apply', () {
    test('adds a group the router missed when sure, keeping the contract', () {
      final r = FastRouter.apply(
        routing: routed({'tasks'}, requiredTools: {'create_task'}),
        fast: pick('email'),
        toolsOf: toolsOf,
      );
      expect(r.use, FastRouteUse.added);
      expect(r.routing!.domains, {'tasks', 'email'});
      expect(r.routing!.requiredTools,
          {'create_task', 'email_a', 'email_b'});
      expect(r.routing!.primaryGoal, 'goal');
      expect(r.routing!.risk, 'high');
      expect(r.routing!.requiresConfirmation, isTrue);
      expect(r.routing!.responseOutputs, {ResponseOutputType.rundown});
    });

    test('leaves exact tools empty when the router named none', () {
      final r = FastRouter.apply(
          routing: routed({'tasks'}), fast: pick('email'), toolsOf: toolsOf);
      expect(r.routing!.requiredTools, isEmpty);
      expect(r.routing!.domains, {'tasks', 'email'});
    });

    test('below the cutoff it only observes', () {
      final original = routed({'tasks'});
      final r = FastRouter.apply(
          routing: original, fast: pick('email', 0.79), toolsOf: toolsOf);
      expect(r.use, FastRouteUse.observed);
      expect(identical(r.routing, original), isTrue);
    });

    test('agreeing changes nothing', () {
      final original = routed({'tasks', 'email'});
      final r = FastRouter.apply(
          routing: original, fast: pick('email'), toolsOf: toolsOf);
      expect(r.use, FastRouteUse.agreed);
      expect(identical(r.routing, original), isTrue);
    });

    test('never removes groups: a sure "none" beside routed groups observes',
        () {
      final original = routed({'tasks'});
      final r = FastRouter.apply(
          routing: original, fast: pick(FastRouter.none), toolsOf: toolsOf);
      expect(r.use, FastRouteUse.observed);
      expect(r.routing!.domains, {'tasks'});
    });

    test('a router that asked for every tool is left alone', () {
      final r = FastRouter.apply(
          routing: routed(null), fast: pick('email'), toolsOf: toolsOf);
      expect(r.use, FastRouteUse.observed);
      expect(r.routing!.domains, isNull);
    });

    test('stands in for a failed router with a conservative contract', () {
      final r = FastRouter.apply(
          routing: null, fast: pick('calendar'), toolsOf: toolsOf);
      expect(r.use, FastRouteUse.stoodIn);
      expect(r.routing!.domains, {'calendar'});
      expect(r.routing!.structured, isFalse);
      expect(r.routing!.requiresSynthesis, isTrue);
      expect(r.routing!.responseOutputs, {ResponseOutputType.confirmation});
    });

    test('a sure "none" for a failed router scopes to navigation only', () {
      final r = FastRouter.apply(
          routing: null, fast: pick(FastRouter.none), toolsOf: toolsOf);
      expect(r.use, FastRouteUse.stoodIn);
      expect(r.routing!.domains, isEmpty);
    });

    test('an unsure pick does not stand in: every tool, as before', () {
      final r = FastRouter.apply(
          routing: null, fast: pick('calendar', 0.5), toolsOf: toolsOf);
      expect(r.use, FastRouteUse.observed);
      expect(r.routing, isNull);
    });

    test('an unknown group is never added', () {
      final r = FastRouter.apply(
          routing: routed({'tasks'}), fast: pick('weather'), toolsOf: toolsOf);
      expect(r.use, FastRouteUse.observed);
      expect(r.routing!.domains, {'tasks'});
      final failed = FastRouter.apply(
          routing: null, fast: pick('weather'), toolsOf: toolsOf);
      expect(failed.routing, isNull);
    });

    test('no pick, no change', () {
      final original = routed({'tasks'});
      final r = FastRouter.apply(
          routing: original, fast: null, toolsOf: toolsOf);
      expect(r.use, FastRouteUse.observed);
      expect(identical(r.routing, original), isTrue);
    });
  });

  test('"none" agrees with navigation-only routing', () {
    expect(FastRouter.agrees(FastRouter.none, {}), isTrue);
    expect(FastRouter.agrees(FastRouter.none, {ToolDomains.core}), isTrue);
    expect(FastRouter.agrees(FastRouter.none, {'tasks'}), isFalse);
    expect(FastRouter.agrees('tasks', {'tasks', 'email'}), isTrue);
  });

  test('the question offers every selectable group plus none', () {
    expect(FastRouter.question.options.keys.toSet(),
        {...ToolDomains.selectable.keys, FastRouter.none});
    expect(FastRouter.stateFor('x' * 2000).length,
        lessThan(FastRouter.maxMessageChars + 60));
  });

  group('pick', () {
    SystemOneClient client(MockClient mock) => SystemOneClient(
        baseUrl: 'http://pc:8010', apiKey: 'k', httpClient: mock);

    MockClient answering(String choice, double p, List<Object?> asked) =>
        MockClient((request) async {
          asked.add(jsonDecode(request.body));
          return http.Response(
              jsonEncode({
                'model': 'd1-3b',
                'answers': {
                  'route': {
                    'type': 'choice',
                    'choice': choice,
                    'probabilities': {choice: p},
                  }
                }
              }),
              200);
        });

    test('asks one choice question about the message', () async {
      final asked = <Object?>[];
      final router = FastRouter(
          settings: SettingsRepository(database),
          database: database,
          client: client(answering('email', 0.93, asked)));
      final fast = await router.pick('Any new emails from Brightwater?');
      expect(fast!.choice, 'email');
      expect(fast.probability, closeTo(0.93, 1e-9));
      expect(fast.model, 'd1-3b');
      final body = asked.single as Map;
      expect(body['state'], contains('Any new emails from Brightwater?'));
      expect(((body['questions'] as Map)['route'] as Map)['type'], 'choice');
    });

    test('turned off, it asks nothing', () async {
      final asked = <Object?>[];
      final settings = SettingsRepository(database);
      await settings.setValue(FastRouter.keyEnabled, 'off');
      final router = FastRouter(
          settings: settings,
          database: database,
          client: client(answering('email', 0.93, asked)));
      expect(await router.pick('Any new emails?'), isNull);
      expect(asked, isEmpty);
    });

    test('with no model set up, it asks nothing', () async {
      final router = FastRouter(
          settings: SettingsRepository(database), database: database);
      expect(await router.pick('Any new emails?'), isNull);
    });

    test('a failing server is a null pick, not an error', () async {
      final router = FastRouter(
          settings: SettingsRepository(database),
          database: database,
          client: client(
              MockClient((_) async => http.Response('{"detail":"x"}', 500))));
      expect(await router.pick('Any new emails?'), isNull);
    });
  });

  test('records each pick against the router and summarizes agreement',
      () async {
    final router = FastRouter(
        settings: SettingsRepository(database), database: database);
    await router.record(
        routerAnswer: routed({'email', 'tasks'}),
        fast: pick('email'),
        use: FastRouteUse.agreed);
    await router.record(
        routerAnswer: routed({'tasks'}),
        fast: pick('email'),
        use: FastRouteUse.added);
    await router.record(
        routerAnswer: null, fast: pick('calendar'), use: FastRouteUse.stoodIn);
    await router.record(
        routerAnswer: routed({}),
        fast: pick(FastRouter.none, 0.6),
        use: FastRouteUse.observed);

    final rows = await SystemOneDecisionRepository(database)
        .list(purpose: FastDecisions.purposeRoute);
    expect(rows, hasLength(4));
    expect(rows.map((r) => r.subject).toSet(),
        {'router:email,tasks', 'router:tasks', 'router:failed', 'router:'});
    final s = FastRouter.summarize(rows);
    expect(s.total, 4);
    expect(s.compared, 3); // the failed one has nothing to agree with
    expect(s.agreed, 2);
    expect(s.applied, 2);
  });
}
