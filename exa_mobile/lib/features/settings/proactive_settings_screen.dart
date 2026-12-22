import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../agent/brain/brain_settings.dart';
import '../../agent/brain/fast_decisions.dart';
import '../../agent/orchestrator/fast_router.dart';
import '../../data/repositories/system_one_decision_repository.dart';
import '../../services/ai_client/system_one_client.dart';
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

final _fastDecisionsProvider = FutureProvider.autoDispose<
    ({
      String? url,
      bool hasKey,
      String mode,
      bool routing,
      Map<String, ({int total, int applied})> week,
      ({int total, int compared, int agreed, int applied}) routes,
    })>((ref) async {
  final repo = ref.watch(settingsRepositoryProvider);
  final key = await repo.getSystemOneApiKey();
  final log = SystemOneDecisionRepository(ref.watch(appDatabaseProvider));
  final since = DateTime.now().subtract(const Duration(days: 7));
  final routes = await log.list(purpose: FastDecisions.purposeRoute, limit: 1000);
  return (
    url: await repo.getSystemOneBaseUrl(),
    hasKey: key != null && key.isNotEmpty,
    mode: await repo.getValue(FastDecisions.keyMode) ?? FastDecisions.modeObserve,
    routing: await repo.getValue(FastRouter.keyEnabled) != 'off',
    week: await log.countsSince(since),
    routes: FastRouter.summarize(routes.where(
        (r) => r.createdAt == null || !r.createdAt!.isBefore(since))),
  );
});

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
    'task_duplicate': 'Likely duplicate tasks',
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
              const Divider(),
              const _FastDecisionsSection(),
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

/// The fast decision model (System One): where it is, and whether its
/// decisions may set things aside or are only observed.
class _FastDecisionsSection extends ConsumerWidget {
  const _FastDecisionsSection();

  static const _purposeNames = {
    FastDecisions.purposeNoise: 'connected-system changes checked for noise',
    FastDecisions.purposeAttention: 'task facts checked for urgency',
    FastDecisions.purposeDuplicate: 'new tasks checked for duplicates',
    FastDecisions.purposeQuestion: 'answers guessed (never used)',
    FastDecisions.purposeTaskKind: 'scheduled tasks sorted by when to tell you',
    FastDecisions.purposeTaskResult: 'scheduled results checked for news',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final async = ref.watch(_fastDecisionsProvider);
    final repo = ref.read(settingsRepositoryProvider);
    return async.when(
      loading: () => const SizedBox.shrink(),
      error: (error, _) => ListTile(title: Text('Fast decisions: $error')),
      data: (d) {
        final configured = d.url != null && d.url!.isNotEmpty;
        final counts = [
          for (final e in d.week.entries)
            if (e.key != FastDecisions.purposeRoute)
            '${e.value.total} ${_purposeNames[e.key] ?? e.key}'
                '${e.value.applied > 0 ? ' (${e.value.applied} acted on)' : ''}',
        ];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Text('Fast decisions', style: theme.textTheme.titleSmall),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text(
                'A small decision model (System One - d1 or Kev on your PC, or '
                'Jev) answers yes/no questions in under a second with how '
                'sure it is: is a change in a connected system just noise, '
                'does a task fact need raising today, is a new task one you '
                'already have, which of its tools a chat request needs. '
                'Without one, Exa decides as before.',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: ExaColors.textSecondary),
              ),
            ),
            ListTile(
              title: const Text('Decision model'),
              subtitle: Text(configured
                  ? '${d.url}${d.hasKey ? '' : '  ·  no key'}'
                  : 'Not set up'),
              trailing: const Icon(Icons.edit_outlined),
              onTap: () async {
                final changed = await showDialog<bool>(
                  context: context,
                  builder: (_) => _FastDecisionsDialog(
                      initialUrl: d.url ?? '', hasKey: d.hasKey),
                );
                if (changed == true) ref.invalidate(_fastDecisionsProvider);
              },
            ),
            if (configured)
              SwitchListTile(
                title: const Text('Let it set things aside'),
                subtitle: const Text(
                    'Off: it only flags likely duplicates, and its other '
                    'decisions are recorded to check against what you do. '
                    'On: what it judges noise or not urgent is not raised. '
                    'Overdue work and clashes are always raised.'),
                value: d.mode == FastDecisions.modeAct,
                onChanged: (v) async {
                  await repo.setValue(FastDecisions.keyMode,
                      v ? FastDecisions.modeAct : FastDecisions.modeObserve);
                  ref.invalidate(_fastDecisionsProvider);
                },
              ),
            if (configured)
              SwitchListTile(
                title: const Text('Help route chat requests'),
                subtitle: const Text(
                    'Beside the main model, it picks the group of tools a '
                    'message needs. When it is sure, it adds a group the main '
                    'model missed, or steps in if that model fails to answer. '
                    'It never takes a group away.'),
                value: d.routing,
                onChanged: (v) async {
                  await repo.setValue(FastRouter.keyEnabled, v ? 'on' : 'off');
                  ref.invalidate(_fastDecisionsProvider);
                },
              ),
            if (configured && d.routes.total > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                child: Text(
                    'Routing, last 7 days: ${d.routes.total} '
                    '${d.routes.total == 1 ? 'message' : 'messages'}; '
                    'agreed with the main model on ${d.routes.agreed} of '
                    '${d.routes.compared}; changed the tools '
                    '${d.routes.applied} ${d.routes.applied == 1 ? 'time' : 'times'}.',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: ExaColors.textSecondary)),
              ),
            if (configured && counts.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text('Last 7 days: ${counts.join('; ')}.',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: ExaColors.textSecondary)),
              ),
          ],
        );
      },
    );
  }
}

