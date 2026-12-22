import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../agent/services/tool_labels.dart';
import '../../data/models/approval.dart';

import '../../data/repositories/pending_calendar_repository.dart';
import '../../shared/providers.dart';
import '../../shared/theme/exa_theme.dart';
import '../../shared/widgets/exa_empty_state.dart';

final pendingApprovalsProvider =
    FutureProvider.autoDispose<List<PendingCalendarEvent>>(
      (ref) => ref.watch(pendingCalendarRepositoryProvider).recent(),
    );

/// Everything Exa wants to do and is waiting on a yes for.
final waitingApprovalsProvider = FutureProvider.autoDispose<List<Approval>>((
  ref,
) async {
  final approvals = ref.watch(approvalRepositoryProvider);
  // Out-of-date plans should not sit in the queue looking current.
  await approvals.expireDue();
  return approvals.listWaiting();
});

final decidedApprovalsProvider = FutureProvider.autoDispose<List<Approval>>(
  (ref) => ref.watch(approvalRepositoryProvider).listDecided(limit: 15),
);

/// The badge count: Exa's proposals plus phone-calendar writes.
final pendingApprovalCountProvider = FutureProvider.autoDispose<int>(
  (ref) async =>
      await ref.watch(pendingCalendarRepositoryProvider).pendingCount() +
      await ref.watch(approvalRepositoryProvider).waitingCount(),
);

void _refreshApprovals(WidgetRef ref) => ref
  ..invalidate(pendingApprovalsProvider)
  ..invalidate(waitingApprovalsProvider)
  ..invalidate(decidedApprovalsProvider)
  ..invalidate(pendingApprovalCountProvider);

/// The review queue: every action Exa wants to take, waiting for a yes.
///
/// Exa thinks in the background, where nobody can confirm anything, so it
/// never acts on its own judgement there - it proposes, and the proposals
/// land here. Approving runs them as if typed in chat, with every check
/// that applies there.
class PendingApprovalsScreen extends ConsumerStatefulWidget {
  const PendingApprovalsScreen({super.key});

  @override
  ConsumerState<PendingApprovalsScreen> createState() =>
      _PendingApprovalsScreenState();
}

