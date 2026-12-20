import 'package:clock/clock.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../../data/database/app_database.dart';
import '../../data/models/api_connection.dart';
import '../../data/models/approval.dart';
import '../../data/models/brain_signal.dart';
import '../../data/models/day_plan_entry.dart';
import '../../data/models/insight.dart';
import '../../data/models/schedule_item.dart';
import '../../data/models/task_item.dart';
import '../../data/repositories/agent_activity_repository.dart';
import '../../data/repositories/api_connection_repository.dart';
import '../../data/repositories/api_watch_repository.dart';
import '../../data/repositories/approval_repository.dart';
import '../../data/repositories/brain_signal_repository.dart';
import '../../data/repositories/day_plan_repository.dart';
import '../../data/repositories/diagnostics_repository.dart';
import '../../data/repositories/insight_repository.dart';
import '../../data/repositories/schedule_repository.dart';
import '../../data/repositories/settings_repository.dart';
import '../../data/repositories/system_one_decision_repository.dart';
import '../../data/repositories/task_repository.dart';
import '../../services/ai_client/ai_client.dart';
import '../../services/ai_client/system_one_client.dart';
import 'conversation_yield.dart';
import '../../services/api/api_connector.dart';
import '../../services/api/api_watch_runner.dart';
import '../../services/notifications/notification_service.dart';
import '../orchestrator/agent_orchestrator.dart';
import '../services/duplicate_guard.dart';
import 'brain_judgement.dart';
import 'brain_settings.dart';
import 'day_planner.dart';
import 'fast_decisions.dart';
import 'idle_check.dart';
import 'task_signals.dart';

/// What one thinking pass did.
class BrainPassResult {
  const BrainPassResult({
    this.ran = false,
    this.skippedBecause,
    this.newSignals = 0,
    this.watchesChecked = 0,
    this.insightsAdded = 0,
    this.approvalsAdded = 0,
    this.usedModel = false,
    this.preempted = false,
    this.notified = false,
    this.setAside = 0,
    this.duplicatesFound = 0,
  });

  final bool ran;

  /// Why the pass did not run (or stopped): `disabled`, `too_soon`,
  /// `locked`, or a [BusyReason] code.
  final String? skippedBecause;
  final int newSignals;
  final int watchesChecked;
  final int insightsAdded;
  final int approvalsAdded;
  final bool usedModel;

  /// Stopped partway because the user started talking to Exa.
  final bool preempted;
  final bool notified;

  /// Signals the fast decision model set aside before the judgement call.
  final int setAside;

  /// Likely duplicate tasks the fast decision model raised.
  final int duplicatesFound;
}

/// Exa thinking on its own, while nothing else needs it.
///
/// One pass, in order:
///   1. Only if idle (no scheduled run, no job due, no turn in flight, no
///      message from the user in the last few minutes) and nobody else is
///      already thinking.
///   2. Housekeeping: expire what is out of date, mark proposals whose facts
///      stopped being true.
///   3. Notice, in code: tasks and calendar, then connected-system watches.
///   4. Plan: propose today's / tomorrow's / the week's plan.
///   5. Judge: one model call over the new signals - or code alone, when no
///      model is usable - into insights and proposed actions. When a fast
///      decision model is set up ([FastDecisions]), it first answers, fact
///      by fact, whether each is worth that call, and checks new tasks for
///      likely duplicates.
///   6. Tell the user, once, that actions are waiting.
///
/// Between steps it checks again that Exa is still idle, and stops the moment
/// someone starts talking to it. Whatever it left undone is still marked
/// new, so the next idle pass picks it up; everything it wrote is deduplicated
/// by key, so stopping halfway leaves nothing half-done.
///
/// Nothing in a pass acts on the world. It writes signals, insights and
/// approvals - local rows the user reviews - and the only things that run
/// are read operations on watches the user approved.
class BrainPass {
  BrainPass({
    required AppDatabase database,
    this.notifications,
    this.orchestratorFactory,
    this.connector,
    this.systemOne,
  })  : _database = database,
        settings = SettingsRepository(database),
        signals = BrainSignalRepository(database),
        insights = InsightRepository(database),
        approvals = ApprovalRepository(database),
        tasks = TaskRepository(database),
        schedule = ScheduleRepository(database),
        dayPlan = DayPlanRepository(database),
        connections = ApiConnectionRepository(database),
        watches = ApiWatchRepository(database),
        diagnostics = DiagnosticsRepository(database),
        activity = AgentActivityRepository(database);

