import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../data/models/approval.dart';
import '../../data/models/email_item.dart';
import '../../data/models/insight.dart';
import '../../data/models/reminder.dart';
import '../../data/models/schedule_item.dart';
import '../../data/models/task_item.dart';
import '../../shared/providers.dart';
import '../../shared/theme/exa_theme.dart';

/// Everything happening "today", aggregated for the home panel. Mirrors the
/// data the daily-summary job already gathers (job_runner `_runDailySummary`).
class TodayDashboard {
  const TodayDashboard({
    required this.overdue,
    required this.dueToday,
    required this.events,
    required this.reminders,
    required this.undigestedEmails,
    this.insights = const [],
    this.waitingApprovals = 0,
    this.proposedRecordingTasks = const [],
  });

  final List<TaskItem> overdue;
  final List<TaskItem> dueToday;
  final List<ScheduleItem> events;

  /// Reminder occurrences that fire today, as (reminder, fire-time) pairs.
  final List<MapEntry<Reminder, DateTime>> reminders;
  final List<EmailItem> undigestedEmails;

  /// What Exa noticed on its own and wants the user to see.
  final List<Insight> insights;

  /// Actions Exa proposed that are waiting for a yes.
  final int waitingApprovals;

  /// Task candidates proposed automatically from saved recordings. They are a
  /// subset of [waitingApprovals] and stay proposals until approved.
  final List<Approval> proposedRecordingTasks;

  bool get isEmpty =>
      overdue.isEmpty &&
      dueToday.isEmpty &&
      events.isEmpty &&
      reminders.isEmpty &&
      undigestedEmails.isEmpty &&
      insights.isEmpty &&
      waitingApprovals == 0 &&
      proposedRecordingTasks.isEmpty;

  int get scheduleCount => events.length + reminders.length;
}

/// Aggregates today's schedule, reminders, tasks, and new emails. autoDispose
/// so it releases when the Exa tab is offstage; invalidated on tab revisit /
/// app resume / after a quick action.
final todayDashboardProvider = FutureProvider.autoDispose<TodayDashboard>((
  ref,
) async {
  final now = DateTime.now();
  final startOfDay = DateTime(now.year, now.month, now.day);
  final startOfTomorrow = startOfDay.add(const Duration(days: 1));

  final tasks = ref.watch(taskRepositoryProvider);
  final overdue = await tasks.listOverdue();
  final dueToday = (await tasks.list(
    openOnly: true,
    dueBefore: startOfTomorrow,
  )).where((t) => !overdue.any((o) => o.id == t.id)).toList();
  final events = await ref.watch(scheduleRepositoryProvider).listForDay(now);
  final reminders = await ref
      .watch(reminderRepositoryProvider)
      .occurrencesBetween(startOfDay, startOfTomorrow);
  final undigested = await ref.watch(emailRepositoryProvider).undigested();
  // The proactive layer is extra: a failure there must not cost the panel.
  var insights = const <Insight>[];
  var waiting = 0;
  var proposedRecordingTasks = const <Approval>[];
  try {
    insights = await ref.watch(insightRepositoryProvider).listOpen(limit: 4);
    final approvals = ref.watch(approvalRepositoryProvider);
    await approvals.expireDue();
    waiting = await approvals.waitingCount();
    proposedRecordingTasks = await approvals.waitingRecordingTasks();
  } catch (_) {}

  return TodayDashboard(
    overdue: overdue,
    dueToday: dueToday,
    events: events,
    reminders: reminders,
    undigestedEmails: undigested,
    insights: insights,
    waitingApprovals: waiting,
    proposedRecordingTasks: proposedRecordingTasks,
  );
});

/// One row in the panel's schedule section: an event or a reminder occurrence.
class _ScheduleRow {
  _ScheduleRow.event(ScheduleItem e)
    : time = e.startAt,
      title = e.title,
      reminderId = null;
  _ScheduleRow.reminder(Reminder r, this.time)
    : title = r.title,
      reminderId = r.id;

  final DateTime time;
  final String title;
  final String? reminderId;

  bool get isReminder => reminderId != null;
}