class _PendingApprovalsScreenState
    extends ConsumerState<PendingApprovalsScreen> {
  var _thinking = false;

  Future<void> _thinkNow() async {
    setState(() => _thinking = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final result = await ref.read(brainPassProvider).run(force: true);
      final found = result.insightsAdded + result.approvalsAdded;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            !result.ran
                ? switch (result.skippedBecause) {
                    'scheduled_run' || 'job_due' =>
                      'A scheduled job is running. Exa will think after it.',
                    'locked' => 'Exa is already thinking.',
                    _ => 'Exa is busy right now. Try again in a moment.',
                  }
                : found == 0
                ? 'Nothing new worth raising.'
                : 'Exa added $found new item${found == 1 ? '' : 's'}.',
          ),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Could not think: $e')));
    } finally {
      if (mounted) setState(() => _thinking = false);
      _refreshApprovals(ref);
    }
  }

  @override
  Widget build(BuildContext context) {
    final calendarAsync = ref.watch(pendingApprovalsProvider);
    final waitingAsync = ref.watch(waitingApprovalsProvider);
    final decided = ref.watch(decidedApprovalsProvider).value ?? const [];

    return Scaffold(
      appBar: AppBar(
        title: const Text('Approvals'),
        actions: [
          _thinking
              ? const Padding(
                  padding: EdgeInsets.all(16),
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : IconButton(
                  tooltip: 'Think now',
                  icon: const Icon(Icons.auto_awesome_outlined),
                  onPressed: _thinkNow,
                ),
        ],
      ),
      body: waitingAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text('Error: $error')),
        data: (waiting) {
          final calendar = calendarAsync.value ?? const [];
          if (waiting.isEmpty && calendar.isEmpty && decided.isEmpty) {
            return ExaEmptyState(
              icon: Icons.verified_user_outlined,
              title: 'Nothing waiting',
              message:
                  'When Exa wants to do something - plan your day, follow '
                  'up on an overdue task, act on a change in a connected '
                  'system - it waits here for your approval. It never acts '
                  'on its own judgement while you are not looking.',
              actionLabel: 'Think now',
              onAction: _thinking ? null : _thinkNow,
            );
          }
          return RefreshIndicator(
            onRefresh: () async => _refreshApprovals(ref),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
              children: [
                if (waiting.isEmpty &&
                    !calendar.any((c) => c.status == 'Pending'))
                  const Padding(
                    padding: EdgeInsets.fromLTRB(4, 8, 4, 16),
                    child: Text('Nothing is waiting for you.'),
                  ),
                for (final item in waiting) _ProposalCard(approval: item),
                for (final item in calendar) _ApprovalCard(item: item),
                if (decided.isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 16, 4, 6),
                    child: Text(
                      'Recently decided',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  for (final item in decided) _DecidedTile(approval: item),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

class _ProposalCard extends ConsumerStatefulWidget {
  const _ProposalCard({required this.approval});

  final Approval approval;

  @override
  ConsumerState<_ProposalCard> createState() => _ProposalCardState();
}

class _ProposalCardState extends ConsumerState<_ProposalCard> {
  var _busy = false;

  Approval get approval => widget.approval;

  IconData get _icon => switch (approval.source) {
    Approval.sourceRecording => Icons.assignment_outlined,
    Approval.sourcePlanner => Icons.view_day_outlined,
    Approval.sourceWatchSetup => Icons.visibility_outlined,
    _ => Icons.auto_awesome_outlined,
  };

  Future<bool> _confirm(String title, String message, String yes) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(yes),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _approve() async {
    final messenger = ScaffoldMessenger.of(context);
    final executor = ref.read(approvalExecutorProvider);
    // Built from what a customer or a sender wrote: always asked once more,
    // whatever the autonomy setting.
    if (approval.externalContent &&
        !await _confirm(
          'Based on outside content',
          'This was suggested from information written by someone outside '
              'the app (an email, or a record in a system you have not '
              'marked trusted). Check the details before going ahead.',
          'Do it',
        )) {
      return;
    }
    if (approval.status == Approval.statusStale &&
        !await _confirm(
          'This may not be needed',
          'What this was suggested for has changed since (for example the '
              'task was done). Do it anyway?',
          'Do it anyway',
        )) {
      return;
    }
    setState(() => _busy = true);
    final outcome = await executor.approve(approval.id);
    if (mounted) setState(() => _busy = false);
    messenger.showSnackBar(SnackBar(content: Text(outcome.message ?? 'Done.')));
    _refreshApprovals(ref);
  }

  Future<void> _dismiss() async {
    final controller = TextEditingController();
    final go = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Dismiss'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(
            labelText: 'Why not? (optional)',
            helperText: 'Exa learns from what you turn down.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Dismiss'),
          ),
        ],
      ),
    );
    if (go != true) return;
    final reason = controller.text.trim();
    await ref
        .read(approvalExecutorProvider)
        .dismiss(approval.id, reason: reason.isEmpty ? null : reason);
    _refreshApprovals(ref);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: ExaColors.textSecondary,
    );
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(_icon, size: 18, color: ExaColors.spark),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    approval.title,
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                if (approval.status == Approval.statusStale)
                  const _StatusChip(status: 'May not be needed'),
              ],
            ),
            if (approval.reason?.isNotEmpty == true) ...[
              const SizedBox(height: 6),
              Text(approval.reason!, style: muted),
            ],
            if (approval.externalContent) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  const Icon(
                    Icons.info_outline,
                    size: 16,
                    color: ExaColors.warning,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Based on content from outside the app',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: ExaColors.warning,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            Theme(
              data: theme.copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 8),
                title: Text(
                  approval.actions.length == 1
                      ? 'What it will do'
                      : 'What it will do (${approval.actions.length} steps)',
                  style: theme.textTheme.labelLarge,
                ),
                children: [
                  for (final action in approval.actions)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            action.label ?? ToolLabels.describe(action.tool),
                          ),
                          Text(
                            '${action.tool} ${jsonEncode(action.input)}',
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontFamily: 'monospace',
                              color: ExaColors.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (approval.isPlan)
                  TextButton(
                    onPressed: () => context.go('/plan'),
                    child: const Text('Open board'),
                  ),
                const Spacer(),
                TextButton(
                  onPressed: _busy ? null : _dismiss,
                  child: const Text('Dismiss'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  icon: _busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.check, size: 18),
                  label: const Text('Approve'),
                  onPressed: _busy ? null : _approve,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DecidedTile extends StatelessWidget {
  const _DecidedTile({required this.approval});

  final Approval approval;

  @override
  Widget build(BuildContext context) {
    final label = switch (approval.status) {
      Approval.statusDone => 'Done',
      Approval.statusFailed => 'Failed',
      Approval.statusDismissed => 'Dismissed',
      Approval.statusExpired => 'Expired',
      _ => approval.status,
    };
    final when = approval.decidedAt == null
        ? ''
        : DateFormat('EEE d MMM, HH:mm').format(approval.decidedAt!);
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      title: Text(approval.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          when,
          if (approval.errorMessage != null) approval.errorMessage!,
          if (approval.dismissReason != null) '"${approval.dismissReason}"',
        ].where((s) => s.isNotEmpty).join(' · '),
      ),
      trailing: _StatusChip(status: label),
    );
  }
}