  final AppDatabase _database;
  final NotificationService? notifications;

  /// Supplies the orchestrator whose [AgentOrchestrator.think] makes the
  /// model call. Null, or a provider with no key, means code alone.
  final AgentOrchestrator Function()? orchestratorFactory;

  final SettingsRepository settings;
  final BrainSignalRepository signals;
  final InsightRepository insights;
  final ApprovalRepository approvals;
  final TaskRepository tasks;
  final ScheduleRepository schedule;
  final DayPlanRepository dayPlan;
  final ApiConnectionRepository connections;
  final ApiWatchRepository watches;
  final DiagnosticsRepository diagnostics;
  final AgentActivityRepository activity;
  /// Calls connected systems for watches. Defaulted per pass when null;
  /// injectable so tests answer from a recorded client.
  final ApiConnector? connector;

  /// The fast decision model. Null reads it from settings each pass, so a
  /// background isolate and the app see the same configuration.
  final SystemOneClient? systemOne;
  static const _uuid = Uuid();

  /// The least time between two passes. Background wake-ups come every few
  /// minutes; thinking that often only re-reads the same facts.
  static const minInterval = Duration(minutes: 15);

  /// Questions per day. An assistant that asks about everything is worse
  /// than one that occasionally guesses and says so.
  static const maxQuestionsPerDay = 3;

  /// Approval notifications per day; past it, items wait on the screen.
  static const maxNotificationsPerDay = 6;

  /// The notification id for "actions waiting", updated in place.
  static const approvalsNotificationId = 90010;
  static const approvalsRoute = '/settings/pending';

  static const kindDayPlan = 'day_plan';
  static const kindWeekPlan = 'week_plan';
  static const kindWatchSetup = 'watch_setup';

  late final BrainIdleCheck idle = BrainIdleCheck(_database, activity: activity);

  /// Runs one pass. [force] is "Think now": it ignores the interval and
  /// the recent-chat window (the user asking is the point), but still never
  /// runs beside a scheduled job or another thinking pass.
  /// Set when this pass's thinking call stopped for a conversation.
  bool _yielded = false;

