import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../agent/skills/models/workflow_skill.dart';
import '../../agent/skills/workflow_skill_repository.dart';
import '../../agent/tools/workflow_tools.dart';
import '../../data/models/scheduled_job.dart';
import '../../shared/providers.dart';
import '../../shared/theme/exa_theme.dart';
import '../../shared/widgets/exa_empty_state.dart';
import 'jobs_screen.dart';

final _workflowsProvider =
    FutureProvider.autoDispose<List<WorkflowSkill>>((ref) async {
  final latest = await WorkflowTools.latestVersions(
      WorkflowSkillRepository(ref.watch(appDatabaseProvider)));
  // A removed workflow of the user's is one with every version switched
  // off; built-in ones stay listed so they can be switched back on.
  return [
    for (final skill in latest)
      if (skill.isSystemSkill || skill.isEnabled) skill,
  ];
});

/// The workflow jobs, by the workflow they run - so each workflow can say
/// when it is scheduled.
final _workflowJobsProvider =
    FutureProvider.autoDispose<Map<String, List<ScheduledJob>>>((ref) async {
  final byWorkflow = <String, List<ScheduledJob>>{};
  for (final job in await ref.watch(jobRepositoryProvider).listAll()) {
    final name = job.workflowName;
    if (name != null) byWorkflow.putIfAbsent(name, () => []).add(job);
  }
  return byWorkflow;
});

/// Settings > Workflows: the procedures Exa runs by name - the user's own
/// (made by asking Exa: "make a workflow that ...") and the built-in ones.
class WorkflowsScreen extends ConsumerWidget {
  const WorkflowsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final workflowsAsync = ref.watch(_workflowsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Workflows')),
      body: workflowsAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text('Error: $error')),
        data: (workflows) {
          final mine = workflows.where((w) => !w.isSystemSkill).toList();
          final builtIn = workflows.where((w) => w.isSystemSkill).toList();
          return ListView(
            padding: const EdgeInsets.only(bottom: 32),
            children: [
              if (mine.isEmpty)
                const SizedBox(
                  height: 320,
                  child: ExaEmptyState(
                    icon: Icons.account_tree_outlined,
                    title: 'No workflows of your own yet',
                    message: 'Ask Exa to remember a procedure: "Make a '
                        'workflow called chase overdue invoices that finds '
                        'ERP invoices more than 30 days overdue and sends '
                        'each customer a reminder." Then say "run chase '
                        'overdue invoices", or ask Exa to run it every '
                        'Monday.',
                  ),
                )
              else ...[
                const _Header('Your workflows'),
                for (final workflow in mine) _WorkflowCard(workflow: workflow),
              ],
              if (builtIn.isNotEmpty) ...[
                const _Header('Built in'),
                for (final workflow in builtIn)
                  _WorkflowCard(workflow: workflow),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Text(text, style: Theme.of(context).textTheme.titleSmall),
      );
}

class _WorkflowCard extends ConsumerWidget {
  const _WorkflowCard({required this.workflow});

  final WorkflowSkill workflow;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repository = WorkflowSkillRepository(ref.read(appDatabaseProvider));
    final spoken = workflow.name.replaceAll('_', ' ');
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: ExpansionTile(
        title: Text(spoken),
        subtitle: Text(
          '${workflow.description}\n'
          'v${workflow.version} · ${workflow.mode.wireName}'
          '${workflow.isEnabled ? '' : ' · off'}',
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
        ),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Say "run $spoken"'
              '${workflow.triggerExamples.isEmpty ? '' : ', or: '
                  '${workflow.triggerExamples.map((t) => '"$t"').join(', ')}'}',
              style: const TextStyle(color: ExaColors.textSecondary)),
          const SizedBox(height: 8),
          for (final (index, step) in workflow.steps.indexed)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                '${index + 1}. ${step.name}'
                '${_target(step)}'
                '${step.forEachPath == null ? '' : ' (for each item)'}'
                '${step.condition == null ? '' : ' - when ${step.condition}'}',
              ),
            ),
          const SizedBox(height: 8),
          for (final job in ref.watch(_workflowJobsProvider).valueOrNull?[
                  workflow.name] ??
              const <ScheduledJob>[])
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Icon(Icons.schedule,
                      size: 16,
                      color: job.status == 'Active'
                          ? ExaColors.accent
                          : ExaColors.textTertiary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text('${_when(job)} - "${job.name}"'
                        '${job.status == 'Active' ? '' : ' (${job.status.toLowerCase()})'}'),
                  ),
                ],
              ),
            ),
          Row(
            children: [
              if (workflow.isEnabled)
                TextButton.icon(
                  icon: const Icon(Icons.more_time),
                  label: const Text('Schedule'),
                  onPressed: () async {
                    await JobsScreen.showJobSheet(context, ref,
                        workflowName: workflow.name);
                    ref.invalidate(_workflowJobsProvider);
                  },
                ),
              if (workflow.isSystemSkill)
                Expanded(
                  child: SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('On'),
                    value: workflow.isEnabled,
                    onChanged: (value) async {
                      if (value) {
                        await repository.setEnabled(workflow.id, true);
                      } else {
                        await _disableAllVersions(repository);
                      }
                      ref.invalidate(_workflowsProvider);
                    },
                  ),
                )
              else ...[
                const Spacer(),
                TextButton.icon(
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Remove'),
                  onPressed: () => _remove(context, ref, repository),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  static String _when(ScheduledJob job) {
    final rule = job.scheduleRule;
    const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return switch (rule['type']) {
      'weekly' => 'Every ${days[(((rule['weekday'] as int?) ?? 1) - 1).clamp(0, 6)]} '
          'at ${rule['time'] ?? '?'}',
      'interval' => 'Every ${rule['minutes'] ?? '?'} min',
      _ => 'Daily at ${rule['time'] ?? '?'}',
    };
  }

  static String _target(SkillStep step) {
    final connection = step.argumentTemplate['connection'];
    final operation = step.argumentTemplate['operation'];
    return connection is String && operation is String
        ? ' [$connection: ${operation.replaceAll('_', ' ')}]'
        : '';
  }

  /// Every version, or switching off the newest would bring an older one
  /// back: the matcher runs the newest *enabled* version.
  Future<void> _disableAllVersions(WorkflowSkillRepository repository) async {
    for (final version in await repository.listAllVersions()) {
      if (version.name == workflow.name && version.isEnabled) {
        await repository.setEnabled(version.id, false);
      }
    }
  }

  Future<void> _remove(BuildContext context, WidgetRef ref,
      WorkflowSkillRepository repository) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Remove "${workflow.name.replaceAll('_', ' ')}"?'),
        content: const Text('Its phrases will no longer start it. Scheduled '
            'jobs that run it will report that it is gone.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Remove')),
        ],
      ),
    );
    if (confirmed != true) return;
    await _disableAllVersions(repository);
    await ref.read(auditRepositoryProvider).log('user', 'workflow_removed',
        detail: {'workflow': workflow.name});
    ref.invalidate(_workflowsProvider);
  }
}