class _ApprovalCard extends ConsumerWidget {
  const _ApprovalCard({required this.item});

  final PendingCalendarEvent item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final pending = item.status == 'Pending';
    final when = DateFormat('EEE, MMM d · HH:mm').format(item.startAt);

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.event_outlined,
                  size: 18,
                  color: ExaColors.spark,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(item.title, style: theme.textTheme.titleMedium),
                ),
                if (!pending) _StatusChip(status: item.status),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Add to phone calendar · $when',
              style: theme.textTheme.bodySmall?.copyWith(
                color: ExaColors.textSecondary,
              ),
            ),
            if (item.location?.isNotEmpty == true)
              Text(
                item.location!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: ExaColors.textSecondary,
                ),
              ),
            if (item.description?.isNotEmpty == true) ...[
              const SizedBox(height: 6),
              Text(
                item.description!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ],
            if (item.errorMessage != null) ...[
              const SizedBox(height: 6),
              Text(
                item.errorMessage!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: ExaColors.error,
                ),
              ),
            ],
            if (pending) ...[
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => _reject(context, ref),
                    child: const Text('Reject'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    icon: const Icon(Icons.event_available, size: 18),
                    label: const Text('Add to calendar'),
                    onPressed: () => _approve(context, ref),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _approve(BuildContext context, WidgetRef ref) async {
    final messenger = ScaffoldMessenger.of(context);
    final repo = ref.read(pendingCalendarRepositoryProvider);
    try {
      final eventId = await ref
          .read(deviceCalendarServiceProvider)
          .createEvent(
            title: item.title,
            startAt: item.startAt,
            endAt: item.endAt,
            location: item.location,
            description: item.description,
          );
      await repo.markApproved(item.id, externalEventId: eventId);
      await ref
          .read(auditRepositoryProvider)
          .log(
            'user',
            'calendar_event_approved',
            detail: {'title': item.title},
          );
      messenger.showSnackBar(
        const SnackBar(content: Text('Added to your phone calendar.')),
      );
    } catch (e) {
      await repo.markFailed(item.id, '$e');
      messenger.showSnackBar(SnackBar(content: Text('Could not add it: $e')));
    }
    _refreshApprovals(ref);
  }

  Future<void> _reject(BuildContext context, WidgetRef ref) async {
    await ref.read(pendingCalendarRepositoryProvider).markRejected(item.id);
    await ref
        .read(auditRepositoryProvider)
        .log('user', 'calendar_event_rejected', detail: {'title': item.title});
    _refreshApprovals(ref);
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.status});

  final String status;

  @override
  Widget build(BuildContext context) {
    final color = switch (status) {
      'Approved' || 'Done' => ExaColors.success,
      'Failed' => ExaColors.error,
      'May not be needed' => ExaColors.warning,
      _ => ExaColors.textTertiary,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        status,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color),
      ),
    );
  }
}
