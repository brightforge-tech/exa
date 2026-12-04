import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:exa_mobile/agent/brain/approval_executor.dart';
import 'package:exa_mobile/agent/brain/brain_judgement.dart';
import 'package:exa_mobile/agent/brain/brain_pass.dart';
import 'package:exa_mobile/agent/brain/brain_settings.dart';
import 'package:exa_mobile/agent/brain/day_planner.dart';
import 'package:exa_mobile/agent/brain/idle_check.dart';
import 'package:exa_mobile/agent/brain/task_signals.dart';
import 'package:exa_mobile/agent/behaviors/notification_policy.dart';
import 'package:exa_mobile/agent/orchestrator/agent_intelligence.dart';
import 'package:exa_mobile/agent/orchestrator/agent_orchestrator.dart';
import 'package:exa_mobile/agent/tools/tool_registry.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/api_connection.dart';
import 'package:exa_mobile/data/models/approval.dart';
import 'package:exa_mobile/data/models/brain_signal.dart';
import 'package:exa_mobile/data/models/insight.dart';
import 'package:exa_mobile/data/models/task_item.dart';
import 'package:exa_mobile/data/repositories/agent_activity_repository.dart';
import 'package:exa_mobile/data/repositories/approval_repository.dart';
import 'package:exa_mobile/data/repositories/behavior_repository.dart';
import 'package:exa_mobile/data/repositories/brain_signal_repository.dart';
import 'package:exa_mobile/data/repositories/browser_context_repository.dart';
import 'package:exa_mobile/data/repositories/chat_repository.dart';
import 'package:exa_mobile/data/repositories/day_plan_repository.dart';
import 'package:exa_mobile/data/repositories/diagnostics_repository.dart';
import 'package:exa_mobile/data/repositories/dynamic_screen_repository.dart';
import 'package:exa_mobile/data/repositories/email_repository.dart';
import 'package:exa_mobile/data/repositories/idempotency_repository.dart';
import 'package:exa_mobile/data/repositories/insight_repository.dart';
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

