import 'package:clock/clock.dart';
import 'package:intl/intl.dart';

import '../../data/models/agent_datetime_label.dart';
import '../../data/models/brain_signal.dart';
import '../../data/models/day_plan_entry.dart';
import '../../data/models/schedule_item.dart';
import '../../data/models/task_item.dart';
import '../../data/repositories/day_plan_repository.dart';
import '../../data/repositories/schedule_repository.dart';
import '../../data/repositories/task_repository.dart';
import 'brain_settings.dart';
import 'day_planner.dart';

/// Notices, in code, what is worth thinking about in the user's tasks and
/// calendar. Each check is a plain rule over stored values, so a pass that
/// finds nothing costs a few queries and no model call.
class TaskSignals {
  TaskSignals({
    required this.tasks,
    required this.schedule,
    required this.dayPlan,
  });

  final TaskRepository tasks;
  final ScheduleRepository schedule;
  final DayPlanRepository dayPlan;

  static const sourceTasks = 'tasks';
  static const sourceCalendar = 'calendar';

  static const kindOverdue = 'task_overdue';
  static const kindDueSoon = 'task_due_soon';
  static const kindStale = 'task_stale';
  static const kindOverloaded = 'day_overloaded';
  static const kindConflict = 'event_conflict';

  /// A task with no due date that has not changed in this long is either
  /// forgotten or no longer wanted - worth one question.
  static const staleAfter = Duration(days: 14);

  /// "Due soon" means within this window and not yet overdue.
  static const dueSoonWithin = Duration(hours: 48);

  /// Signals by source, ready for `BrainSignalRepository.observe`.
  Future<Map<String, List<BrainSignal>>> collect(BrainSettings settings) async {
    final now = clock.now();
    final today = DateTime(now.year, now.month, now.day);
    final tomorrow = today.add(const Duration(days: 1));
    final open = await tasks.list(openOnly: true);

    final planned = {
      ...await dayPlan.plannedSourceIds(today),
      ...await dayPlan.plannedSourceIds(tomorrow),
    };

    final taskSignals = <BrainSignal>[];
    for (final task in open) {
      final due = task.dueAt;
      if (due != null && due.isBefore(now)) {
        final days = now.difference(due).inDays;
        taskSignals.add(BrainSignal(
          key: '$kindOverdue:${task.id}',
          source: sourceTasks,
          kind: kindOverdue,
          title: '"${task.title}" is overdue (was due '
              '${agentDateTimeLabel(due)}).',
          refs: {'task': [task.id]},
          data: {..._taskData(task), 'days_overdue': days},
        ));
      } else if (due != null &&
          due.difference(now) <= dueSoonWithin &&
          !planned.contains(task.id)) {
        taskSignals.add(BrainSignal(
          key: '$kindDueSoon:${task.id}',
          source: sourceTasks,
          kind: kindDueSoon,
          title: '"${task.title}" is due ${agentDateTimeLabel(due)} and has '
              'no time set aside on the plan.',
          refs: {'task': [task.id]},
          data: _taskData(task),
        ));
      } else if (due == null && now.difference(task.updatedAt) > staleAfter) {
        final days = now.difference(task.updatedAt).inDays;
        taskSignals.add(BrainSignal(
          key: '$kindStale:${task.id}',
          source: sourceTasks,
          kind: kindStale,
          title: '"${task.title}" has no due date and has not changed in '
              '$days days.',
          refs: {'task': [task.id]},
          data: {..._taskData(task), 'days_untouched': days},
        ));
      }
    }

    final calendarSignals = <BrainSignal>[];
    for (final day in [today, tomorrow]) {
      final events = await schedule.listForDay(day);
      calendarSignals.addAll(_conflicts(events, day));
      final overload = await _overload(day, events, open, settings, now);
      if (overload != null) calendarSignals.add(overload);
    }

    return {sourceTasks: taskSignals, sourceCalendar: calendarSignals};
  }