  Future<BrainPassResult> run({bool force = false, Duration? budget}) async {
    _yielded = false;
    final startedAt = clock.now();
    final config = await BrainSettings.load(settings);
    if (!config.enabled && !force) {
      return const BrainPassResult(skippedBecause: 'disabled');
    }
    if (!force) {
      final last = DateTime.tryParse(
          await settings.getValue(BrainSettings.keyLastPass) ?? '');
      if (last != null && startedAt.difference(last) < minInterval) {
        return const BrainPassResult(skippedBecause: 'too_soon');
      }
    }
    final busy = await idle.busyReason(
        idleMinutes: config.idleMinutes, ignoreChat: force);
    if (busy != null) return BrainPassResult(skippedBecause: busy.code);
    if (!await activity.tryLockBrain()) {
      return const BrainPassResult(skippedBecause: 'locked');
    }

    var newSignals = 0;
    var watchesChecked = 0;
    var insightsAdded = 0;
    var approvalsAdded = 0;
    var usedModel = false;
    var preempted = false;
    var notified = false;
    var setAside = 0;
    var duplicatesFound = 0;
    bool outOfTime() =>
        budget != null && clock.now().difference(startedAt) > budget;
    Future<bool> stillIdle() => this.stillIdle(config, force);

    try {
      // 2. Housekeeping.
      await approvals.expireDue();
      await insights.expireDue();
      await signals.prune();
      await SystemOneDecisionRepository(_database).prune();

      // The fast decision model, when one is set up. Null means everything
      // below runs as it always did.
      FastDecisions? fast;
      try {
        fast = await FastDecisions.load(
          database: _database,
          settings: settings,
          diagnostics: diagnostics,
          tasks: tasks,
          client: systemOne,
        );
      } catch (_) {
        fast = null;
      }
      Future<bool> keepGoing() async => !outOfTime() && await stillIdle();

      // 3a. Tasks and calendar.
      final collected = await TaskSignals(
              tasks: tasks, schedule: schedule, dayPlan: dayPlan)
          .collect(config);
      for (final entry in collected.entries) {
        newSignals += (await signals.observe(entry.key, entry.value)).length;
      }

      // 3b. Watches, one at a time, yielding between them.
      final runner = ApiWatchRunner(
        connections: connections,
        watches: watches,
        connector: connector ?? ApiConnector(),
        signals: signals,
      );
      for (final watch in await runner.due()) {
        if (outOfTime()) break;
        if (!await stillIdle()) {
          preempted = true;
          break;
        }
        final result = await runner.check(watch);
        watchesChecked++;
        if (result.signalRecorded) newSignals++;
      }

      // 3c. New tasks that repeat an open one - only with a fast model.
      if (fast != null && !preempted) {
        duplicatesFound = await _checkDuplicates(fast, keepGoing);
        newSignals += duplicatesFound;
      }

      await _resolveStale();

      if (!preempted) {
        final muted = await BrainSettings.mutedKinds(settings);
        // 4. Plans and watch suggestions - code, no model.
        approvalsAdded += await _proposePlans(config, muted);
        if (!muted.containsKey(kindWatchSetup)) {
          approvalsAdded += await _proposeWatches();
        }

        // 5. Judgement.
        if (!await stillIdle()) {
          preempted = true;
        } else if (!outOfTime()) {
          final judged = await _judge(config, muted,
              force: force, fast: fast, keepGoing: keepGoing);
          insightsAdded += judged.$1;
          approvalsAdded += judged.$2;
          usedModel = judged.$3;
          setAside = judged.$4;
        }
      }

      // 6. Tell the user once.
      if (config.notify) notified = await _notify();

      // A pass the user interrupted has not had its turn: not stamped, so
      // it runs again at the next quiet moment instead of 15 minutes on.
      if (_yielded) preempted = true;
      if (!preempted) {
        await settings.setValue(
            BrainSettings.keyLastPass, clock.now().toIso8601String());
      }
      if (insightsAdded + approvalsAdded + setAside > 0 || preempted) {
        await diagnostics.record(
          code: preempted ? 'THINKING_PREEMPTED' : 'BRAIN_PASS',
          message: preempted
              ? 'Exa stopped thinking because you started a conversation; '
                  'the rest waits for the next quiet moment.'
              : 'Exa noticed $newSignals new thing(s), saved '
                  '$insightsAdded insight(s) and $approvalsAdded '
                  'proposal(s).',
          context: {
            'new_signals': newSignals,
            'watches_checked': watchesChecked,
            'insights': insightsAdded,
            'approvals': approvalsAdded,
            'used_model': usedModel,
            'set_aside': setAside,
            'duplicates': duplicatesFound,
          },
        );
      }
    } catch (e) {
      await diagnostics.record(
        code: 'BRAIN_PASS_FAILED',
        severity: DiagnosticSeverity.warning,
        message: 'The thinking pass failed: $e',
        error: e,
      );
    } finally {
      await activity.unlockBrain();
    }
    return BrainPassResult(
      ran: true,
      newSignals: newSignals,
      watchesChecked: watchesChecked,
      insightsAdded: insightsAdded,
      approvalsAdded: approvalsAdded,
      usedModel: usedModel,
      preempted: preempted,
      notified: notified,
      setAside: setAside,
      duplicatesFound: duplicatesFound,
    );
  }

  // -------------------------------------------------------- duplicates --

