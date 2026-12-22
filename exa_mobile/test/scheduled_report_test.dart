import 'dart:convert';

import 'package:exa_mobile/agent/orchestrator/agent_orchestrator.dart';
import 'package:exa_mobile/agent/brain/fast_decisions.dart';
import 'package:exa_mobile/agent/orchestrator/fast_router.dart';
import 'package:exa_mobile/agent/tools/tool_registry.dart';
import 'package:exa_mobile/data/repositories/system_one_decision_repository.dart';
import 'package:exa_mobile/services/ai_client/system_one_client.dart';
import 'package:exa_mobile/services/background_jobs/background_worker.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/inbound_message.dart';
import 'package:exa_mobile/data/models/scheduled_job.dart';
import 'package:exa_mobile/data/repositories/behavior_repository.dart';
import 'package:exa_mobile/data/repositories/browser_context_repository.dart';
import 'package:exa_mobile/data/repositories/chat_repository.dart';
import 'package:exa_mobile/data/repositories/dynamic_screen_repository.dart';
import 'package:exa_mobile/data/repositories/email_repository.dart';
import 'package:exa_mobile/data/repositories/inbound_message_repository.dart';
import 'package:exa_mobile/data/repositories/job_repository.dart';
import 'package:exa_mobile/data/repositories/mail_account_repository.dart';
import 'package:exa_mobile/data/repositories/pending_calendar_repository.dart';
import 'package:exa_mobile/data/repositories/reminder_repository.dart';
import 'package:exa_mobile/data/repositories/schedule_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/data/repositories/task_repository.dart';
import 'package:exa_mobile/data/repositories/tool_call_repository.dart';
import 'package:exa_mobile/services/ai_client/claude_client.dart';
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

