import 'dart:convert';

import 'package:exa_mobile/agent/orchestrator/agent_intelligence.dart';
import 'package:exa_mobile/agent/orchestrator/agent_orchestrator.dart';
import 'package:exa_mobile/agent/security/capability_policy.dart';
import 'package:exa_mobile/agent/skills/workflow_grants.dart';
import 'package:exa_mobile/agent/tools/tool_registry.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/api_connection.dart';
import 'package:exa_mobile/data/models/autonomy_level.dart';
import 'package:exa_mobile/data/repositories/api_connection_repository.dart';
import 'package:exa_mobile/data/repositories/behavior_repository.dart';
import 'package:exa_mobile/data/repositories/browser_context_repository.dart';
import 'package:exa_mobile/data/repositories/chat_repository.dart';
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

/// A saved workflow put on a schedule: the job names the workflow, runs it
/// unattended, and may send exactly what its steps send.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  // The AI provider key the runner checks for before starting a turn.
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

  /// The model: a router that picks the integrations domain, and a
  /// finalization that writes a line. A deterministic workflow needs no
  /// tool-loop replies - which is the point; any loop call fails the test.
  MockClient model() => MockClient((request) async {
        final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
        final system =
            (((body['system'] as List).first as Map)['text'] ?? '') as String;
        if (system.contains('Do not call tools.')) {
          return json({
            'stop_reason': 'end_turn',
            'content': [
              {
                'type': 'text',
                'text': jsonEncode({
                  'message': 'Sent the overdue invoices.',
                  'included_outputs': ['rundown'],
                  'claims': <Object>[],
                  'includes_failure_report': true,
                }),
              },
            ],
          });
        }
        if (body['tools'] == null) {
          return json({
            'stop_reason': 'end_turn',
            'content': [
              {
                'type': 'text',
                'text': jsonEncode({
                  'domains': ['integrations'],
                  'actions': [
                    {'description': 'run_workflow', 'required': true},
                  ],
                  'response_outputs': ['rundown'],
                  'requires_confirmation': false,
                  'requires_synthesis': true,
                  'requires_verification': false,
                }),
              },
            ],
          });
        }
        fail('A deterministic workflow should not need the tool loop.');
      });

  late AppDatabase database;
  late ToolRegistry registry;
  late JobRunner runner;
  late ApiConnectionRepository connections;
  late List<String> erpCalls;

  setUp(() async {
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    addTearDown(database.close);
    // Guarded: the mode where grants, not standing approval, decide.
    await SettingsRepository(database)
        .setAutonomyLevel(AutonomyLevel.guarded);

    erpCalls = [];
    final erp = MockClient((request) async {
      erpCalls.add('${request.method} ${request.url.path}');
      if (request.method == 'GET') {
        return json({
          'data': [
            {'id': 'INV-1'},
            {'id': 'INV-2'},
          ],
        });
      }
      return json({'sent': true});
    });
    connections =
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
      ('delete_invoice', 'DELETE', '/invoices/{id}'),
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
    runner = JobRunner(database: database, notifications: notifications);
    final mailAccounts = MailAccountRepository(database);
    final emails = EmailRepository(database);
    final schedule = ScheduleRepository(database);
    registry = ToolRegistry(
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
    final orchestrator = AgentOrchestrator(
      client: ClaudeClient(httpClient: model()),
      registry: registry,
      chat: ChatRepository(database),
      behaviors: BehaviorRepository(database),
      settings: SettingsRepository(database),
      intelligence:
          AgentIntelligence.standard(database: database, registry: registry),
    );
    runner.orchestratorFactory = () => orchestrator;

    final saved = await registry.execute('create_workflow', {
      'name': 'chase_overdue_invoices',
      'description': 'Send every overdue invoice to its customer again.',
      'mode': 'deterministic',
      'steps': [
        {
          'id': 'find',
          'name': 'Find overdue invoices',
          'tool': 'query_api',
          'arguments': {
            'connection': 'erp',
            'operation': 'list_invoices',
            'params': {'status': 'overdue'},
          },
        },
        {
          'id': 'send',
          'name': 'Send each one',
          'tool': 'send_api_request',
          'depends_on': ['find'],
          'for_each': 'find.result.data',
          'arguments': {
            'connection': 'erp',
            'operation': 'send_invoice',
            'params': {'id': '{{item.id}}'},
          },
          'on_failure': 'continue',
        },
      ],
    });
    expect(saved.success, isTrue, reason: saved.error);
  });

  Map<String, Object?> jobInput({List<String>? grants}) => {
        'name': 'Chase invoices',
        'job_type': 'workflow',
        'workflow': 'chase overdue invoices',
        'frequency': 'weekly',
        'weekday': 1,
        'time': '09:00',
        'outbound_grants': ?grants,
      };

  test('scheduling asks for exactly the grants the workflow uses', () async {
    final refused = await registry.execute('create_scheduled_job', jobInput());
    expect(refused.success, isFalse);
    expect(refused.error, contains('send_api_request:erp.send_invoice'));

    final created = await registry.execute(
      'create_scheduled_job',
      // An extra grant the workflow never uses is not kept.
      jobInput(grants: ['send_api_request:erp.send_invoice', 'send_email']),
    );
    expect(created.success, isTrue, reason: created.error);
    expect((created.data as Map)['may_do_unattended'],
        ['send_api_request:erp.send_invoice']);

    final job = (await JobRepository(database).listAll()).single;
    expect(job.jobType, 'workflow');
    expect(job.workflowName, 'chase_overdue_invoices');
    expect(JobPermissions.decode(job.permissionsJson).outboundGrants,
        {'send_api_request:erp.send_invoice'});
  });

  test('an unknown workflow cannot be scheduled', () async {
    final result = await registry.execute(
        'create_scheduled_job', {...jobInput(), 'workflow': 'no_such_thing'});
    expect(result.error, contains('no enabled workflow'));
  });

  test('a scheduled run sends what it was granted, with nobody to ask',
      () async {
    await registry.execute('create_scheduled_job',
        jobInput(grants: ['send_api_request:erp.send_invoice']));
    final job = (await JobRepository(database).listAll()).single;

    final outcome = await runner.runJob(job);

    expect(outcome.success, isTrue, reason: outcome.summary);
    expect(erpCalls, [
      'GET /invoices',
      'POST /invoices/INV-1/send',
      'POST /invoices/INV-2/send',
    ]);
  });

  test('without the grant it reads, but sends nothing', () async {
    final job = await JobRepository(database).create(
      name: 'Chase invoices',
      jobType: 'workflow',
      description: 'chase_overdue_invoices',
      scheduleRule: const {'type': 'daily', 'time': '09:00'},
    );

    await runner.runJob(job);

    expect(erpCalls, ['GET /invoices']);
  });

  test('a removed workflow fails the run and says why', () async {
    await registry.execute('create_scheduled_job',
        jobInput(grants: ['send_api_request:erp.send_invoice']));
    final job = (await JobRepository(database).listAll()).single;
    await registry
        .execute('delete_workflow', {'name': 'chase_overdue_invoices'});

    final outcome = await runner.runJob(job);

    expect(outcome.success, isFalse);
    expect(outcome.summary, contains('no longer exists'));
    expect(erpCalls, isEmpty);
  });

  group('WorkflowGrantPlan', () {
    test('lists what cannot be granted, and an untrusted read', () async {
      final erp = (await connections.getConnectionByName('erp'))!;
      await connections.updateConnection(erp.copyWith(trusted: false));
      final saved = await registry.execute('create_workflow', {
        'name': 'void_and_resend',
        'description': 'Void a stale invoice, then send the new one.',
        'steps': [
          {
            'id': 'find',
            'name': 'Find stale invoices',
            'tool': 'query_api',
            'arguments': {'connection': 'erp', 'operation': 'list_invoices'},
          },
          {
            'id': 'void',
            'name': 'Void the stale invoice',
            'tool': 'delete_api_record',
            'arguments': {'connection': 'erp', 'operation': 'delete_invoice'},
          },
          {
            'id': 'send',
            'name': 'Send the new invoice',
            'tool': 'send_api_request',
            'arguments': {'connection': 'erp', 'operation': 'send_invoice'},
          },
        ],
      });
      expect(saved.success, isTrue, reason: saved.error);
      final workflow =
          (await registry.workflowSkills.getLatestByName('void_and_resend'))!;

      final plan =
          await WorkflowGrantPlan.of(workflow, connections: connections);

      expect(plan.grants, {'send_api_request:erp.send_invoice'});
      expect(plan.ungrantableSteps, ['Void the stale invoice']);
      expect(plan.untrustedReads, ['Acme ERP']);
      expect(plan.warnings, hasLength(2));
    });
  });

  test('a grant pre-approves only its own target in a plain unattended run',
      () {
    const permissions = JobPermissions(
        outboundGrants: {'send_api_request:erp.send_invoice'});
    const job = CapabilityContext(
        runMode: AgentRunMode.unattended, jobPermissions: permissions);
    const send = {'connection': 'erp', 'operation': 'send_invoice'};
    expect(job.preApprovedByGrant('send_api_request', send), isTrue);
    expect(
        job.preApprovedByGrant('send_api_request',
            {'connection': 'erp', 'operation': 'create_invoice'}),
        isFalse);
    // Not when a user is present to ask, and not on the lock screen.
    expect(
        const CapabilityContext(jobPermissions: permissions)
            .preApprovedByGrant('send_api_request', send),
        isFalse);
    expect(
        const CapabilityContext(
          runMode: AgentRunMode.unattended,
          jobPermissions: permissions,
          policy: CapabilityPolicy.lockScreen,
        ).preApprovedByGrant('send_api_request', send),
        isFalse);
  });
}
