import 'dart:convert';

import 'package:exa_mobile/agent/orchestrator/agent_intelligence.dart';
import 'package:exa_mobile/agent/orchestrator/agent_orchestrator.dart';
import 'package:exa_mobile/agent/tools/tool_registry.dart';
import 'package:exa_mobile/data/database/app_database.dart';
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
import 'package:exa_mobile/device/device_control.dart';
import 'package:exa_mobile/device/fake_device_backend.dart';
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

/// A scheduled run that works on the phone screen: it scrolls a feed for as
/// long as the feed needs, wakes the phone first, and lets it sleep after.
///
/// It used to stop after three identical "swipe up" calls and twelve model
/// steps, and failed outright with the screen off.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  const secureStorage =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage,
            (call) async => call.method == 'read' ? 'sk-test-key' : null);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, null);
  });

  http.Response json(Map<String, Object?> body) => http.Response(
      jsonEncode(body), 200,
      headers: {'content-type': 'application/json'});

  http.Response endTurn(String text) => json({
        'stop_reason': 'end_turn',
        'content': [
          {'type': 'text', 'text': text},
        ],
      });

  http.Response toolUse(String name, Map<String, Object?> input, int n) =>
      json({
        'stop_reason': 'tool_use',
        'content': [
          {'type': 'tool_use', 'id': 'toolu_$n', 'name': name, 'input': input},
        ],
      });

  /// The model: alternates "swipe up" and "read the screen" [screens] times,
  /// then finishes. Every swipe and every read has the same arguments.
  MockClient scrolling(int screens,
      {List<String>? requests, Duration delay = Duration.zero}) {
    var loopCalls = 0;
    return MockClient((request) async {
      requests?.add(request.body);
      await Future<void>.delayed(delay);
      final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
      final systemText =
          (((body['system'] as List).first as Map)['text'] ?? '') as String;
      if (systemText.contains('Do not call tools.')) {
        return endTurn(jsonEncode({
          'message': 'Read the whole feed.',
          'included_outputs': ['summary'],
          'claims': <Object>[],
          'includes_failure_report': true,
        }));
      }
      if (body['tools'] == null) {
        return endTurn(jsonEncode({
          'domains': ['screen'],
          'actions': [
            {'description': 'read the feed', 'required': true},
          ],
          'response_outputs': ['summary'],
          'requires_confirmation': false,
          'requires_synthesis': true,
          'requires_verification': true,
        }));
      }
      final call = ++loopCalls;
      if (call > screens * 2) return endTurn('Read the whole feed.');
      return call.isOdd
          ? toolUse('swipe_screen', {'direction': 'up'}, call)
          : toolUse('read_screen', const {}, call);
    });
  }

  Future<
      ({
        AgentOrchestrator orchestrator,
        FakeDeviceBackend device,
        ToolRegistry registry,
        AppDatabase database,
      })> openStack(MockClient http) async {
    final database = AppDatabase();
    final notifications = NotificationService();
    final runner = JobRunner(database: database, notifications: notifications);
    final mailAccounts = MailAccountRepository(database);
    final emails = EmailRepository(database);
    final schedule = ScheduleRepository(database);
    final device = FakeDeviceBackend(
      status: DeviceAdminStatus(
        backend: DeviceBackendKind.deviceOwner,
        deviceOwner: true,
        adminActive: true,
        sdk: 36,
        grants: {
          DeviceGrants.deviceOwner: true,
          DeviceGrants.accessibility: true,
        },
      ),
    );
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
      deviceControl: device,
    );
    final orchestrator = AgentOrchestrator(
      client: ClaudeClient(httpClient: http),
      registry: registry,
      chat: ChatRepository(database),
      behaviors: BehaviorRepository(database),
      settings: SettingsRepository(database),
      intelligence:
          AgentIntelligence.standard(database: database, registry: registry),
    );
    runner.orchestratorFactory = () => orchestrator;
    await database.open(overridePath: inMemoryDatabasePath);
    addTearDown(database.close);
    return (
      orchestrator: orchestrator,
      device: device,
      registry: registry,
      database: database,
    );
  }

  const request = 'Open the feed and scroll through all of it.';

  test('a scheduled run scrolls as far as it needs, past any step cap',
      () async {
    final stack = await openStack(scrolling(30));

    await stack.orchestrator.run(request, unattended: true);

    final screen = stack.device.screenControl;
    expect(screen.swipes, hasLength(30),
        reason: 'identical swipes are each a new page, never refused');
    expect(screen.wakes, 60, reason: 'every screen step keeps it awake');
    expect(screen.releases, 1, reason: 'and the end of the run lets go');
  });

  test('a conversation keeps its step limit and never wakes the phone',
      () async {
    final stack = await openStack(scrolling(30));

    await stack.orchestrator.run(request, unattended: false);

    final screen = stack.device.screenControl;
    expect(screen.swipes.length, lessThan(30));
    expect(screen.wakes, 0);
    expect(screen.releases, 0);
  });

  test('a phone locked with a PIN is reported, not read', () async {
    final requests = <String>[];
    final stack = await openStack(scrolling(1, requests: requests));
    stack.device.screenControl.wakeError =
        'The phone is locked with a PIN, pattern or fingerprint.';

    await stack.orchestrator.run(request, unattended: true);

    final screen = stack.device.screenControl;
    expect(screen.swipes, isEmpty);
    expect(screen.releases, 1);
    expect(requests.any((b) => b.contains('locked with a PIN')), isTrue);
  });

  test('a long job started from chat keeps running and is not started twice',
      () async {
    final stack = await openStack(
        scrolling(3, delay: const Duration(milliseconds: 150)));
    final saved = ToolRegistry.runNowWait;
    ToolRegistry.runNowWait = const Duration(milliseconds: 200);
    addTearDown(() => ToolRegistry.runNowWait = saved);
    final job = await JobRepository(stack.database).create(
      name: 'Facebook lead scan',
      jobType: 'agent_task',
      description: request,
      scheduleRule: {'frequency': 'daily', 'time': '19:00'},
    );

    final first =
        await stack.registry.execute('run_scheduled_job_now', {'id': job.id});
    expect(first.success, isTrue);
    expect((first.data as Map)['still_running'], isTrue);

    final again =
        await stack.registry.execute('run_scheduled_job_now', {'id': job.id});
    expect((again.data as Map)['already_running'], isTrue);

    // The first run carries on to the end on its own.
    final jobs = JobRepository(stack.database);
    for (var i = 0; i < 100; i++) {
      final runs = await jobs.listRuns(job.id);
      if (runs.isNotEmpty && runs.every((r) => r.status != 'Running')) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final runs = await jobs.listRuns(job.id);
    expect(runs, hasLength(1), reason: 'asking twice did not start it twice');
    expect(runs.single.status, 'Success');
    expect(stack.device.screenControl.swipes, hasLength(3));
  });

  test('a job already running elsewhere is not started again', () async {
    final stack = await openStack(scrolling(1));
    final jobs = JobRepository(stack.database);
    final job = await jobs.create(
      name: 'Facebook lead scan',
      jobType: 'agent_task',
      description: request,
      scheduleRule: {'frequency': 'daily', 'time': '19:00'},
    );
    // Another isolate (the job service) holds a live run of it.
    await jobs.claimRun(job, triggerSource: 'alarm');

    final asked =
        await stack.registry.execute('run_scheduled_job_now', {'id': job.id});
    expect((asked.data as Map)['already_running'], isTrue);
    expect(stack.device.screenControl.wakes, 0);
    expect(await jobs.listRuns(job.id), hasLength(1));
  });
}