/// Collapsible "Today" panel shown above the chat on the Exa home. Hidden
/// entirely when nothing is happening today; its collapsed state persists.
class TodayPanel extends ConsumerStatefulWidget {
  const TodayPanel({
    super.key,
    required this.onOpenRoute,
    required this.onDigestEmails,
    this.onAnswer,
  });

  /// Opens an app route (e.g. /schedule, /tasks) when a section is tapped.
  final void Function(String route) onOpenRoute;

  /// Kicks off an email-digest turn in the chat.
  final VoidCallback onDigestEmails;

  /// Sends the user's answer to one of Exa's questions as a chat message,
  /// so acting on it happens in a turn with the user present.
  final void Function(String text)? onAnswer;

  @override
  ConsumerState<TodayPanel> createState() => _TodayPanelState();
}

class _TodayPanelState extends ConsumerState<TodayPanel> {
  static const _collapsedKey = 'today_panel_collapsed';
  bool _collapsed = false;
  bool _loadedPref = false;

  @override
  void initState() {
    super.initState();
    _loadCollapsed();
  }

  Future<void> _loadCollapsed() async {
    try {
      final raw = await ref
          .read(settingsRepositoryProvider)
          .getValue(_collapsedKey);
      if (mounted) {
        setState(() {
          _collapsed = raw == 'true';
          _loadedPref = true;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loadedPref = true);
    }
  }

  void _toggle() {
    setState(() => _collapsed = !_collapsed);
    // Persist best-effort; the panel still works if it doesn't stick.
    ref
        .read(settingsRepositoryProvider)
        .setValue(_collapsedKey, _collapsed ? 'true' : 'false')
        .ignore();
  }

  Future<void> _completeTask(String id) async {
    await ref.read(taskRepositoryProvider).complete(id);
    ref.invalidate(todayDashboardProvider);
  }

  Future<void> _cancelReminder(String id) async {
    final canceled = await ref.read(reminderRepositoryProvider).cancel(id);
    if (canceled != null) {
      await ref.read(notificationServiceProvider).cancelReminder(canceled);
    }
    ref.invalidate(todayDashboardProvider);
  }

  Future<void> _markEmailRead(String id) async {
    await ref.read(emailRepositoryProvider).markDigested(id);
    ref.invalidate(todayDashboardProvider);
  }

  Future<void> _dismissInsight(Insight insight) async {
    await ref.read(insightRepositoryProvider).dismiss(insight.id);
    // Dismissing the same kind again and again teaches Exa to stop.
    final kind = insight.signalKind;
    if (kind != null) {
      await ref.read(approvalExecutorProvider).learnFromDismissal(kind);
    }
    ref.invalidate(todayDashboardProvider);
  }

  Future<void> _answer(Insight insight, String option) async {
    await ref.read(insightRepositoryProvider).answer(insight.id, option);
    ref.invalidate(todayDashboardProvider);
    widget.onAnswer?.call('You asked: "${insight.title}" My answer: $option');
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(todayDashboardProvider);
    final data = async.value;
    // Render nothing until the pref is known and there's something to show, so
    // the panel never flashes in/out or pushes the empty-chat hero down.
    if (!_loadedPref || data == null || data.isEmpty) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 10, 12, 2),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            ExaColors.accentGlowStart.withValues(alpha: 0.14),
            ExaColors.surfaceHigh,
          ],
        ),
        borderRadius: BorderRadius.circular(ExaRadii.card),
        border: Border.all(color: ExaColors.outline),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(ExaRadii.card),
            onTap: _toggle,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
              child: Row(
                children: [
                  const Icon(
                    Icons.wb_sunny_outlined,
                    size: 18,
                    color: ExaColors.spark,
                  ),
                  const SizedBox(width: 8),
                  Text('Today', style: theme.textTheme.titleMedium),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _summary(data),
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: ExaColors.textSecondary,
                      ),
                    ),
                  ),
                  Icon(
                    _collapsed ? Icons.expand_more : Icons.expand_less,
                    color: ExaColors.textSecondary,
                  ),
                ],
              ),
            ),
          ),
          if (!_collapsed)
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(context).size.height * 0.42,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: _sections(theme, data),
                ),
              ),
            ),
        ],
      ),
    );
  }

  static String _summary(TodayDashboard d) {
    final parts = <String>[];
    if (d.waitingApprovals > 0) {
      parts.add('${d.waitingApprovals} to approve');
    }
    if (d.scheduleCount > 0) {
      parts.add('${d.scheduleCount} on schedule');
    }
    final due = d.overdue.length + d.dueToday.length;
    if (due > 0) parts.add('$due to do');
    if (d.undigestedEmails.isNotEmpty) {
      parts.add(
        '${d.undigestedEmails.length} new email'
        '${d.undigestedEmails.length == 1 ? '' : 's'}',
      );
    }
    return parts.join(' · ');
  }

  List<Widget> _sections(ThemeData theme, TodayDashboard d) {
    final rows = <_ScheduleRow>[
      for (final e in d.events) _ScheduleRow.event(e),
      for (final hit in d.reminders) _ScheduleRow.reminder(hit.key, hit.value),
    ]..sort((a, b) => a.time.compareTo(b.time));

    final otherWaiting = d.waitingApprovals - d.proposedRecordingTasks.length;
    return [
      if (d.proposedRecordingTasks.isNotEmpty) ...[
        _SectionLabel(
          'Action items',
          trailing: TextButton(
            onPressed: () => widget.onOpenRoute('/settings/pending'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            child: const Text('Review'),
          ),
          onTap: () => widget.onOpenRoute('/settings/pending'),
        ),
        for (final approval in d.proposedRecordingTasks.take(5))
          _PanelRow(
            icon: Icons.assignment_outlined,
            title: approval.title,
            subtitle: approval.reason,
            trailing: const Icon(
              Icons.chevron_right,
              size: 20,
              color: ExaColors.textSecondary,
            ),
            onTap: () => widget.onOpenRoute('/settings/pending'),
          ),
      ],
      if (otherWaiting > 0)
        _PanelRow(
          icon: Icons.verified_user_outlined,
          title: otherWaiting == 1
              ? '1 action waiting for your approval'
              : '$otherWaiting actions waiting for your approval',
          trailing: const Icon(
            Icons.chevron_right,
            size: 20,
            color: ExaColors.textSecondary,
          ),
          onTap: () => widget.onOpenRoute('/settings/pending'),
        ),
      if (d.insights.isNotEmpty)
        _SectionLabel('Exa suggests', color: ExaColors.spark),
      for (final insight in d.insights) _insightRow(theme, insight),
      if (rows.isNotEmpty)
        _SectionLabel('Schedule', onTap: () => widget.onOpenRoute('/schedule')),
      for (final row in rows)
        _PanelRow(
          leadingTime: DateFormat('HH:mm').format(row.time),
          icon: row.isReminder ? Icons.alarm : Icons.event_outlined,
          title: row.title,
          trailing: row.isReminder
              ? _RowIconButton(
                  icon: Icons.close,
                  tooltip: 'Cancel reminder',
                  onTap: () => _cancelReminder(row.reminderId!),
                )
              : null,
          onTap: () => widget.onOpenRoute('/schedule'),
        ),
      if (d.overdue.isNotEmpty)
        _SectionLabel(
          'Overdue',
          color: ExaColors.error,
          onTap: () => widget.onOpenRoute('/tasks'),
        ),
      for (final task in d.overdue) _taskRow(task, overdue: true),
      if (d.dueToday.isNotEmpty)
        _SectionLabel('Due today', onTap: () => widget.onOpenRoute('/tasks')),
      for (final task in d.dueToday) _taskRow(task, overdue: false),
      if (d.undigestedEmails.isNotEmpty) ...[
        _SectionLabel(
          'New emails',
          trailing: TextButton(
            onPressed: widget.onDigestEmails,
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            child: const Text('Digest'),
          ),
          onTap: () => widget.onOpenRoute('/settings/emails'),
        ),
        for (final email in d.undigestedEmails.take(5))
          _PanelRow(
            icon: Icons.mail_outline,
            title: email.subject,
            subtitle: email.sender,
            trailing: _RowIconButton(
              icon: Icons.mark_email_read_outlined,
              tooltip: 'Mark read',
              onTap: () => _markEmailRead(email.id),
            ),
            onTap: () => widget.onOpenRoute('/settings/emails'),
          ),
      ],
    ];
  }

  Widget _insightRow(ThemeData theme, Insight insight) {
    final icon = switch (insight.kind) {
      Insight.kindQuestion => Icons.help_outline,
      Insight.kindSuggestion => Icons.lightbulb_outline,
      _ => Icons.auto_awesome_outlined,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _PanelRow(
          icon: icon,
          title: insight.title,
          subtitle: insight.body,
          subtitleColor: insight.priority == 'high' ? ExaColors.warning : null,
          trailing: _RowIconButton(
            icon: Icons.close,
            tooltip: 'Dismiss',
            onTap: () => _dismissInsight(insight),
          ),
          onTap: () => _showInsight(theme, insight),
        ),
        if (insight.isQuestion && insight.options.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 28, bottom: 4),
            child: Wrap(
              spacing: 6,
              children: [
                for (final option in insight.options)
                  ActionChip(
                    label: Text(option),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _answer(insight, option),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  void _showInsight(ThemeData theme, Insight insight) {
    ref.read(insightRepositoryProvider).markSeen([insight.id]).ignore();
    showModalBottomSheet<void>(
      context: context,
      builder: (context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(insight.title, style: theme.textTheme.titleMedium),
            if (insight.body != null) ...[
              const SizedBox(height: 8),
              Text(insight.body!),
            ],
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () {
                    Navigator.pop(context);
                    _dismissInsight(insight);
                  },
                  child: const Text('Dismiss'),
                ),
                if (widget.onAnswer != null)
                  FilledButton(
                    onPressed: () {
                      Navigator.pop(context);
                      widget.onAnswer!(
                        'About what you noticed: "${insight.title}" - '
                        'what do you suggest?',
                      );
                    },
                    child: const Text('Ask Exa'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _taskRow(TaskItem task, {required bool overdue}) => _PanelRow(
    icon: Icons.radio_button_unchecked,
    title: task.title,
    subtitle: task.dueAt == null
        ? null
        : DateFormat('MMM d, HH:mm').format(task.dueAt!),
    subtitleColor: overdue ? ExaColors.error : null,
    trailing: _RowIconButton(
      icon: Icons.check_circle_outline,
      tooltip: 'Complete',
      onTap: () => _completeTask(task.id),
    ),
    onTap: () => widget.onOpenRoute('/tasks'),
  );
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.label, {this.color, this.trailing, this.onTap});

  final String label;
  final Color? color;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(2, 10, 0, 4),
        child: Row(
          children: [
            Text(
              label.toUpperCase(),
              style: theme.textTheme.labelSmall?.copyWith(
                color: color ?? ExaColors.textTertiary,
                letterSpacing: 0.6,
              ),
            ),
            const Spacer(),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

class _PanelRow extends StatelessWidget {
  const _PanelRow({
    this.leadingTime,
    required this.icon,
    required this.title,
    this.subtitle,
    this.subtitleColor,
    this.trailing,
    this.onTap,
  });

  final String? leadingTime;
  final IconData icon;
  final String title;
  final String? subtitle;
  final Color? subtitleColor;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(ExaRadii.field),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
        child: Row(
          children: [
            if (leadingTime != null) ...[
              SizedBox(
                width: 42,
                child: Text(
                  leadingTime!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: ExaColors.textSecondary,
                  ),
                ),
              ),
            ] else ...[
              Icon(icon, size: 16, color: ExaColors.textSecondary),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty)
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: subtitleColor ?? ExaColors.textSecondary,
                      ),
                    ),
                ],
              ),
            ),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

class _RowIconButton extends StatelessWidget {
  const _RowIconButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      icon: Icon(icon, size: 20),
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(),
      padding: const EdgeInsets.all(6),
      color: ExaColors.textSecondary,
      onPressed: onTap,
    );
  }
}
