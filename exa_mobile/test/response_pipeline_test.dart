import 'dart:convert';

import 'package:exa_mobile/agent/models/tool_execution_record.dart';
import 'package:exa_mobile/agent/models/turn_contract.dart';
import 'package:exa_mobile/agent/orchestrator/agent_intelligence.dart';
import 'package:exa_mobile/agent/orchestrator/agent_orchestrator.dart';
import 'package:exa_mobile/agent/services/draft_delivery.dart';
import 'package:exa_mobile/agent/services/execution_report_builder.dart';
import 'package:exa_mobile/agent/services/response_synthesizer.dart';
import 'package:exa_mobile/agent/tools/tool_registry.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/api_connection.dart';
import 'package:exa_mobile/data/repositories/api_connection_repository.dart';
import 'package:exa_mobile/data/repositories/behavior_repository.dart';
import 'package:exa_mobile/data/repositories/browser_context_repository.dart';
import 'package:exa_mobile/data/repositories/chat_repository.dart';
import 'package:exa_mobile/data/repositories/diagnostics_repository.dart';
import 'package:exa_mobile/data/repositories/dynamic_screen_repository.dart';
import 'package:exa_mobile/data/repositories/email_repository.dart';
import 'package:exa_mobile/data/repositories/idempotency_repository.dart';
import 'package:exa_mobile/data/repositories/job_repository.dart';
import 'package:exa_mobile/data/repositories/mail_account_repository.dart';
import 'package:exa_mobile/data/repositories/pending_calendar_repository.dart';
import 'package:exa_mobile/data/repositories/reminder_repository.dart';
import 'package:exa_mobile/data/repositories/schedule_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/data/repositories/task_repository.dart';
import 'package:exa_mobile/data/repositories/tool_call_repository.dart';
import 'package:exa_mobile/services/ai_client/claude_client.dart';
import 'package:exa_mobile/services/ai_client/local_endpoint_client.dart';
import 'package:exa_mobile/services/api/api_connector.dart';
import 'package:exa_mobile/services/background_jobs/job_runner.dart';
import 'package:exa_mobile/services/browser/browser_bridge.dart';
import 'package:exa_mobile/services/calendar/device_calendar_service.dart';
import 'package:exa_mobile/services/mail/mail_service.dart';
import 'package:exa_mobile/services/notifications/notification_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The reply pipeline on the turn that exposed it: "what's the total on
/// outstanding invoices", answered by a model that asked for the wrong
/// operation first, then found and read the invoices.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => call.method == 'read' ? 'sk-test-key' : null,
    );
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      null,
    );
  });

  http.Response json(Object body) => http.Response(jsonEncode(body), 200,
      headers: {'content-type': 'application/json'});

  Map<String, Object?> text(String value) => {
        'stop_reason': 'end_turn',
        'content': [
          {'type': 'text', 'text': value},
        ],
      };

  Map<String, Object?> envelope(String message,
          {List<String> outputs = const ['summary']}) =>
      text(jsonEncode({
        'message': message,
        'included_outputs': outputs,
        'claims': <Object>[],
        'includes_failure_report': false,
      }));

  const goodDraft = 'You have two unpaid invoices in Acme ERP, totalling '
      '2,000: INV-1 and INV-2, at 1,000 each.';

  /// What the model is asked, by stage.
  late List<String> rewritePrompts;
  late List<String> repairPrompts;
  late List<String> erpCalls;

  /// Per test: the draft the tool loop ends with, and what the rewrite and
  /// repair calls answer (null: that call must not happen).
  late String draft;
  late Map<String, Object?>? rewriteReply;
  late Map<String, Object?>? repairReply;

  String promptOf(Map<String, Object?> body) => [
        for (final message in body['messages'] as List)
          if ((message as Map)['content'] is String)
            message['content'] as String
          else
            jsonEncode(message['content']),
      ].join('\n');

  MockClient model() => MockClient((request) async {
        final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
        final system =
            (((body['system'] as List).first as Map)['text'] ?? '') as String;
        if (system.contains('You are completing an already-executed')) {
          rewritePrompts.add(promptOf(body));
          if (rewriteReply == null) fail('This turn should not be rewritten.');
          return json(rewriteReply!);
        }
        if (system.contains('Correct only the user-facing response')) {
          repairPrompts.add(promptOf(body));
          if (repairReply == null) fail('This turn should not be repaired.');
          return json(repairReply!);
        }
        if (body['tools'] == null) {
          return json(text(jsonEncode({
            'domains': ['integrations'],
            'actions': [
              {'description': 'query_api', 'required': true},
            ],
            'response_outputs': ['summary'],
            'requires_confirmation': false,
            'requires_synthesis': true,
            'requires_verification': true,
          })));
        }
        // The tool loop, one step per result already returned.
        final step = (body['messages'] as List)
            .expand((m) =>
                (m as Map)['content'] is List ? m['content'] as List : [])
            .where((block) => (block as Map)['type'] == 'tool_result')
            .length;
        Map<String, Object?> use(String name, Map<String, Object?> input) => {
              'stop_reason': 'tool_use',
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'tu_$step',
                  'name': name,
                  'input': input,
                },
              ],
            };
        return json(switch (step) {
          // The mistake from the device: a tool's name as an operation.
          0 => use('query_api',
              {'connection': 'erp', 'operation': 'list_api_operations'}),
          1 => use('list_api_operations', {'connection': 'erp'}),
          2 => use('query_api', {
              'connection': 'erp',
              'operation': 'list_invoices',
              'params': {'status': 'unpaid'},
            }),
          _ => text(draft),
        });
      });

  late AppDatabase database;
  late AgentOrchestrator orchestrator;

  setUp(() async {
    rewritePrompts = [];
    repairPrompts = [];
    erpCalls = [];
    draft = goodDraft;
    rewriteReply = null;
    repairReply = null;

    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    addTearDown(database.close);

    final erp = MockClient((request) async {
      erpCalls.add('${request.method} ${request.url.path}');
      return json({
        'data': [
          {'invoice_number': 'INV-1', 'amount_due': 1000},
          {'invoice_number': 'INV-2', 'amount_due': 1000},
        ],
      });
    });
    final connections =
        ApiConnectionRepository(database, secrets: InMemoryApiSecretStore());
    final connection = await connections.createConnection(
      name: 'erp',
      title: 'Acme ERP',
      baseUrl: 'https://erp.example.com',
      trusted: true,
    );
    for (final (name, method, path) in [
      ('list_invoices', 'GET', '/invoices'),
      ('send_invoice', 'POST', '/invoices/{id}/send'),
    ]) {
      await connections.saveOperation(
        connectionId: connection.id,
        name: name,
        method: method,
        path: path,
        params: [
          if (path.contains('{id}'))
            const ApiParam(
                name: 'id', location: ApiParamLocation.path, required: true),
          if (method == 'GET')
            const ApiParam(name: 'status', location: ApiParamLocation.query),
        ],
      );
    }

    final notifications = NotificationService();
    final runner = JobRunner(database: database, notifications: notifications);
    final mailAccounts = MailAccountRepository(database);
    final emails = EmailRepository(database);
    final schedule = ScheduleRepository(database);
    final registry = ToolRegistry(
      tasks: TaskRepository(database),
      reminders: ReminderRepository(database),
      schedule: schedule,
      behaviors: BehaviorRepository(database),
      screens: DynamicScreenRepository(database),
      toolCalls: ToolCallRepository(database),
      notifications: notifications,
      database: database,
      jobs: JobRepository(database),
      jobRunner: runner,
      browserContext: BrowserContextRepository(database),
      emails: emails,
      browserBridge: BrowserBridge(),
      mailAccounts: mailAccounts,
      mail: MailService(accounts: mailAccounts, emails: emails),
      deviceCalendar: DeviceCalendarService(schedule: schedule),
      pendingCalendar: PendingCalendarRepository(database),
      idempotency: IdempotencyRepository(database),
      apiConnections: connections,
      apiConnector: ApiConnector(httpClient: erp),
    );
    orchestrator = AgentOrchestrator(
      client: ClaudeClient(httpClient: model()),
      registry: registry,
      chat: ChatRepository(database),
      behaviors: BehaviorRepository(database),
      settings: SettingsRepository(database),
      intelligence:
          AgentIntelligence.standard(database: database, registry: registry),
    );
  });

  Future<AgentTurnResult> ask() => orchestrator.run(
        "Using the erp system, what's the total on outstanding invoices?",
        onConfirm: (_, _) async => true,
      );

  test('the draft that had the invoices is what the user reads', () async {
    final result = await ask();

    expect(erpCalls, ['GET /invoices']);
    expect(result.assistantText, goodDraft);
    expect(result.diagnostics?.draftDelivered, isTrue,
        reason: result.diagnostics?.draftRewrittenBecause);
    expect(rewritePrompts, isEmpty);
    expect(repairPrompts, isEmpty);
  });

  test('an empty rewrite falls back to the draft, not to a repair', () async {
    // A draft that names a tool is always rewritten...
    draft = '$goodDraft (from query_api)';
    // ...and the rewrite comes back with nothing in it.
    rewriteReply = text('');

    final result = await ask();

    expect(rewritePrompts, hasLength(1));
    expect(repairPrompts, isEmpty);
    expect(result.assistantText, draft);
    final logged = await DiagnosticsRepository(database).recent(limit: 50);
    expect(logged.map((event) => event.code),
        contains('SYNTHESIS_EMPTY_USED_DRAFT'));
  });

  test('a repair is shown what the turn found, and the draft', () async {
    draft = '$goodDraft (from query_api)';
    // A rewrite that describes the process and leaves the answer out.
    rewriteReply = envelope('I looked up your invoices.', outputs: const []);
    repairReply = envelope(goodDraft);

    final result = await ask();

    expect(repairPrompts, hasLength(1));
    final prompt = repairPrompts.single;
    expect(prompt, contains('What the turn found'));
    expect(prompt, contains('INV-2'), reason: 'the invoices themselves');
    expect(prompt, contains('totalling 2,000'), reason: 'and the draft');
    expect(result.assistantText, goodDraft);
  });

  test('the operation catalogue is not evidence when invoices were read',
      () async {
    draft = '$goodDraft (from query_api)';
    rewriteReply = envelope(goodDraft);

    await ask();

    final prompt = rewritePrompts.single;
    expect(prompt, contains('INV-1'));
    expect(prompt, isNot(contains('/invoices/{id}/send')),
        reason: 'the send operation was only in the catalogue');
  });

  test('the rewrite asks a local reasoning model not to deliberate',
      () async {
    final bodies = <Map<String, Object?>>[];
    final client = LocalEndpointClient(
      baseUrl: 'http://localhost:1234',
      httpClient: MockClient((request) async {
        bodies.add((jsonDecode(request.body) as Map).cast());
        return json({
          'choices': [
            {
              'message': {'role': 'assistant', 'content': '{"message":"ok"}'},
              'finish_reason': 'stop',
            },
          ],
        });
      }),
    );
    await const ResponseSynthesizer().synthesize(
      client: client,
      model: 'local',
      contract: _contract(),
      report: const ExecutionReportBuilder()
          .build(originalRequest: 'totals', records: const []),
    );
    expect(bodies.single['chat_template_kwargs'], {'enable_thinking': false});
  });

  group('a draft that reports a change', () {
    ToolExecutionRecord made(String tool, Map<String, Object?> result,
            {Map<String, Object?> arguments = const {}}) =>
        ToolExecutionRecord(
          toolCallId: 'toolu_$tool',
          toolName: tool,
          domain: 'tasks',
          arguments: arguments,
          status: ToolExecutionStatus.success,
          startedAt: DateTime(2026, 12, 1, 9),
          completedAt: DateTime(2026, 12, 1, 9, 0, 1),
          rawResult: result,
        );

    String? reason(String text, List<ToolExecutionRecord> records) {
      final report = const ExecutionReportBuilder()
          .build(originalRequest: 'add it', records: records);
      return const DraftDelivery().reasonToRewrite(
        draft: text,
        request: 'add a task to chase the Southern Systems invoice',
        contract: _contract(done: true, tool: records.first.toolName),
        report: report,
        records: records,
        toolNames: [for (final r in records) r.toolName],
      );
    }

    final task = made('create_task', {'id': 't1', 'title': 'Chase invoice'});

    test('is delivered when it names what was made', () {
      expect(
          reason('Added a task to your list: Chase invoice. It has no due '
              'date yet.', [task]),
          isNull);
    });

    test('is rewritten when it does not', () {
      expect(reason('Done - I added that to your tasks for you, all set.',
          [task]), 'change_not_named');
    });

    test('is rewritten when it claims a send that never happened', () {
      expect(
          reason('Added the task Chase invoice and emailed the customer '
              'a reminder.', [task]),
          'claims_unmade_change');
    });

    test('an API send is held to its own record', () {
      final send = made('send_api_request', {
        'connection': 'erp',
        'operation': 'send_invoice',
        'status': 200,
      }, arguments: {
        'connection': 'erp',
        'operation': 'send_invoice',
        'params': {'invoice_number': 'INV-000474'},
      });
      expect(reason('Sent INV-000474 to Southern Systems again.', [send]),
          isNull);
      expect(reason('Sent the invoice to Southern Systems again.', [send]),
          'change_not_named');
    });

    test('a deletion is always rewritten', () {
      final gone =
          made('delete_task', {'id': 't1', 'title': 'Chase invoice'});
      expect(reason('Deleted the task Chase invoice from your list.', [gone]),
          'changed_something');
    });
  });
}

CompletionContract _contract({bool done = false, String tool = 'query_api'}) =>
    CompletionContract(
      id: 'c1',
      agentTurnId: 't1',
      originalRequest: 'totals',
      domains: const {'integrations'},
      actions: [
        ContractAction(
          id: 'a1',
          description: tool,
          expectedToolNames: [tool],
          status: done ? ContractItemStatus.completed : ContractItemStatus.pending,
        ),
      ],
      requiredOutputs: const {ResponseOutputType.summary},
      requiresConfirmation: false,
      requiresSynthesis: true,
      requiresVerification: true,
      createdAt: DateTime(2026, 12, 1),
    );