/// Exa's proactive layer: knowing when it may think, noticing in code,
/// planning in code, judging with (or without) a model, and only ever
/// proposing - the user's yes is what runs anything.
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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      null,
    );
  });

  void mockApiKey(String? key) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => call.method == 'read' ? key : null,
    );
  }

  ToolRegistry buildRegistry({NotificationService? notifications}) {
    notifications ??= NotificationService();
    final mailAccounts = MailAccountRepository(database);
    final emails = EmailRepository(database);
    final schedule = ScheduleRepository(database);
    return ToolRegistry(
      tasks: TaskRepository(database),
      reminders: ReminderRepository(database),
      schedule: schedule,
      behaviors: BehaviorRepository(database),
      screens: DynamicScreenRepository(database),
      toolCalls: ToolCallRepository(database),
      notifications: notifications,
      database: database,
      jobs: JobRepository(database),
      jobRunner: JobRunner(database: database, notifications: notifications),
      browserContext: BrowserContextRepository(database),
      emails: emails,
      browserBridge: BrowserBridge(),
      mailAccounts: mailAccounts,
      mail: MailService(accounts: mailAccounts, emails: emails),
      deviceCalendar: DeviceCalendarService(schedule: schedule),
      pendingCalendar: PendingCalendarRepository(database),
      idempotency: IdempotencyRepository(database),
    );
  }

  AgentOrchestrator buildOrchestrator(
      ToolRegistry registry, MockClient mockHttp) {
    return AgentOrchestrator(
      client: ClaudeClient(httpClient: mockHttp),
      registry: registry,
      chat: ChatRepository(database),
      behaviors: BehaviorRepository(database),
      settings: SettingsRepository(database),
      intelligence:
          AgentIntelligence.standard(database: database, registry: registry),
    );
  }

  ApprovalExecutor buildExecutor(ToolRegistry registry) => ApprovalExecutor(
        registry: registry,
        approvals: ApprovalRepository(database),
        signals: BrainSignalRepository(database),
        insights: InsightRepository(database),
        settings: SettingsRepository(database),
      );

  BrainSignal signal(String key,
          {String kind = TaskSignals.kindOverdue,
          String source = TaskSignals.sourceTasks,
          bool persistent = true,
          bool external = false}) =>
      BrainSignal(
        key: key,
        source: source,
        kind: kind,
        title: 'Signal $key',
        persistent: persistent,
        externalContent: external,
      );

  Approval approval(String id,
          {String? dedupeKey,
          String? signalKind,
          List<String> signalKeys = const [],
          List<ProposedAction>? actions,
          DateTime? expiresAt}) =>
      Approval(
        id: id,
        title: 'Approval $id',
        source: Approval.sourceBrain,
        signalKind: signalKind,
        signalKeys: signalKeys,
        actions: actions ??
            const [
              ProposedAction(tool: 'create_task', input: {'title': 'From approval'}),
            ],
        dedupeKey: dedupeKey ?? 'key:$id',
        createdAt: clock.now(),
        expiresAt: expiresAt,
      );

  // ------------------------------------------------------------ idle --

  group('the idle check', () {
    test('a fresh database is idle', () async {
      expect(await BrainIdleCheck(database).busyReason(), isNull);
    });

    test('a live turn claim makes Exa busy until it ends', () async {
      final activity = AgentActivityRepository(database);
      final handle = await activity.begin(ActivitySurface.interactive);
      final check = BrainIdleCheck(database, activity: activity);
      expect((await check.busyReason())?.code, 'turn_in_progress');
      // "Think now" is the user asking: their own turn does not block it.
      expect(await check.busyReason(ignoreChat: true), isNull);
      await handle.end();
      expect(await check.busyReason(), isNull);
    });

    test('a scheduled turn blocks even "Think now"', () async {
      final activity = AgentActivityRepository(database);
      final handle = await activity.begin(ActivitySurface.scheduled);
      final check = BrainIdleCheck(database, activity: activity);
      expect((await check.busyReason(ignoreChat: true))?.code,
          'scheduled_run');
      await handle.end();
    });

    test('a lapsed claim, left by a killed turn, stops counting', () async {
      final activity = AgentActivityRepository(database);
      final handle = await activity.begin(ActivitySurface.interactive);
      final later = DateTime.now()
          .add(AgentActivityRepository.lease + const Duration(minutes: 1));
      expect(await activity.liveClaims(now: later), isEmpty);
      // ...and was swept, so it is gone for good.
      expect(await database.db.query('agent_activity'), isEmpty);
      await handle.end();
    });

    test('a job with a live run lease or a due job keeps Exa busy', () async {
      final jobs = JobRepository(database);
      final job = await jobs.create(
        name: 'Morning review',
        jobType: 'daily_review',
        scheduleRule: {'frequency': 'daily', 'hour': 7, 'minute': 0},
      );
      final check = BrainIdleCheck(database);
      expect(await check.busyReason(), isNull);

      await database.db.update('scheduled_jobs',
          {'next_run_at': DateTime.now().subtract(const Duration(minutes: 1)).toIso8601String()},
          where: 'id = ?', whereArgs: [job.id]);
      expect((await check.busyReason())?.code, 'job_due');

      final run = await jobs.claimRun(job);
      expect(run, isNotNull);
      expect((await check.busyReason())?.code, 'scheduled_run');
    });

    test('a recent message from the user is a conversation in progress',
        () async {
      await ChatRepository(database).append('user', 'hi');
      final check = BrainIdleCheck(database);
      expect((await check.busyReason(idleMinutes: 5))?.code, 'recent_chat');
      expect(await check.busyReason(ignoreChat: true), isNull);
      // Assistant messages do not count: Exa talking is not the user.
      await database.db.delete('chat_messages');
      await ChatRepository(database).append('assistant', 'hello');
      expect(await check.busyReason(), isNull);
    });

    test('the brain lock is held by one pass at a time', () async {
      final a = AgentActivityRepository(database);
      final b = AgentActivityRepository(database);
      expect(await a.tryLockBrain(), isTrue);
      expect(await b.tryLockBrain(), isFalse);
      // The lock is not "busy": the pass would otherwise block itself.
      expect(await a.liveClaims(), isEmpty);
      await a.unlockBrain();
      expect(await b.tryLockBrain(), isTrue);
      await b.unlockBrain();
    });

    test('an expired brain lock can be taken over', () async {
      final a = AgentActivityRepository(database);
      expect(await a.tryLockBrain(holdFor: const Duration(seconds: -1)),
          isTrue);
      expect(await AgentActivityRepository(database).tryLockBrain(), isTrue);
    });
  });

  // --------------------------------------------------------- signals --

  group('signals', () {
    test('observe returns what is new, and resolves what disappeared',
        () async {
      final repo = BrainSignalRepository(database);
      expect(await repo.observe('tasks', [signal('a'), signal('b')]),
          ['a', 'b']);
      // Seen again: nothing new.
      expect(await repo.observe('tasks', [signal('a'), signal('b')]), isEmpty);
      // 'b' stopped being true.
      expect(await repo.observe('tasks', [signal('a')]), isEmpty);
      expect(await repo.resolvedPersistentKeys(['a', 'b']), {'b'});
      // 'b' came back: news again.
      expect(await repo.observe('tasks', [signal('a'), signal('b')]), ['b']);
      expect(await repo.resolvedPersistentKeys(['b']), isEmpty);
    });

    test('a source only resolves its own signals', () async {
      final repo = BrainSignalRepository(database);
      await repo.observe('tasks', [signal('a')]);
      await repo.observe('calendar', const []);
      expect(await repo.openKeys(['a']), {'a'});
    });

    test('consuming an event closes it; consuming a fact does not', () async {
      final repo = BrainSignalRepository(database);
      await repo.observe('tasks', [signal('fact')]);
      expect(await repo.record(signal('event', source: 'watch:1',
          kind: 'watch_change', persistent: false)), isTrue);
      expect(await repo.record(signal('event', source: 'watch:1',
          kind: 'watch_change', persistent: false)), isFalse,
          reason: 'the same event is recorded once');
      expect((await repo.unconsumed()).map((s) => s.key),
          containsAll(['fact', 'event']));
      await repo.markConsumed(['fact', 'event']);
      expect(await repo.unconsumed(), isEmpty);
      expect(await repo.openKeys(['fact', 'event']), {'fact'});
    });
  });

  // ---------------------------------------------------- task signals --

  group('task signals', () {
    test('overdue, due soon, stale, and a clash are each noticed', () async {
      final tasks = TaskRepository(database);
      final schedule = ScheduleRepository(database);
      final now = DateTime.now();
      final overdue = await tasks.create(
          title: 'File VAT', dueAt: now.subtract(const Duration(days: 2)));
      final soon = await tasks.create(
          title: 'Send quote', dueAt: now.add(const Duration(hours: 20)));
      final later = await tasks.create(
          title: 'Plan offsite', dueAt: now.add(const Duration(days: 10)));
      final stale = await tasks.create(title: 'Tidy garage');
      await database.db.update('tasks',
          {'updated_at': now.subtract(const Duration(days: 20)).toIso8601String()},
          where: 'id = ?', whereArgs: [stale.id]);
      final start = DateTime(now.year, now.month, now.day, 23, 0);
      await schedule.create(title: 'Call A', startAt: start,
          endAt: start.add(const Duration(minutes: 45)));
      await schedule.create(title: 'Call B',
          startAt: start.add(const Duration(minutes: 15)),
          endAt: start.add(const Duration(minutes: 50)));

      final collected = await TaskSignals(
        tasks: tasks,
        schedule: schedule,
        dayPlan: DayPlanRepository(database),
      ).collect(const BrainSettings());
      final keys = [
        for (final list in collected.values) ...list.map((s) => s.key),
      ];
      expect(keys, contains('task_overdue:${overdue.id}'));
      expect(keys, contains('task_due_soon:${soon.id}'));
      expect(keys, contains('task_stale:${stale.id}'));
      expect(keys.where((k) => k.contains(later.id)), isEmpty);
      expect(keys.where((k) => k.startsWith('event_conflict:')), hasLength(1));
    });

    test('a task due soon that is already on the plan is not raised',
        () async {
      final tasks = TaskRepository(database);
      final dayPlan = DayPlanRepository(database);
      final now = DateTime.now();
      final soon = await tasks.create(
          title: 'Send quote', dueAt: now.add(const Duration(hours: 20)));
      await dayPlan.plan(
        day: now,
        title: soon.title,
        startMinute: 9 * 60,
        sourceType: 'task',
        sourceId: soon.id,
      );
      final collected = await TaskSignals(
        tasks: tasks,
        schedule: ScheduleRepository(database),
        dayPlan: dayPlan,
      ).collect(const BrainSettings());
      expect(collected[TaskSignals.sourceTasks], isEmpty);
    });
  });

  // --------------------------------------------------------- planner --

  group('the day planner', () {
    TaskItem task(String id,
        {DateTime? due, String priority = 'Normal', int? estimate}) {
      final created = DateTime(2027, 1, 1);
      return TaskItem(
        id: id,
        title: 'Task $id',
        priority: priority,
        status: 'Open',
        dueAt: due,
        estimateMinutes: estimate,
        createdBy: 'user',
        createdAt: created,
        updatedAt: created,
      );
    }

    final wednesday = DateTime(2027, 1, 13);

    test('overdue first, then by due day and priority', () {
      final ranked = DayPlanner.rank([
        task('later', due: DateTime(2027, 1, 15)),
        task('urgent-today', due: DateTime(2027, 1, 13, 17), priority: 'Urgent'),
        task('overdue', due: DateTime(2027, 1, 11)),
        task('normal-today', due: DateTime(2027, 1, 13, 12)),
        task('no-date-low', priority: 'Low'),
        task('far', due: DateTime(2027, 3, 1)),
      ], wednesday);
      expect(ranked.map((t) => t.id),
          ['overdue', 'urgent-today', 'normal-today', 'later']);
    });

    test('fits blocks into the gaps and drops what does not fit', () {
      final blocks = DayPlanner.plan(
        day: wednesday,
        tasks: [
          task('a', due: DateTime(2027, 1, 12), estimate: 60),
          task('b', due: DateTime(2027, 1, 13), estimate: 30),
          task('c', due: DateTime(2027, 1, 14), estimate: 120),
        ],
        busy: const [(9 * 60, 10 * 60 + 15)],
        workStartMinute: 9 * 60,
        workEndMinute: 12 * 60,
      );
      // 'a' (overdue) first at 10:30 (the event ends 10:15, rounded up to
      // the grid), 'b' after it; 'c' needs two hours and only 1 is left.
      expect([for (final b in blocks) (b.task.id, b.startMinute)],
          [('a', 10 * 60 + 30), ('b', 11 * 60 + 30)]);
      expect(blocks.first.toToolInput(), {
        'task_id': 'a',
        'date': '2027-01-13',
        'start_time': '10:30',
        'duration_minutes': 60,
      });
      expect(blocks.first.why, startsWith('overdue since'));
    });

    test('a task without an estimate gets the default and says so', () {
      final blocks = DayPlanner.plan(
        day: wednesday,
        tasks: [task('a', due: DateTime(2027, 1, 13))],
        busy: const [],
        workStartMinute: 9 * 60,
        workEndMinute: 17 * 60,
        notBefore: 13 * 60 + 5,
      );
      expect(blocks.single.startMinute, 13 * 60 + 30);
      expect(blocks.single.durationMinutes, TaskItem.defaultEstimateMinutes);
      expect(blocks.single.estimated, isTrue);
    });

    test('a long-overdue task names its date, not a weekday', () {
      final blocks = DayPlanner.plan(
        day: wednesday,
        tasks: [
          task('old', due: DateTime(2026, 7, 31)),
          task('recent', due: DateTime(2027, 1, 11)),
          task('next', due: DateTime(2027, 1, 25), priority: 'Urgent'),
        ],
        busy: const [],
        workStartMinute: 9 * 60,
        workEndMinute: 17 * 60,
      );
      final why = {for (final b in blocks) b.task.id: b.why};
      expect(why['old'], 'overdue since 31 Jul');
      expect(why['recent'], 'overdue since Monday');
      expect(why['next'], 'due 25 Jan');
    });

    test('excluded tasks are left alone', () {
      final blocks = DayPlanner.plan(
        day: wednesday,
        tasks: [task('a', due: DateTime(2027, 1, 13))],
        busy: const [],
        workStartMinute: 9 * 60,
        workEndMinute: 17 * 60,
        exclude: {'a'},
      );
      expect(blocks, isEmpty);
    });
  });

  // ------------------------------------------------------- approvals --

  group('the approval queue', () {
    test('the same proposal is queued once, even after a dismissal', () async {
      final repo = ApprovalRepository(database);
      expect(await repo.propose(approval('1', dedupeKey: 'same')), isTrue);
      expect(await repo.propose(approval('2', dedupeKey: 'same')), isFalse);
      expect(await repo.dismiss('1'), isTrue);
      expect(await repo.propose(approval('3', dedupeKey: 'same')), isFalse);
      expect(await repo.waitingCount(), 0);
    });

    test('only one claim can take an approval for running', () async {
      final repo = ApprovalRepository(database);
      await repo.propose(approval('1'));
      expect(await repo.claimForRun('1'), isTrue);
      expect(await repo.claimForRun('1'), isFalse);
      expect(await repo.dismiss('1'), isFalse);
    });

    test('an approval past its time expires', () async {
      final repo = ApprovalRepository(database);
      await repo.propose(approval('1',
          expiresAt: DateTime.now().subtract(const Duration(minutes: 1))));
      await repo.propose(approval('2'));
      expect(await repo.expireDue(), 1);
      expect((await repo.listWaiting()).map((a) => a.id), ['2']);
    });

    test('approving runs the calls through the registry', () async {
      final registry = buildRegistry();
      final executor = buildExecutor(registry);
      await executor.approvals.propose(approval('1'));
      final outcome = await executor.approve('1');
      expect(outcome.ran, isTrue);
      expect(outcome.allSucceeded, isTrue, reason: outcome.message);
      final tasks = await TaskRepository(database).list();
      expect(tasks.map((t) => t.title), contains('From approval'));
      final done = await executor.approvals.getById('1');
      expect(done!.status, Approval.statusDone);
      // A second tap does nothing.
      expect((await executor.approve('1')).ran, isFalse);
      expect((await TaskRepository(database).list())
          .where((t) => t.title == 'From approval'), hasLength(1));
    });

    test('a failing call is recorded, not hidden', () async {
      final executor = buildExecutor(buildRegistry());
      await executor.approvals.propose(approval('1', actions: const [
        ProposedAction(tool: 'complete_task', input: {'id': 'no-such-task'}),
      ]));
      final outcome = await executor.approve('1');
      expect(outcome.ran, isTrue);
      expect(outcome.failed, 1);
      final failed = await executor.approvals.getById('1');
      expect(failed!.status, Approval.statusFailed);
      expect(failed.errorMessage, contains('1 of 1 step failed'));
    });

    test('three dismissals of one kind, none kept, mute that kind',
        () async {
      final executor = buildExecutor(buildRegistry());
      for (var i = 0; i < 3; i++) {
        await executor.approvals.propose(
            approval('$i', signalKind: TaskSignals.kindStale));
      }
      await executor.dismiss('0');
      await executor.dismiss('1');
      expect(await BrainSettings.mutedKinds(executor.settings), isEmpty);
      await executor.dismiss('2', reason: 'not useful');
      final muted = await BrainSettings.mutedKinds(executor.settings);
      expect(muted.keys, [TaskSignals.kindStale]);
      expect((await executor.approvals.getById('2'))!.dismissReason,
          'not useful');
    });

    test('an approved one of the same kind means it is not muted', () async {
      final executor = buildExecutor(buildRegistry());
      for (var i = 0; i < 4; i++) {
        await executor.approvals.propose(
            approval('$i', signalKind: TaskSignals.kindStale));
      }
      await executor.approve('0');
      for (var i = 1; i < 4; i++) {
        await executor.dismiss('$i');
      }
      expect(await BrainSettings.mutedKinds(executor.settings), isEmpty);
    });

    test('a proposal whose facts stopped being true does not hold', () async {
      final executor = buildExecutor(buildRegistry());
      await executor.signals.observe('tasks', [signal('task_overdue:x')]);
      final a = approval('1', signalKeys: ['task_overdue:x']);
      expect(await executor.stillHolds(a), isTrue);
      await executor.signals.observe('tasks', const []);
      expect(await executor.stillHolds(a), isFalse);
    });
  });

  // ------------------------------------------------------- judgement --

  group('judgement', () {
    BrainContext context(List<BrainSignal> signals, {int questionsLeft = 3}) =>
        BrainContext(
          now: DateTime.now(),
          settings: const BrainSettings(),
          newSignals: signals,
          questionsLeftToday: questionsLeft,
        );

    test('keeps valid proposals and drops unsafe or unknown ones', () async {
      final registry = buildRegistry();
      final task = await TaskRepository(database).create(title: 'Pay rent');
      final judgement =
          BrainJudgement(registry: registry, tasks: TaskRepository(database));
      final ctx = context([signal('task_overdue:${task.id}')]);
      final result = await judgement.parse('''
Here is what I think:
```json
{
  "insights": [
    {"kind": "observation", "title": "Rent is overdue", "signal_keys": ["task_overdue:${task.id}", "made-up"]},
    {"kind": "nonsense", "title": "x"}
  ],
  "actions": [
    {"title": "Make rent urgent", "signal_keys": ["task_overdue:${task.id}"],
     "calls": [{"tool": "update_task", "input": {"id": "${task.id}", "priority": "Urgent"}}]},
    {"title": "Delete it", "calls": [{"tool": "delete_task", "input": {"id": "${task.id}"}}]},
    {"title": "Ghost", "calls": [{"tool": "complete_task", "input": {"id": "nope"}}]},
    {"title": "Bad input", "calls": [{"tool": "create_task", "input": {}}]},
    {"title": "Pay supplier", "calls": [{"tool": "send_api_request", "input": {"connection": "erp", "operation": "pay"}}]}
  ]
}
```''', ctx);
      expect(result.usedModel, isTrue);
      expect(result.insights.single.title, 'Rent is overdue');
      expect(result.insights.single.signalKeys, ['task_overdue:${task.id}'],
          reason: 'keys the model invented are dropped');
      expect(result.proposals.single.title, 'Make rent urgent');
      expect(result.rejected, hasLength(5));
      expect(result.rejected.join(' '), contains('delete_task'));
      expect(result.rejected.join(' '), contains('task nope does not exist'));
      expect(result.rejected.join(' '), contains('no write operation erp.pay'));
    });

    test('questions over the daily cap become suggestions', () async {
      final judgement = BrainJudgement(
          registry: buildRegistry(), tasks: TaskRepository(database));
      final result = await judgement.parse(jsonEncode({
        'insights': [
          {'kind': 'question', 'title': 'Q1?'},
          {'kind': 'question', 'title': 'Q2?', 'options': ['A', 'B']},
        ],
      }), context(const [], questionsLeft: 1));
      expect(result.insights[0].kind, Insight.kindQuestion);
      expect(result.insights[0].options, ['Yes', 'No']);
      expect(result.insights[1].kind, Insight.kindSuggestion);
      expect(result.insights[1].options, isEmpty);
    });

    test('an answer that is not JSON says so', () async {
      final judgement = BrainJudgement(
          registry: buildRegistry(), tasks: TaskRepository(database));
      final result =
          await judgement.parse('I could not decide.', context(const []));
      expect(result.rejected, ['the answer was not JSON']);
    });

    test('without a model, several of a kind become one line', () {
      final result = BrainJudgement.fallback([
        for (var i = 0; i < 4; i++) signal('task_overdue:$i'),
        signal('event_conflict:a:b', kind: TaskSignals.kindConflict),
      ]);
      expect(result.usedModel, isFalse);
      expect(result.insights, hasLength(2));
      final grouped = result.insights.firstWhere((i) => i.signalKeys.length == 4);
      expect(grouped.title, '4 tasks are overdue.');
      expect(grouped.priority, 'high');
      expect(result.proposals, isEmpty, reason: 'code never proposes actions');
    });

    test('the same calls make the same key, whatever the key order', () {
      final a = BrainJudgement.proposalKey(const [
        ProposedAction(tool: 'update_task', input: {'id': '1', 'priority': 'High'}),
      ]);
      final b = BrainJudgement.proposalKey(const [
        ProposedAction(tool: 'update_task', input: {'priority': 'High', 'id': '1'}),
      ]);
      expect(a, b);
    });
  });

  // ------------------------------------------------------------ pass --

  group('the thinking pass', () {
    Future<void> quietPlans() async {
      final settings = SettingsRepository(database);
      await BrainSettings.setFlag(settings, BrainSettings.keyPlanDay, false);
      await BrainSettings.setFlag(settings, BrainSettings.keyPlanWeek, false);
    }

    test('without a model it writes plain notes and nothing to approve',
        () async {
      await quietPlans();
      await TaskRepository(database).create(
          title: 'File VAT',
          dueAt: DateTime.now().subtract(const Duration(days: 1)));
      final result = await BrainPass(database: database).run();
      expect(result.ran, isTrue);
      expect(result.usedModel, isFalse);
      expect(result.newSignals, 1);
      expect(result.insightsAdded, 1);
      expect(result.approvalsAdded, 0);
      final open = await InsightRepository(database).listOpen();
      expect(open.single.title, contains('File VAT'));
      expect(open.single.source, 'brain_rules');

      // A second pass right away is too soon; a forced one finds nothing new.
      expect((await BrainPass(database: database).run()).skippedBecause,
          'too_soon');
      final again = await BrainPass(database: database).run(force: true);
      expect(again.insightsAdded, 0);
    });

    test('it does not run while the user is talking or a job runs',
        () async {
      await quietPlans();
      await ChatRepository(database).append('user', 'hello');
      expect((await BrainPass(database: database).run()).skippedBecause,
          'recent_chat');
      final handle = await AgentActivityRepository(database)
          .begin(ActivitySurface.scheduled);
      expect(
          (await BrainPass(database: database).run(force: true))
              .skippedBecause,
          'scheduled_run');
      await handle.end();
    });

    test('it does not run when switched off, unless asked', () async {
      await BrainSettings.setFlag(
          SettingsRepository(database), BrainSettings.keyEnabled, false);
      expect((await BrainPass(database: database).run()).skippedBecause,
          'disabled');
      expect((await BrainPass(database: database).run(force: true)).ran,
          isTrue);
    });

    test('with a model, it proposes - and notifies once', () async {
      await quietPlans();
      mockApiKey('sk-test-key');
      final task = await TaskRepository(database).create(
          title: 'Pay rent',
          dueAt: DateTime.now().subtract(const Duration(days: 2)));
      final key = 'task_overdue:${task.id}';
      var thinkingCalls = 0;
      final mockHttp = MockClient((request) async {
        final decoded = jsonDecode(request.body) as Map;
        final system = decoded['system'];
        final systemText = system is List
            ? '${(system.first as Map)['text']}'
            : '$system';
        expect(systemText, contains('background thinking of Exa'));
        expect(decoded['tools'], isNull);
        thinkingCalls++;
        return http.Response(
          jsonEncode({
            'stop_reason': 'end_turn',
            'content': [
              {
                'type': 'text',
                'text': jsonEncode({
                  'insights': [
                    {
                      'kind': 'question',
                      'title': 'Should rent move to a standing order?',
                      'signal_keys': [key],
                    },
                  ],
                  'actions': [
                    {
                      'title': 'Make rent urgent',
                      'reason': 'It is two days late.',
                      'signal_keys': [key],
                      'calls': [
                        {
                          'tool': 'update_task',
                          'input': {'id': task.id, 'priority': 'Urgent'},
                        },
                      ],
                    },
                    {
                      'title': 'Delete rent',
                      'calls': [
                        {'tool': 'delete_task', 'input': {'id': task.id}},
                      ],
                    },
                  ],
                }),
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final notifications = _RecordingNotifications();
      final registry = buildRegistry(notifications: notifications);
      final orchestrator = buildOrchestrator(registry, mockHttp);
      final pass = BrainPass(
        database: database,
        notifications: notifications,
        orchestratorFactory: () => orchestrator,
      );
      final result = await pass.run();
      expect(thinkingCalls, 1);
      expect(result.usedModel, isTrue);
      expect(result.insightsAdded, 1);
      expect(result.approvalsAdded, 1);
      expect(result.notified, isTrue);

      final waiting = await ApprovalRepository(database).listWaiting();
      expect(waiting.single.title, 'Make rent urgent');
      expect(waiting.single.signalKind, TaskSignals.kindOverdue);
      expect(waiting.single.externalContent, isFalse);
      expect(notifications.posted.single.channelId,
          NotificationService.approvalsChannelId);
      expect(notifications.posted.single.route, BrainPass.approvalsRoute);

      final diagnostics = await DiagnosticsRepository(database).recent();
      expect(diagnostics.map((d) => d.code),
          containsAll(['BRAIN_PASS', 'BRAIN_PROPOSALS_REJECTED']));

      // Nothing ran: the task is untouched until the user says yes.
      expect((await TaskRepository(database).getById(task.id))!.priority,
          'Normal');
      final outcome =
          await buildExecutor(registry).approve(waiting.single.id);
      expect(outcome.allSucceeded, isTrue, reason: outcome.message);
      expect((await TaskRepository(database).getById(task.id))!.priority,
          'Urgent');

      // A second pass with nothing new does not call the model or notify.
      final second = await pass.run(force: true);
      expect(thinkingCalls, 1);
      expect(second.notified, isFalse);
      expect(notifications.posted, hasLength(1));
    });

    test('an unreadable answer is asked for again, shorter', () async {
      await quietPlans();
      mockApiKey('sk-test-key');
      await TaskRepository(database).create(
          title: 'Pay rent',
          dueAt: DateTime.now().subtract(const Duration(days: 2)));
      final prompts = <String>[];
      final mockHttp = MockClient((request) async {
        final decoded = jsonDecode(request.body) as Map;
        final messages = decoded['messages'] as List;
        prompts.add('${(messages.first as Map)['content']}');
        final text = prompts.length == 1
            ? '{"insights": [{"kind": "observation", "title": "Rent is la'
            : jsonEncode({
                'insights': [
                  {'kind': 'observation', 'title': 'Rent is late.'},
                ],
              });
        return http.Response(
          jsonEncode({
            'stop_reason': 'end_turn',
            'content': [
              {'type': 'text', 'text': text},
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final registry = buildRegistry();
      final orchestrator = buildOrchestrator(registry, mockHttp);
      final result = await BrainPass(
        database: database,
        orchestratorFactory: () => orchestrator,
      ).run();
      expect(prompts, hasLength(2));
      expect(prompts.last, contains(BrainJudgement.retryNote));
      expect(result.usedModel, isTrue);
      final open = await InsightRepository(database).listOpen();
      expect(open.single.title, 'Rent is late.');
      final warning = (await DiagnosticsRepository(database).recent())
          .firstWhere((d) => d.code == 'BRAIN_PROPOSALS_REJECTED');
      expect(warning.message, contains('asking again'));
    });

    test('watch suggestions need a business record, matched as words', () {
      ApiOperation op(String name, {String summary = '', String path = '/x'}) =>
          ApiOperation(
            id: name,
            connectionId: 'c',
            name: name,
            method: 'GET',
            path: path,
            summary: summary,
            effect: ApiEffect.read,
            createdAt: DateTime(2027),
            updatedAt: DateTime(2027),
          );
      expect(BrainPass.watchScore(op('get_context', summary: 'Call all tools')), 0);
      expect(BrainPass.watchScore(op('openapi_spec')), 0);
      expect(BrainPass.watchScore(op('listOpenOrders')), greaterThan(3));
      expect(BrainPass.watchScore(op('list_products')), greaterThan(0));
      expect(BrainPass.watchScore(op('get_order', path: '/orders/{id}')),
          lessThan(1));
    });

    test('proposes a day plan in the morning, once', () async {
      final settings = SettingsRepository(database);
      await BrainSettings.setFlag(settings, BrainSettings.keyPlanWeek, false);
      // Wednesday 13 Jan 2027, 08:00.
      final morning = DateTime(2027, 1, 13, 8);
      await TaskRepository(database)
          .create(title: 'Send quote', dueAt: DateTime(2027, 1, 13, 16), estimateMinutes: 60);
      await TaskRepository(database)
          .create(title: 'Book travel', dueAt: DateTime(2027, 1, 14, 12));
      await withClock(Clock.fixed(morning), () async {
        final result = await BrainPass(database: database).run();
        expect(result.approvalsAdded, greaterThanOrEqualTo(1));
        final plan = await ApprovalRepository(database)
            .waitingPlanFor('2027-01-13');
        expect(plan, isNotNull);
        expect(plan!.isPlan, isTrue);
        expect(plan.actions.map((a) => a.tool).toSet(), {'plan_day_item'});
        expect(plan.actions.first.input['start_time'], '09:00');
        // Nothing went on the board yet.
        expect(await DayPlanRepository(database).listForDay(morning), isEmpty);

        final again = await BrainPass(database: database).run(force: true);
        expect(again.approvalsAdded, 0);
      });
    });

    test('a muted kind is not raised again', () async {
      await quietPlans();
      final settings = SettingsRepository(database);
      await BrainSettings.mute(settings, TaskSignals.kindOverdue,
          DateTime.now().add(const Duration(days: 3)));
      await TaskRepository(database).create(
          title: 'File VAT',
          dueAt: DateTime.now().subtract(const Duration(days: 1)));
      final result = await BrainPass(database: database).run();
      expect(result.insightsAdded, 0);
      expect(await BrainSignalRepository(database).unconsumed(), isEmpty);
    });
  });
}

class _RecordingNotifications extends NotificationService {
  final posted = <({String title, String? route, String channelId})>[];

  @override
  Future<void> showNow({
    required int id,
    required String title,
    required String body,
    String? route,
    bool respectQuietHours = true,
    String channel = NotificationPolicy.channelContent,
    String channelId = NotificationService.jobResultsChannelId,
  }) async {
    posted.add((title: title, route: route, channelId: channelId));
  }
}