/// When a scheduled run's result is told: every time for a task that reports,
/// only on a find for one that watches - and always when in doubt.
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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          null,
        );
    await database.close();
  });

  http.Response json(Map<String, Object?> body) => http.Response(
    jsonEncode(body),
    200,
    headers: {'content-type': 'application/json'},
  );

  http.Response endTurn(String text) => json({
    'stop_reason': 'end_turn',
    'content': [
      {'type': 'text', 'text': text},
    ],
  });

  http.Response toolUse(
    String name,
    Map<String, Object?> input, {
    String id = 'toolu_1',
  }) => json({
    'stop_reason': 'tool_use',
    'content': [
      {'type': 'tool_use', 'id': id, 'name': name, 'input': input},
    ],
  });

  /// Runs a real scheduled job over one new message: the message digest, or
  /// [task] when given. The main model calls [tool], and reports [report];
  /// the fast model gives [everyTime], [news] and [hit], or fails with
  /// [status].
  Future<
      ({
        List<String> cards,
        List<Map<String, dynamic>> asked,
        ScheduledJob job,
      })> run({
    required String report,
    String? task,
    String? mode,
    (String, Map<String, Object?>) tool = const (
      'read_message_context',
      {'undigested_only': true},
    ),
    double everyTime = 0,
    double news = 0,
    double hit = 0,
    double personal = 0,
    int status = 200,
  }) async {
    final messages = InboundMessageRepository(database);
    final at = DateTime.now().subtract(const Duration(minutes: 1));
    await messages.add(
      InboundMessage(
        id: '',
        channel: 'whatsapp',
        conversationId: 'nils',
        conversationTitle: 'Nils',
        sender: 'Nils',
        body: 'hello',
        source: 'notification',
        sentAt: at,
        createdAt: at,
        externalId: 'x-1',
        media: const [],
      ),
    );
    await BehaviorRepository(database).createActive(
      title: 'Digest',
      behaviorType: 'workflow_rule',
      ruleText: 'When messages arrive, digest them.',
      params: {
        'trigger': {
          'on': 'new_message',
          'action': 'digest',
          'min_interval_minutes': 0,
        },
      },
    );
    var loopCalls = 0;
    final model = MockClient((request) async {
      final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
      final system =
          (((body['system'] as List).first as Map)['text'] ?? '') as String;
      if (system.contains('Do not call tools.')) {
        return endTurn(
          jsonEncode({
            'message': report,
            'included_outputs': ['rundown'],
            'claims': <Object>[],
            'includes_failure_report': true,
          }),
        );
      }
      if (body['tools'] == null) {
        return endTurn(
          jsonEncode({
            'domains': ['messages', 'tasks'],
            'actions': [
              {'description': 'read new messages', 'required': true},
              {'description': 'create_task', 'required': true},
            ],
            'response_outputs': ['rundown'],
            'requires_confirmation': false,
            'requires_synthesis': true,
            'requires_verification': true,
          }),
        );
      }
      return ++loopCalls == 1
          ? toolUse(tool.$1, tool.$2)
          : endTurn(report);
    });
    final asked = <Map<String, dynamic>>[];
    final fast = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      asked.add(body);
      if (status != 200) return http.Response('no', status);
      return json({
        'model': 'd1',
        'answers': {
          for (final (key, value) in [
            ('q', everyTime),
            ('news', news),
            ('hit', hit),
            ('personal', personal),
          ])
            if ((body['questions'] as Map).containsKey(key))
              key: {'type': 'noul', 'noul': value},
        },
      });
    });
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
      chatMessages: messages,
    );
    final settings = SettingsRepository(database);
    final orchestrator = AgentOrchestrator(
      client: ClaudeClient(httpClient: model),
      registry: registry,
      chat: ChatRepository(database),
      behaviors: BehaviorRepository(database),
      settings: settings,
      fastRouter: FastRouter(
        settings: settings,
        database: database,
        client: SystemOneClient(baseUrl: 'http://pc:8010', httpClient: fast),
      ),
    );
    runner.orchestratorFactory = () => orchestrator;
    final jobs = JobRepository(database);
    final job = task == null
        ? await jobs.create(
            name: 'Message sync',
            jobType: 'message_sync',
            description: 'Drain captured messages',
            scheduleRule: {'type': 'interval', 'minutes': 2},
          )
        : await jobs.create(
            name: 'My task',
            jobType: 'agent_task',
            description: task,
            scheduleRule: {
              'type': 'interval',
              'minutes': 5,
              if (mode != null) ...ScheduledJob.reportRule(mode, byUser: true),
            },
          );
    final outcome = await runner.runJob(job);
    expect(outcome.success, isTrue, reason: outcome.summary);
    expect(loopCalls, greaterThan(1), reason: 'the digest must have run');
    return (
      cards: [
        for (final m in await ChatRepository(database).recent())
          if (m.role == 'assistant') m.content,
      ],
      asked: asked,
      job: (await jobs.getById(job.id))!,
    );
  }

  const watch = 'Check my chats and tell me if anyone needs something.';

  test('a digest with nothing in it stays out of chat', () async {
    final r = await run(
      report: 'One greeting from Nils. Nothing needed doing.',
      news: 0.03,
      hit: 0.36,
    );
    expect(r.asked, hasLength(2));
    expect(r.cards, isEmpty);
    final rows = await SystemOneDecisionRepository(
      database,
    ).list(purpose: FastDecisions.purposeTaskResult);
    expect(rows.single.applied, isTrue);
  });

  test('news is told, without asking further', () async {
    final r = await run(
      report: 'Nils says the Friday meeting is cancelled. Nothing was added.',
      news: 0.98,
    );
    expect(r.asked, hasLength(1));
    expect(r.cards.single, contains('cancelled'));
  });

  test('family news is told, without asking further', () async {
    final r = await run(
      report: 'Your mother had a fall but is fine. No tasks.',
      news: 0.17,
      personal: 0.98,
    );
    expect(r.asked, hasLength(1));
    expect(r.cards, hasLength(1));
  });

  test('what the task watches for is told though it is no other news',
      () async {
    final r = await run(report: 'The price is 278.', news: 0.1, hit: 0.9);
    expect(r.cards, hasLength(1));
  });

  test('an unreachable model posts the card', () async {
    final r = await run(report: 'One greeting from Nils.', status: 500);
    expect(r.cards, hasLength(1));
  });

  test('a watching task is sorted once, saved, and quiet on nothing',
      () async {
    final r = await run(
      task: watch,
      report: 'One greeting from Nils. Nobody needs anything.',
      everyTime: 0.1,
      news: 0.05,
      hit: 0.1,
    );
    expect(r.cards, isEmpty);
    expect(r.job.reportMode, ScheduledJob.reportWhenFound);
    expect(r.job.reportChosenByUser, isFalse);
    expect(r.asked.map((a) => (a['questions'] as Map).keys.first),
        ['q', 'news', 'hit']);
    expect(r.asked.last['state'], contains(watch));
  });

  test('a reporting task is told however dull, and never judged', () async {
    final r = await run(
      task: 'Every evening, sum up my chats.',
      report: 'One greeting from Nils. A quiet day.',
      everyTime: 0.95,
    );
    expect(r.cards, hasLength(1));
    expect(r.job.reportMode, ScheduledJob.reportAlways);
    expect(r.asked, hasLength(1));
  });

  test("the user's choice stands and the model is not asked for it", () async {
    final r = await run(
      task: watch,
      mode: ScheduledJob.reportAlways,
      report: 'One greeting from Nils.',
    );
    expect(r.asked, isEmpty);
    expect(r.cards, hasLength(1));
    expect(r.job.reportChosenByUser, isTrue);
  });

  test('a run that added something is told without asking', () async {
    final r = await run(
      task: watch,
      mode: ScheduledJob.reportWhenFound,
      tool: ('create_task', {'title': 'Call Nils'}),
      report: 'Added a task to call Nils.',
    );
    expect(r.asked, isEmpty);
    expect(r.cards, hasLength(1));
  });

  test('with no model, the task stays undecided and the result is told',
      () async {
    final r = await run(
        task: watch, report: 'One greeting from Nils.', status: 500);
    expect(r.job.reportMode, isNull);
    expect(r.cards, hasLength(1));
  });

  test('no model set up, or a result too long to judge, is told', () async {
    final router = FastRouter(
      settings: SettingsRepository(database),
      database: database,
    );
    expect(await router.taskReportsEveryTime(watch, 'every day'), isNull);
    for (final text in ['Nothing.', 'x' * (FastRouter.maxResultChars + 1)]) {
      expect(
        await router.taskWorthTelling(task: watch, result: text),
        isTrue,
      );
    }
  });

  test('settling keeps the next run and never replaces a choice', () async {
    final jobs = JobRepository(database);
    final job = await jobs.create(
      name: 'T',
      jobType: 'agent_task',
      description: watch,
      scheduleRule: {'type': 'interval', 'minutes': 5, 'only_if': 'new_email'},
    );
    await jobs.settleReportMode(job.id, ScheduledJob.reportWhenFound);
    await jobs.settleReportMode(job.id, ScheduledJob.reportAlways);
    final after = (await jobs.getById(job.id))!;
    expect(after.reportMode, ScheduledJob.reportWhenFound);
    expect(after.onlyIf, 'new_email');
    expect(after.nextRunAt, job.nextRunAt);
  });

  test('background runs have the fast model too', () {
    final notifications = NotificationService();
    final orchestrator = buildJobOrchestrator(
      database: database,
      notifications: notifications,
      runner: JobRunner(database: database, notifications: notifications),
    );
    expect(orchestrator.fastRouter, isNotNull);
  });
}
