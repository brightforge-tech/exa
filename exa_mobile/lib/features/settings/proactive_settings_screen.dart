import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../agent/brain/brain_settings.dart';
import '../../shared/providers.dart';
import '../../shared/theme/exa_theme.dart';

final _brainSettingsProvider = FutureProvider.autoDispose<
    ({BrainSettings settings, Map<String, DateTime> muted, DateTime? lastPass})>(
  (ref) async {
    final repo = ref.watch(settingsRepositoryProvider);
    return (
      settings: await BrainSettings.load(repo),
      muted: await BrainSettings.mutedKinds(repo),
      lastPass: DateTime.tryParse(
          await repo.getValue(BrainSettings.keyLastPass) ?? ''),
    );
  },
);

/// Settings > Proactive Exa: whether Exa thinks on its own, what it plans,
/// and what it has learned not to bring up.
class ProactiveSettingsScreen extends ConsumerWidget {
  const ProactiveSettingsScreen({super.key});

  static const _kindNames = {
    'task_overdue': 'Overdue tasks',
    'task_due_soon': 'Tasks due soon with no time set aside',
    'task_stale': 'Tasks that have not moved',
    'day_overloaded': 'Overbooked days',
    'event_conflict': 'Calendar clashes',
    'watch_change': 'Changes in connected systems',
    'watch_started': 'New watches starting',
    'watch_failing': 'Watches that cannot check',
    'day_plan': 'Daily plans',
    'week_plan': 'Weekly plans',
    'watch_setup': 'Suggested watches',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(_brainSettingsProvider);
    final repo = ref.read(settingsRepositoryProvider);
    final theme = Theme.of(context);

    Future<void> setFlag(String key, bool value) async {
      await BrainSettings.setFlag(repo, key, value);
      ref.invalidate(_brainSettingsProvider);
    }

    return Scaffold(
      appBar: AppBar(title: const Text('Proactive Exa')),
      body: async.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text('Error: $error')),
        data: (data) {
          final s = data.settings;
          return ListView(
            padding: const EdgeInsets.only(bottom: 32),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text(
                  'While you are not using it - no scheduled job running, no '
                  'conversation in the last few minutes - Exa looks over '
                  'your tasks, calendar and connected systems, and raises '
                  'what matters. Anything it wants to do waits in Approvals '
                  'for your yes; it never acts on its own judgement.',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: ExaColors.textSecondary),
                ),
              ),
              SwitchListTile(
                title: const Text('Think while idle'),
                subtitle: Text(data.lastPass == null
                    ? 'Has not run yet'
                    : 'Last looked ${DateFormat('EEE HH:mm').format(data.lastPass!)}'),
                value: s.enabled,
                onChanged: (v) => setFlag(BrainSettings.keyEnabled, v),
              ),
              SwitchListTile(
                title: const Text('Plan my day'),
                subtitle: const Text(
                    'A plan for today each morning, and for tomorrow each '
                    'evening, from your open tasks and calendar'),
                value: s.planDay,
                onChanged: s.enabled
                    ? (v) => setFlag(BrainSettings.keyPlanDay, v)
                    : null,
              ),
              SwitchListTile(
                title: const Text('Plan my week'),
                subtitle: const Text(
                    'On Sunday afternoon, a plan for Monday to Friday'),
                value: s.planWeek,
                onChanged: s.enabled
                    ? (v) => setFlag(BrainSettings.keyPlanWeek, v)
                    : null,
              ),
              SwitchListTile(
                title: const Text('Notify me about approvals'),
                subtitle: const Text(
                    'One notification when new actions are waiting, a few '
                    'times a day at most. Quiet hours apply.'),
                value: s.notify,
                onChanged: (v) => setFlag(BrainSettings.keyNotify, v),
              ),
              ListTile(
                title: const Text('Working hours'),
                subtitle: Text('${BrainSettings.formatHm(s.workStartMinute)}'
                    ' - ${BrainSettings.formatHm(s.workEndMinute)}  ·  plans '
                    'stay inside these'),
                trailing: const Icon(Icons.schedule),
                onTap: () async {
                  final start = await showTimePicker(
                    context: context,
                    helpText: 'Working day starts',
                    initialTime: TimeOfDay(
                        hour: s.workStartMinute ~/ 60,
                        minute: s.workStartMinute % 60),
                  );
                  if (start == null || !context.mounted) return;
                  final end = await showTimePicker(
                    context: context,
                    helpText: 'Working day ends',
                    initialTime: TimeOfDay(
                        hour: s.workEndMinute ~/ 60,
                        minute: s.workEndMinute % 60),
                  );
                  if (end == null) return;
                  await BrainSettings.setWorkHours(repo,
                      start.hour * 60 + start.minute, end.hour * 60 + end.minute);
                  ref.invalidate(_brainSettingsProvider);
                },
              ),
              ListTile(
                title: const Text('Quiet time before thinking'),
                subtitle: Text('Waits ${s.idleMinutes} min after your last '
                    'message, so it never competes with a conversation'),
                trailing: DropdownButton<int>(
                  value: const [2, 5, 10, 15, 30].contains(s.idleMinutes)
                      ? s.idleMinutes
                      : 5,
                  items: [
                    for (final m in const [2, 5, 10, 15, 30])
                      DropdownMenuItem(value: m, child: Text('$m min')),
                  ],
                  onChanged: (m) async {
                    if (m == null) return;
                    await repo.setValue(BrainSettings.keyIdleMinutes, '$m');
                    ref.invalidate(_brainSettingsProvider);
                  },
                ),
              ),
              ListTile(
                leading: const Icon(Icons.verified_user_outlined),
                title: const Text('Open Approvals'),
                onTap: () => context.go('/settings/pending'),
              ),
              if (data.muted.isNotEmpty) ...[
                const Divider(),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Text('Learned to stop raising',
                      style: theme.textTheme.titleSmall),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                  child: Text(
                    'You dismissed these several times, so Exa stopped '
                    'bringing them up for a while.',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: ExaColors.textSecondary),
                  ),
                ),
                for (final entry in data.muted.entries)
                  ListTile(
                    title: Text(_kindNames[entry.key] ?? entry.key),
                    subtitle: Text('Until '
                        '${DateFormat('EEE d MMM').format(entry.value)}'),
                    trailing: TextButton(
                      onPressed: () async {
                        await BrainSettings.unmute(repo, entry.key);
                        ref.invalidate(_brainSettingsProvider);
                      },
                      child: const Text('Bring back'),
                    ),
                  ),
              ],
            ],
          );
        },
      ),
    );
  }
}