  /// More fixed and due work on [day] than the working day can hold.
  Future<BrainSignal?> _overload(DateTime day, List<ScheduleItem> events,
      List<TaskItem> open, BrainSettings settings, DateTime now) async {
    final isToday = DayPlanEntry.dateKey(day) == DayPlanEntry.dateKey(now);
    var dayStart = settings.workStartMinute;
    if (isToday) {
      final nowMinute = now.hour * 60 + now.minute;
      if (nowMinute > dayStart) dayStart = nowMinute;
    }
    final capacity = settings.workEndMinute - dayStart;
    if (capacity <= 0) return null;

    var eventMinutes = 0;
    for (final (from, to) in DayPlanner.eventRanges(events, day)) {
      final start = from < dayStart ? dayStart : from;
      final end = to > settings.workEndMinute ? settings.workEndMinute : to;
      if (end > start) eventMinutes += end - start;
    }
    final dueThatDay = open.where((t) =>
        t.dueAt != null && DayPlanEntry.dateKey(t.dueAt!) ==
            DayPlanEntry.dateKey(day));
    var taskMinutes = 0;
    for (final task in dueThatDay) {
      taskMinutes += task.estimateMinutes ?? TaskItem.defaultEstimateMinutes;
    }
    final needed = eventMinutes + taskMinutes;
    // Overloaded only past the day's capacity, and only with real work
    // due: a day of back-to-back meetings is not something to fix.
    if (needed <= capacity || taskMinutes == 0) return null;
    final key = DayPlanEntry.dateKey(day);
    final dayName = isToday ? 'Today' : DateFormat('EEEE').format(day);
    return BrainSignal(
      key: '$kindOverloaded:$key',
      source: sourceCalendar,
      kind: kindOverloaded,
      title: '$dayName has about ${_hours(needed)} of meetings and due work '
          'but only ${_hours(capacity)} of working time left.',
      refs: {'task': [for (final t in dueThatDay) t.id]},
      data: {
        'date': key,
        'event_minutes': eventMinutes,
        'due_task_minutes': taskMinutes,
        'capacity_minutes': capacity,
        'due_tasks': [for (final t in dueThatDay) _taskData(t)],
      },
    );
  }

  List<BrainSignal> _conflicts(List<ScheduleItem> events, DateTime day) {
    final live = [
      for (final e in events)
        if (!e.status.toLowerCase().startsWith('cancel')) e,
    ]..sort((a, b) => a.startAt.compareTo(b.startAt));
    final out = <BrainSignal>[];
    for (var i = 0; i < live.length; i++) {
      final a = live[i];
      final aEnd = a.endAt ?? a.startAt.add(const Duration(minutes: 30));
      for (var j = i + 1; j < live.length; j++) {
        final b = live[j];
        if (!b.startAt.isBefore(aEnd)) break;
        final ids = [a.id, b.id]..sort();
        out.add(BrainSignal(
          key: '$kindConflict:${ids.join(':')}',
          source: sourceCalendar,
          kind: kindConflict,
          title: '"${a.title}" and "${b.title}" overlap on '
              '${agentDateLabel(day)}.',
          refs: {'event': ids},
          data: {
            'events': [
              for (final e in [a, b])
                {
                  'id': e.id,
                  'title': e.title,
                  'start': agentDateTimeLabel(e.startAt),
                  if (e.endAt != null) 'end': agentDateTimeLabel(e.endAt!),
                },
            ],
          },
        ));
      }
    }
    return out;
  }

  static Map<String, Object?> _taskData(TaskItem task) => {
        'task_id': task.id,
        'title': task.title,
        'priority': task.priority,
        if (task.dueAt != null) 'due_at_label': agentDateTimeLabel(task.dueAt!),
        if (task.estimateMinutes != null)
          'estimate_minutes': task.estimateMinutes,
      };

  static String _hours(int minutes) {
    final h = minutes ~/ 60;
    final m = minutes % 60;
    if (h == 0) return '$m minutes';
    return m == 0 ? '$h h' : '$h h ${m}m';
  }
}
