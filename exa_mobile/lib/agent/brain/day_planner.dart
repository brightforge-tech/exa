import 'package:intl/intl.dart';

import '../../data/models/day_plan_entry.dart';
import '../../data/models/schedule_item.dart';
import '../../data/models/task_item.dart';

/// One block the planner wants on the board.
class PlannedBlock {
  const PlannedBlock({
    required this.task,
    required this.date,
    required this.startMinute,
    required this.durationMinutes,
    required this.why,
    this.estimated = false,
  });

  final TaskItem task;
  final DateTime date;
  final int startMinute;
  final int durationMinutes;

  /// Why this task, in a few words: "overdue since Monday", "due Thursday".
  final String why;

  /// The duration is the default, not the task's own estimate.
  final bool estimated;

  String get startLabel => DayPlanEntry.formatMinuteOfDay(startMinute);

  /// The `plan_day_item` call that puts this block on the board.
  Map<String, Object?> toToolInput() => {
        'task_id': task.id,
        'date': DayPlanEntry.dateKey(date),
        'start_time': startLabel,
        'duration_minutes': durationMinutes,
      };
}

/// Lays out a day from open tasks, around what is already fixed.
///
/// Deliberately code, not a model: where a task fits is arithmetic over
/// working hours, events and estimates, and a model asked to do arithmetic
/// over a calendar is the one component that can double-book it. Judgement
/// - "is this too much for one day?" - is left to the thinking pass, which
/// is handed the overload as a signal.
class DayPlanner {
  const DayPlanner._();

  /// Most blocks proposed for one day. A plan longer than this is a list
  /// nobody reads to the end.
  static const maxBlocksPerDay = 8;

  /// Tasks due further out than this are left for later unless urgent.
  static const lookaheadDays = 7;

  /// Ranks [tasks] for [day]: overdue first, then by due date, then by
  /// priority. Closed, waiting and far-off tasks are dropped.
  static List<TaskItem> rank(List<TaskItem> tasks, DateTime day) {
    final dayStart = DateTime(day.year, day.month, day.day);
    final horizon = dayStart.add(const Duration(days: lookaheadDays + 1));
    final candidates = tasks.where((t) {
      if (!t.isOpen || t.status == 'Waiting') return false;
      final due = t.dueAt;
      if (due == null) return _priorityRank(t.priority) <= 1;
      return due.isBefore(horizon) || _priorityRank(t.priority) == 0;
    }).toList();
    candidates.sort((a, b) {
      final aOver = a.dueAt != null && a.dueAt!.isBefore(dayStart);
      final bOver = b.dueAt != null && b.dueAt!.isBefore(dayStart);
      if (aOver != bOver) return aOver ? -1 : 1;
      final byPriority =
          _priorityRank(a.priority).compareTo(_priorityRank(b.priority));
      final aDue = a.dueAt;
      final bDue = b.dueAt;
      if (aDue != null && bDue != null) {
        final byDay = _dayIndex(aDue).compareTo(_dayIndex(bDue));
        if (byDay != 0) return byDay;
        return byPriority != 0 ? byPriority : aDue.compareTo(bDue);
      }
      if (aDue != null) return -1;
      if (bDue != null) return 1;
      return byPriority != 0 ? byPriority : a.createdAt.compareTo(b.createdAt);
    });
    return candidates;
  }

  /// Plans [day]. [busy] are minute ranges already taken (events, cards on
  /// the board); [notBefore] is the earliest start (now, for today);
  /// [exclude] are task ids not to plan (already on the board, or planned
  /// for another day of the same week).
  static List<PlannedBlock> plan({
    required DateTime day,
    required List<TaskItem> tasks,
    required List<(int, int)> busy,
    required int workStartMinute,
    required int workEndMinute,
    int? notBefore,
    Set<String> exclude = const {},
    int maxBlocks = maxBlocksPerDay,
  }) {
    const slot = DayPlanEntry.slotMinutes;
    final taken = [...busy]..sort((a, b) => a.$1.compareTo(b.$1));
    var earliest = workStartMinute;
    if (notBefore != null && notBefore > earliest) earliest = notBefore;
    earliest = ((earliest + slot - 1) ~/ slot) * slot;

    int? fit(int duration) {
      var candidate = earliest;
      while (candidate + duration <= workEndMinute) {
        (int, int)? clash;
        for (final range in taken) {
          if (range.$1 < candidate + duration && candidate < range.$2) {
            clash = range;
            break;
          }
        }
        if (clash == null) return candidate;
        candidate = ((clash.$2 + slot - 1) ~/ slot) * slot;
      }
      return null;
    }

    final blocks = <PlannedBlock>[];
    for (final task in rank(tasks, day)) {
      if (blocks.length >= maxBlocks) break;
      if (exclude.contains(task.id)) continue;
      final estimate = task.estimateMinutes;
      final duration = estimate ?? TaskItem.defaultEstimateMinutes;
      final start = fit(duration);
      if (start == null) continue;
      taken
        ..add((start, start + duration))
        ..sort((a, b) => a.$1.compareTo(b.$1));
      blocks.add(PlannedBlock(
        task: task,
        date: day,
        startMinute: start,
        durationMinutes: duration,
        why: _why(task, day),
        estimated: estimate == null,
      ));
    }
    blocks.sort((a, b) => a.startMinute.compareTo(b.startMinute));
    return blocks;
  }

  /// Minute ranges [events] occupy on [day].
  static List<(int, int)> eventRanges(List<ScheduleItem> events, DateTime day) {
    final dayStart = DateTime(day.year, day.month, day.day);
    final ranges = <(int, int)>[];
    for (final event in events) {
      if (_isCanceled(event.status)) continue;
      final end = event.endAt ?? event.startAt.add(const Duration(minutes: 30));
      final from = event.startAt.difference(dayStart).inMinutes;
      final to = end.difference(dayStart).inMinutes;
      if (to <= 0 || from >= 24 * 60) continue;
      ranges.add((from < 0 ? 0 : from, to > 24 * 60 ? 24 * 60 : to));
    }
    return ranges;
  }

  static bool _isCanceled(String status) {
    final s = status.toLowerCase();
    return s.startsWith('cancel') || s == 'declined';
  }

  static String _why(TaskItem task, DateTime day) {
    final due = task.dueAt;
    final dayStart = DateTime(day.year, day.month, day.day);
    // A weekday name only within the week either side; "overdue since
    // Friday" about a task due in July reads as last Friday.
    String when(DateTime date) =>
        (_dayIndex(date) - _dayIndex(day)).abs() < 7
            ? DateFormat('EEEE').format(date)
            : DateFormat('d MMM').format(date);
    if (due != null && due.isBefore(dayStart)) {
      return 'overdue since ${when(due)}';
    }
    if (due != null) {
      final sameDay = _dayIndex(due) == _dayIndex(day);
      return sameDay ? 'due that day' : 'due ${when(due)}';
    }
    return '${task.priority.toLowerCase()} priority';
  }

  static int _dayIndex(DateTime value) =>
      DateTime.utc(value.year, value.month, value.day)
          .millisecondsSinceEpoch ~/
      Duration.millisecondsPerDay;

  static int _priorityRank(String priority) => switch (priority) {
        'Urgent' => 0,
        'High' => 1,
        'Normal' => 2,
        _ => 3,
      };
}