  /// Asks, for each task created since the last check, whether it repeats
  /// an open one, and records each likely match as a signal for the
  /// judgement - which can then suggest closing one. Returns how many it
  /// found.
  Future<int> _checkDuplicates(
      FastDecisions fast, Future<bool> Function() keepGoing) async {
    final now = clock.now();
    final since = DateTime.tryParse(await settings
                .getValue(FastDecisions.keyDuplicatesCheckedUntil) ??
            '') ??
        now.subtract(const Duration(days: 1));
    final open = await tasks.list(openOnly: true);
    final fresh = [
      for (final t in open)
        if (t.createdAt.isAfter(since)) t,
    ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    // A new task can repeat one the user already finished: that is the
    // duplicate they notice most, because the work is done.
    final finished = [
      for (final t in await tasks.list(
          completedSince: now.subtract(DuplicateGuard.completedLookback)))
        if (t.recurrenceRule == null) t,
    ];
    final candidates = [...open, ...finished];
    var found = 0;
    var checkedUntil = since;
    for (final task in fresh.take(FastDecisions.maxDuplicateChecks)) {
      if (fast.isDown || !await keepGoing()) break;
      final match = await fast.duplicateOf(task, candidates);
      if (fast.isDown) break;
      checkedUntil = task.createdAt;
      if (match != null &&
          await signals.record(
              FastDecisions.duplicateSignal(task, match.other, match.p))) {
        found++;
      }
    }
    if (checkedUntil.isAfter(since)) {
      await settings.setValue(FastDecisions.keyDuplicatesCheckedUntil,
          checkedUntil.toIso8601String());
    }
    return found;
  }

  /// Whether Exa is still free to think. Asked again between steps, so a
  /// conversation that starts mid-pass stops it.
  Future<bool> stillIdle(BrainSettings config, bool force) async =>
      await idle.busyReason(
          idleMinutes: config.idleMinutes, ignoreChat: force) ==
      null;

  // ------------------------------------------------------------ stale --

  /// Proposals and insights whose facts have stopped being true. A proposal
  /// is marked stale (still approvable, no longer counted as waiting); an
  /// insight is closed.
  Future<void> _resolveStale() async {
    final waiting = await approvals.listWaiting();
    final insightList = await insights.listOpen(limit: 500);
    final keys = {
      for (final a in waiting) ...a.signalKeys,
      for (final i in insightList) ...i.signalKeys,
    };
    final resolved = await signals.resolvedPersistentKeys(keys);
    if (resolved.isEmpty) return;
    bool allResolved(List<String> k) =>
        k.isNotEmpty && k.every(resolved.contains);
    await approvals.markStaleWhere((a) => allResolved(a.signalKeys));
    await insights.resolveWhere((i) => allResolved(i.signalKeys));
  }

  // ------------------------------------------------------------- plans --

  Future<int> _proposePlans(
      BrainSettings config, Map<String, DateTime> muted) async {
    final now = clock.now();
    final today = DateTime(now.year, now.month, now.day);
    final minute = now.hour * 60 + now.minute;
    var added = 0;
    if (config.planDay && !muted.containsKey(kindDayPlan)) {
      // Morning: today, while there is still a day to plan.
      if (now.hour >= 5 && minute < config.workEndMinute - 60) {
        added += await _proposeDay(config, today, notBefore: minute);
      }
      // Evening: tomorrow.
      if (minute >= config.workEndMinute || now.hour >= 18) {
        added += await _proposeDay(
            config, today.add(const Duration(days: 1)));
      }
    }
    if (config.planWeek && !muted.containsKey(kindWeekPlan)) {
      final sundayAfternoon = now.weekday == DateTime.sunday && now.hour >= 15;
      final mondayMorning = now.weekday == DateTime.monday && now.hour < 11;
      if (sundayAfternoon || mondayMorning) {
        final monday = sundayAfternoon
            ? today.add(const Duration(days: 1))
            : today;
        added += await _proposeWeek(config, monday,
            notBefore: mondayMorning ? minute : null);
      }
    }
    return added;
  }

  bool _isWorkday(DateTime day) =>
      day.weekday != DateTime.saturday && day.weekday != DateTime.sunday;

  /// What is already taken on [day]: events and cards on the board.
  Future<(List<(int, int)>, Set<String>)> _taken(DateTime day) async {
    final events = await schedule.listForDay(day);
    final entries = await dayPlan.listForDay(day);
    return (
      [
        ...DayPlanner.eventRanges(events, day),
        for (final e in entries) (e.startMinute, e.endMinute),
      ],
      {
        for (final e in entries)
          if (e.sourceId != null) e.sourceId!,
      },
    );
  }

  /// A waiting week plan already lays out [day].
  Future<bool> _weekCovers(DateTime day) async {
    final key = DayPlanEntry.dateKey(day);
    for (final approval in await approvals.listWaiting()) {
      if (approval.source != Approval.sourcePlanner) continue;
      if (!(approval.dedupeKey ?? '').startsWith('week:')) continue;
      if (approval.actions.any((a) => a.input['date'] == key)) return true;
    }
    return false;
  }

  Future<int> _proposeDay(BrainSettings config, DateTime day,
      {int? notBefore}) async {
    if (!_isWorkday(day)) return 0;
    final key = DayPlanEntry.dateKey(day);
    if (await _weekCovers(day)) return 0;
    final (busy, onBoard) = await _taken(day);
    final blocks = DayPlanner.plan(
      day: day,
      tasks: await tasks.list(openOnly: true),
      busy: busy,
      workStartMinute: config.workStartMinute,
      workEndMinute: config.workEndMinute,
      notBefore: notBefore,
      exclude: onBoard,
    );
    if (blocks.isEmpty) return 0;
    final label = DateFormat('EEE d MMM').format(day);
    final added = await approvals.propose(Approval(
      id: _uuid.v4(),
      title: 'Plan for $label: ${blocks.length} '
          'block${blocks.length == 1 ? '' : 's'}',
      reason: _planReason(blocks),
      source: Approval.sourcePlanner,
      signalKind: kindDayPlan,
      actions: [for (final b in blocks) _planAction(b)],
      refs: {'task': [for (final b in blocks) b.task.id]},
      planDate: key,
      dedupeKey: 'plan:$key',
      createdAt: clock.now(),
      expiresAt: day.add(const Duration(days: 1)),
    ));
    return added ? 1 : 0;
  }

  Future<int> _proposeWeek(BrainSettings config, DateTime monday,
      {int? notBefore}) async {
    final key = DayPlanEntry.dateKey(monday);
    final open = await tasks.list(openOnly: true);
    final placed = <String>{};
    final blocks = <PlannedBlock>[];
    final now = clock.now();
    final today = DateTime(now.year, now.month, now.day);
    for (var i = 0; i < 5; i++) {
      final day = monday.add(Duration(days: i));
      if (day.isBefore(today)) continue;
      final (busy, onBoard) = await _taken(day);
      final dayBlocks = DayPlanner.plan(
        day: day,
        tasks: open,
        busy: busy,
        workStartMinute: config.workStartMinute,
        workEndMinute: config.workEndMinute,
        notBefore: DayPlanEntry.dateKey(day) == DayPlanEntry.dateKey(today)
            ? notBefore
            : null,
        exclude: {...onBoard, ...placed},
        maxBlocks: 6,
      );
      for (final b in dayBlocks) {
        placed.add(b.task.id);
      }
      blocks.addAll(dayBlocks);
    }
    if (blocks.isEmpty) return 0;
    final added = await approvals.propose(Approval(
      id: _uuid.v4(),
      title: 'Plan for the week of ${DateFormat('EEE d MMM').format(monday)}: '
          '${blocks.length} block${blocks.length == 1 ? '' : 's'}',
      reason: _planReason(blocks, withDay: true),
      source: Approval.sourcePlanner,
      signalKind: kindWeekPlan,
      actions: [for (final b in blocks) _planAction(b, withDay: true)],
      refs: {'task': [for (final b in blocks) b.task.id]},
      planDate: DayPlanEntry.dateKey(blocks.first.date),
      dedupeKey: 'week:$key',
      createdAt: clock.now(),
      expiresAt: monday.add(const Duration(days: 5)),
    ));
    return added ? 1 : 0;
  }

  static ProposedAction _planAction(PlannedBlock b, {bool withDay = false}) {
    final end = DayPlanEntry.formatMinuteOfDay(b.startMinute + b.durationMinutes);
    final day = withDay ? '${DateFormat('EEE').format(b.date)} ' : '';
    return ProposedAction(
      tool: 'plan_day_item',
      input: b.toToolInput(),
      label: '$day${b.startLabel}-$end ${b.task.title}',
    );
  }

  static String _planReason(List<PlannedBlock> blocks, {bool withDay = false}) {
    final lines = [
      for (final b in blocks)
        '${withDay ? '${DateFormat('EEE').format(b.date)} ' : ''}'
            '${b.startLabel} ${b.task.title} (${b.durationMinutes} min'
            '${b.estimated ? ', estimated' : ''}) - ${b.why}',
    ];
    final guessed = blocks.where((b) => b.estimated).length;
    return [
      ...lines,
      if (guessed > 0)
        '$guessed task${guessed == 1 ? ' has' : 's have'} no time estimate, '
            'so ${TaskItem.defaultEstimateMinutes} minutes was assumed.',
    ].join('\n');
  }

  // ----------------------------------------------------------- watches --

  /// For a newly connected system, propose a few watches worth having -
  /// once per system, and only for read operations that need no input.
  Future<int> _proposeWatches() async {
    var added = 0;
    for (final connection in await connections.listConnections(
        enabledOnly: true)) {
      final surveyedKey = '${BrainSettings.surveyedPrefix}${connection.id}';
      if (await settings.getValue(surveyedKey) != null) continue;
      if ((await watches.list(connectionId: connection.id)).isNotEmpty) {
        await settings.setValue(surveyedKey, clock.now().toIso8601String());
        continue;
      }
      final ops = await connections.listOperations(connection.id,
          enabledOnly: true);
      final candidates = [
        for (final op in ops)
          if (op.effect == ApiEffect.read &&
              !op.params.any((p) => p.required) &&
              watchScore(op) > 0)
            op,
      ]..sort((a, b) => watchScore(b).compareTo(watchScore(a)));
      for (final op in candidates.take(3)) {
        final title = watchTitle(op);
        final ok = await approvals.propose(Approval(
          id: _uuid.v4(),
          title: 'Watch "$title" in ${connection.title}',
          reason: 'Exa would check this every hour while idle and tell you '
              'what changed - new records, status changes, totals moving '
              'away from usual. It only ever reads.',
          source: Approval.sourceWatchSetup,
          signalKind: kindWatchSetup,
          actions: [
            ProposedAction(
              tool: 'create_api_watch',
              input: {
                'connection': connection.name,
                'operation': op.name,
                'title': title,
              },
              label: 'Watch $title',
            ),
          ],
          dedupeKey: 'watch_setup:${connection.id}:${op.name}',
          createdAt: clock.now(),
        ));
        if (ok) added++;
      }
      await settings.setValue(surveyedKey, clock.now().toIso8601String());
    }
    return added;
  }

  /// How likely [op] is to be worth watching: lists of business records
  /// whose changes mean something.
  static int watchScore(ApiOperation op) {
    // Split camelCase and separators so `listOpenOrders` reads as words.
    final text = '${op.name} ${op.summary} ${op.path} ${op.tag}'
        .replaceAllMapped(RegExp(r'([a-z])([A-Z])'), (m) => '${m[1]} ${m[2]}')
        .replaceAll(RegExp(r'[_\-./{}]+'), ' ')
        .toLowerCase();
    // Word starts only: "all" must not match "call", nor "open" "openapi".
    bool has(String word) => RegExp('\\b$word').hasMatch(text);
    var score = 0;
    const strong = [
      'order', 'invoice', 'overdue', 'payment', 'stock', 'inventory',
      'quote', 'ticket', 'shipment', 'deliver', 'purchase', 'bill',
      'product', 'customer', 'sale', 'lead', 'deal', 'receivable',
      'payable',
    ];
    const weak = ['list', 'search', 'open', 'pending', 'low', 'due', 'all'];
    for (final word in strong) {
      if (has(word)) score += 3;
    }
    // Without a business record in it, nothing is worth watching.
    if (score == 0) return 0;
    for (final word in weak) {
      if (has('$word\\b')) score += 1;
    }
    // A path ending in a parameter fetches one record, not a list.
    if (RegExp(r'\{[^}]+\}$').hasMatch(op.path)) score -= 10;
    if (text.contains('health') || text.contains('ping') ||
        text.contains('version') || text.contains('spec')) {
      score -= 10;
    }
    return score;
  }

  static String watchTitle(ApiOperation op) {
    final summary = op.summary.trim();
    if (summary.isNotEmpty && summary.length <= 60) return summary;
    final words = op.name.replaceAll(RegExp(r'[_\-.]+'), ' ').trim();
    return words.isEmpty
        ? op.name
        : '${words[0].toUpperCase()}${words.substring(1)}';
  }

  // ---------------------------------------------------------- judgement --

  /// Returns (insights added, approvals added, used the model, signals set
  /// aside by the fast decision model).
  Future<(int, int, bool, int)> _judge(
    BrainSettings config,
    Map<String, DateTime> muted, {
    bool force = false,
    FastDecisions? fast,
    Future<bool> Function()? keepGoing,
  }) async {
    final fresh = await signals.unconsumed(limit: 30);
    if (fresh.isEmpty) return (0, 0, false, 0);
    // A muted kind is consumed silently: the user said, by dismissing it
    // again and again, that it is not worth their attention.
    final silenced = [for (final s in fresh) if (muted.containsKey(s.kind)) s];
    await signals.markConsumed([for (final s in silenced) s.key]);
    var toThink = [
      for (final s in fresh)
        if (!muted.containsKey(s.kind)) s,
    ];
    if (toThink.isEmpty) return (0, 0, false, 0);

    // The fast decision model, fact by fact: is this worth the judgement
    // call? What it sets aside is consumed, as a muted kind is - a fact
    // stays open, and is still shown to the next call as context.
    var setAside = 0;
    if (fast != null) {
      final gated = await fast.gate(toThink, keepGoing: keepGoing);
      if (gated.dropped.isNotEmpty) {
        setAside = gated.dropped.length;
        await signals.markConsumed([for (final s in gated.dropped) s.key]);
        await diagnostics.record(
          code: 'SYSTEM_ONE_SET_ASIDE',
          message: 'The fast decision model set aside $setAside of '
              '${toThink.length} new thing(s) as not worth raising.',
          context: {
            'set_aside': [for (final s in gated.dropped) s.title],
          },
        );
      }
      toThink = gated.kept;
      if (toThink.isEmpty) return (0, 0, false, setAside);
    }

    final now = clock.now();
    final today = DateTime(now.year, now.month, now.day);
    final freshKeys = {for (final s in toThink) s.key};
    final questionsToday =
        await insights.countCreatedSince(today, kind: Insight.kindQuestion);
    final events = <ScheduleItem>[
      ...await schedule.listForDay(today),
      ...await schedule.listForDay(today.add(const Duration(days: 1))),
    ];
    final writeOps = <String, List<ApiOperation>>{};
    for (final c in await connections.listConnections(enabledOnly: true)) {
      final ops = [
        for (final op
            in await connections.listOperations(c.id, enabledOnly: true))
          if (op.effect == ApiEffect.write) op,
      ];
      if (ops.isNotEmpty) writeOps[c.name] = ops;
    }
    final context = BrainContext(
      now: now,
      settings: config,
      newSignals: toThink,
      otherOpenSignals: [
        for (final s in await signals.open())
          if (!freshKeys.contains(s.key)) s,
      ],
      openTasks: await tasks.list(openOnly: true),
      events: events,
      waitingApprovals: [for (final a in await approvals.listWaiting()) a.title],
      writeOperations: writeOps,
      questionsLeftToday: (maxQuestionsPerDay - questionsToday).clamp(0, 3),
    );

    JudgementResult? result;
    final orchestrator = orchestratorFactory?.call();
    if (orchestrator != null) {
      final judgement = BrainJudgement(
          registry: orchestrator.registry, tasks: tasks);
      final prompt = judgement.buildPrompt(context);
      // A second, shorter ask when the first answer could not be read: a
      // model that ran out of room mid-JSON, or wrapped it in prose, nearly
      // always manages a smaller object on its own.
      for (final attempt in [1, 2]) {
        if (attempt == 2 && !await stillIdle(config, force)) break;
        AiResponse? response;
        try {
          // Stops mid-answer if the user starts talking to Exa: their
          // request must not queue behind this one on the AI server.
          response = await yieldingToConversation(
            _database,
            () => orchestrator.think(
              system: BrainJudgement.system,
              prompt: attempt == 1
                  ? prompt
                  : '$prompt\n\n${BrainJudgement.retryNote}',
            ),
          );
        } on AiCancelledException {
          _yielded = true;
          await diagnostics.record(
            code: 'BRAIN_YIELDED',
            message: 'Stopped thinking because you started talking to Exa; '
                'it picks up again at the next quiet moment.',
          );
          break;
        } catch (e) {
          await diagnostics.warn(
            code: 'BRAIN_MODEL_FAILED',
            message: 'The thinking call failed, so Exa wrote plain notes '
                'instead: $e',
          );
          break;
        }
        if (response == null) break;
        final parsed = await judgement.parse(response.text, context);
        // An answer that was not JSON at all falls back to code; an answer
        // that deliberately said nothing is respected.
        final unreadable = parsed.insights.isEmpty &&
            parsed.proposals.isEmpty &&
            parsed.rejected.contains(BrainJudgement.notJson);
        if (parsed.rejected.isNotEmpty) {
          final text = response.text.trim();
          await diagnostics.warn(
            code: 'BRAIN_PROPOSALS_REJECTED',
            message: 'Dropped part of what the thinking call suggested'
                '${unreadable && attempt == 1 ? ' (asking again, shorter)' : ''}'
                ': ${parsed.rejected.join('; ')}',
            context: {
              'rejected': parsed.rejected,
              'attempt': attempt,
              if (unreadable) ...{
                'answer_chars': text.length,
                'output_tokens': ?response.outputTokens,
                'answer_start':
                    text.length > 300 ? text.substring(0, 300) : text,
                'answer_end': text.length > 300
                    ? text.substring(text.length - 120)
                    : null,
              },
            },
          );
        }
        if (!unreadable) {
          result = parsed;
          break;
        }
      }
    }
    result ??= BrainJudgement.fallback(toThink);

    final byKey = {for (final s in toThink) s.key: s};
    final anyExternal = toThink.any((s) => s.externalContent);
    var insightsAdded = 0;
    var approvalsAdded = 0;
    for (final draft in result.insights) {
      final kind = draft.signalKeys.isEmpty
          ? null
          : byKey[draft.signalKeys.first]?.kind;
      final insight = Insight(
        id: _uuid.v4(),
        kind: draft.kind,
        title: draft.title,
        body: draft.body,
        priority: draft.priority,
        source: result.usedModel ? 'brain' : 'brain_rules',
        signalKind: kind,
        signalKeys: draft.signalKeys,
        refs: _mergeRefs([
          for (final k in draft.signalKeys)
            if (byKey[k] != null) byKey[k]!,
        ]),
        options: draft.options,
        dedupeKey: BrainJudgement.insightKey(draft),
        createdAt: now,
        updatedAt: now,
        expiresAt: now.add(const Duration(days: 7)),
      );
      final ok = await insights.add(insight);
      if (ok) insightsAdded++;
      // Its guess at the answer, kept to compare with the user's. The
      // question is asked either way.
      if (ok &&
          fast != null &&
          insight.kind == Insight.kindQuestion &&
          !fast.isDown &&
          (keepGoing == null || await keepGoing())) {
        await fast.guessAnswer(insight);
      }
    }
    for (final draft in result.proposals) {
      final referenced = [
        for (final k in draft.signalKeys)
          if (byKey[k] != null) byKey[k]!,
      ];
      final ok = await approvals.propose(Approval(
        id: _uuid.v4(),
        title: draft.title,
        reason: draft.reason,
        source: Approval.sourceBrain,
        signalKind: referenced.isEmpty ? null : referenced.first.kind,
        actions: draft.calls,
        signalKeys: draft.signalKeys,
        refs: _mergeRefs(referenced),
        // Unsure where it came from? Then assume outside.
        externalContent: referenced.isEmpty
            ? anyExternal
            : referenced.any((s) => s.externalContent),
        dedupeKey: BrainJudgement.proposalKey(draft.calls),
        createdAt: now,
        expiresAt: now.add(const Duration(days: 7)),
      ));
      if (ok) approvalsAdded++;
    }
    await signals.markConsumed(freshKeys);
    return (insightsAdded, approvalsAdded, result.usedModel, setAside);
  }

  static Map<String, List<String>> _mergeRefs(List<BrainSignal> from) {
    final merged = <String, Set<String>>{};
    for (final s in from) {
      for (final e in s.refs.entries) {
        merged.putIfAbsent(e.key, () => {}).addAll(e.value);
      }
    }
    return {for (final e in merged.entries) e.key: e.value.toList()};
  }

  // ------------------------------------------------------------- notify --

  /// One notification for everything new in the queue, updated in place,
  /// at most [maxNotificationsPerDay] a day. Quiet hours hold it back; the
  /// items wait on the screen either way.
  Future<bool> _notify() async {
    final service = notifications;
    final fresh = await approvals.unnotified();
    if (fresh.isEmpty) return false;
    final today = DayPlanEntry.dateKey(clock.now());
    const countKey = 'brain.notified_on';
    final raw = await settings.getValue(countKey) ?? '';
    final parts = raw.split('|');
    final sentToday =
        parts.length == 2 && parts[0] == today ? int.tryParse(parts[1]) ?? 0 : 0;
    await approvals.markNotified([for (final a in fresh) a.id]);
    if (service == null || sentToday >= maxNotificationsPerDay) return false;
    final waiting = await approvals.waitingCount();
    final titles = fresh.take(3).map((a) => a.title).join('\n');
    await service.showNow(
      id: approvalsNotificationId,
      title: waiting == 1
          ? 'Exa has an action for review'
          : 'Exa has $waiting actions for review',
      body: titles,
      route: approvalsRoute,
      channelId: NotificationService.approvalsChannelId,
    );
    await settings.setValue(countKey, '$today|${sentToday + 1}');
    return true;
  }
}
