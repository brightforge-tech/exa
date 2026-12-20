import 'dart:convert';

import 'package:exa_mobile/agent/models/turn_contract.dart';
import 'package:exa_mobile/agent/orchestrator/agent_orchestrator.dart';
import 'package:exa_mobile/agent/orchestrator/fast_router.dart';
import 'package:exa_mobile/agent/services/draft_delivery.dart';
import 'package:exa_mobile/data/database/app_database.dart';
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

/// A right first draft is not thrown away (2026-12-19): the turn on the
/// device where the model answered without the lookup the router planned,
/// and the rewrite - told the lookup was "not done" - replaced the answer
/// with "I couldn't". And System One's draft check no longer delays a turn
/// that is rewritten anyway: the rewrite starts beside it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('answersInWords', () {
    ContractAction action(String description) =>
        ContractAction(id: 'a1', description: description, required: true);
    CompletionContract contract(List<ContractAction> actions) =>
        CompletionContract(
          id: 'c1',
          agentTurnId: 't1',
          originalRequest: 'r',
          domains: const {},
          actions: actions,
          requiredOutputs: const {},
          requiresConfirmation: false,
          requiresSynthesis: true,
          requiresVerification: false,
          createdAt: DateTime(2026, 12, 19),
        );
    const tools = ['web_search', 'read_web_page', 'list_tasks', 'create_task'];
    const web = {'web_search', 'read_web_page'};
    bool offered(String draft, String planned) => DraftDelivery.answersInWords(
          draft: draft,
          request: 'What is the capital of Australia?',
          contract: contract([action(planned)]),
          toolNames: tools,
          generalLookupTools: web,
        );
    const answer = 'The capital of Australia is Canberra, not Sydney - it was '
        'chosen as a compromise between Sydney and Melbourne.';

    test('a web lookup answered from what the model knows is offered', () {
      expect(offered(answer, 'web_search'), isTrue);
    });

    test("a lookup of the user's own data is never offered", () {
      expect(
          offered('You have two open tasks: call the bank and book the MOT.',
              'list_tasks'),
          isFalse);
    });

    test('a draft that claims to have done something is not offered', () {
      expect(offered("I've added a task to look up Canberra for you later.",
              'web_search'),
          isFalse);
    });

    test('a draft that names a tool or states an unseen date is not offered',
        () {
      expect(offered('$answer (via web_search)', 'web_search'), isFalse);
      expect(offered('$answer It became the capital on 9 May 1927.',
              'web_search'),
          isFalse);
    });

    test('as the turn sees it: marked answered, search matched beside it', () {
      // With no tool run the resolver marks the action completed, and name
      // matching puts the own-data `search` beside `web_search`.
      expect(
          DraftDelivery.answersInWords(
            draft: answer,
            request: 'r',
            contract: contract([
              action('Search the web for the capital of Australia')
                  .copyWith(status: ContractItemStatus.completed),
            ]),
            toolNames: [...tools, 'search'],
            generalLookupTools: web,
          ),
          isTrue);
      expect(
          DraftDelivery.answersInWords(
            draft: 'You have two open tasks: call the bank and book the MOT.',
            request: 'r',
            contract: contract([
              action('search tasks for the bank')
                  .copyWith(status: ContractItemStatus.completed),
            ]),
            toolNames: [...tools, 'search'],
            generalLookupTools: web,
          ),
          isFalse);
    });

    test('nothing planned: nothing to offer it over', () {
      expect(
          DraftDelivery.answersInWords(
            draft: answer,
            request: 'r',
            contract: contract(const []),
            toolNames: tools,
            generalLookupTools: web,
          ),
          isFalse);
    });
  });

  group('a turn', () {
    late AppDatabase database;
    late List<String> events;
    late double draftComplete;
    late Duration verdictDelay;
    late String planned;

    setUp(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async => call.method == 'read' ? 'sk-test-key' : null,
      );
      database = AppDatabase();
      await database.open(overridePath: inMemoryDatabasePath);
      events = [];
      draftComplete = 0.93;
      verdictDelay = Duration.zero;
      planned = 'web_search';
    });
    tearDown(() async {
      // Late System One answers are recorded after the turn returns.
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await database.close();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        null,
      );
    });

    const draft = 'The capital of Australia is Canberra, not Sydney - it was '
        'chosen as a compromise between Sydney and Melbourne.';
    const refusal = "I couldn't look that up, so I can't answer right now.";

    String systemOf(Map<String, Object?> body) {
      final system = body['system'];
      if (system is String) return system;
      return (system as List)
          .map((b) => (b as Map)['text'] as String? ?? '')
          .join('\n');
    }

    Map<String, Object?> text(String value) => {
          'stop_reason': 'end_turn',
          'content': [
            {'type': 'text', 'text': value},
          ],
        };

    Future<AgentTurnResult> ask() async {
      final main = MockClient((request) async {
        final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
        final system = systemOf(body);
        if (system.contains('You are completing an already-executed')) {
          events.add('rewrite');
          return jsonResponse(text(jsonEncode({
            'message': refusal,
            'included_outputs': ['summary'],
            'claims': <Object>[],
            'includes_failure_report': true,
          })));
        }
        if (system.contains('Correct only the user-facing response')) {
          events.add('repair');
          return jsonResponse(text(jsonEncode({
            'message': refusal,
            'included_outputs': ['summary'],
            'claims': <Object>[],
            'includes_failure_report': true,
          })));
        }
        if (body['tools'] == null) {
          events.add('router');
          return jsonResponse(text(jsonEncode({
            'domains': [planned == 'web_search' ? 'web' : 'tasks'],
            'actions': [
              {'description': planned, 'required': true},
            ],
            'response_outputs': ['summary'],
            'requires_confirmation': false,
            'requires_synthesis': true,
            'requires_verification': true,
          })));
        }
        // The tool loop answers at once, without the planned lookup.
        events.add('draft');
        return jsonResponse(text(draft));
      });
      final systemOne = SystemOneClient(
        baseUrl: 'http://pc:8010',
        apiKey: 'k',
        httpClient: MockClient((request) async {
          final keys =
              ((jsonDecode(request.body) as Map)['questions'] as Map).keys;
          if (keys.contains('complete')) {
            await Future<void>.delayed(verdictDelay);
            events.add('verdict');
          }
          return http.Response(
              jsonEncode({
                'model': 'd1-3b',
                'answers': {
                  if (keys.contains('tools'))
                    'tools': {'type': 'noul', 'noul': 0.95},
                  if (keys.contains('careful'))
                    'careful': {'type': 'noul', 'noul': 0.05},
                  if (keys.contains('complete'))
                    'complete': {'type': 'noul', 'noul': draftComplete},
                  if (keys.contains('route'))
                    'route': {
                      'type': 'choice',
                      'choice': 'web',
                      'probabilities': {'web': 0.5},
                    },
                },
              }),
              200);
        }),
      );
      final settings = SettingsRepository(database);
      return AgentOrchestrator(
        client: ClaudeClient(httpClient: main),
        registry: buildRegistry(database),
        chat: ChatRepository(database),
        behaviors: BehaviorRepository(database),
        settings: settings,
        fastRouter:
            FastRouter(settings: settings, database: database, client: systemOne),
      ).run('What is the capital of Australia?');
    }

    test('a right answer written without the web lookup is kept', () async {
      final result = await ask();
      expect(events, contains('verdict'), reason: 'System One was asked');
      expect(result.assistantText, draft);
      expect(result.diagnostics?.draftDelivered, isTrue,
          reason: result.diagnostics?.draftRewrittenBecause);
      expect(result.diagnostics?.draftKeptOver, isNotNull);
      expect(events, isNot(contains('repair')));
    });

    test('a draft System One doubts is rewritten as before', () async {
      draftComplete = 0.2;
      final result = await ask();
      expect(events, contains('rewrite'));
      expect(result.diagnostics?.draftDelivered, isNot(isTrue));
    });

    test('the rewrite starts beside the check, not after it', () async {
      draftComplete = 0.2;
      verdictDelay = const Duration(milliseconds: 600);
      final watch = Stopwatch()..start();
      await ask();
      final rewrite = events.indexOf('rewrite');
      final verdict = events.indexOf('verdict');
      expect(rewrite, isNonNegative);
      expect(verdict, isNonNegative);
      expect(rewrite, lessThan(verdict),
          reason: 'the rewrite was sent before the check came back');
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test("an unread lookup of the user's own data is not offered", () async {
      planned = 'list_tasks';
      final result = await ask();
      expect(events, isNot(contains('verdict')),
          reason: 'System One is not asked to vouch for unread data');
      expect(events, contains('rewrite'));
      expect(result.diagnostics?.draftDelivered, isNot(isTrue));
    });
  });
}