class _FastDecisionsDialog extends ConsumerStatefulWidget {
  const _FastDecisionsDialog({required this.initialUrl, required this.hasKey});

  final String initialUrl;
  final bool hasKey;

  @override
  ConsumerState<_FastDecisionsDialog> createState() =>
      _FastDecisionsDialogState();
}

class _FastDecisionsDialogState extends ConsumerState<_FastDecisionsDialog> {
  late final _url = TextEditingController(text: widget.initialUrl);
  final _key = TextEditingController();
  String? _status;
  bool _testing = false;

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    super.dispose();
  }

  /// The key typed now, or the stored one when the field was left empty.
  Future<String?> _effectiveKey() async {
    final typed = _key.text.trim();
    if (typed.isNotEmpty) return typed;
    return ref.read(settingsRepositoryProvider).getSystemOneApiKey();
  }

  Future<void> _test() async {
    final url = _url.text.trim();
    if (url.isEmpty) return;
    setState(() {
      _testing = true;
      _status = null;
    });
    String status;
    try {
      final result = await SystemOneClient(
              baseUrl: url, apiKey: await _effectiveKey())
          .check();
      status = 'Working: ${result.model}, '
          '${result.roundTrip.inMilliseconds} ms';
    } catch (e) {
      status = e is SystemOneException ? e.message : '$e';
    }
    if (!mounted) return;
    setState(() {
      _testing = false;
      _status = status;
    });
  }

  Future<void> _save() async {
    final repo = ref.read(settingsRepositoryProvider);
    await repo.setSystemOneBaseUrl(_url.text);
    if (_key.text.trim().isNotEmpty) {
      await repo.setSystemOneApiKey(_key.text);
    }
    if (_url.text.trim().isEmpty) await repo.setSystemOneApiKey(null);
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Decision model'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _url,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Address',
                hintText: 'http://192.168.1.20:8008',
                helperText: 'Empty turns fast decisions off',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _key,
              obscureText: true,
              decoration: InputDecoration(
                labelText: 'API key',
                helperText: widget.hasKey
                    ? 'Saved. Leave empty to keep it.'
                    : 'From .exa-api-key on the PC running the model',
              ),
            ),
            if (_status != null) ...[
              const SizedBox(height: 12),
              Text(_status!),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _testing ? null : _test,
          child: Text(_testing ? 'Testing…' : 'Test'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
