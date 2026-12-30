import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../agent/skills/expertise_skill.dart';
import '../../shared/providers.dart';

/// Enabled state of every built-in expertise skill, keyed by skill id.
final expertiseSkillEnabledProvider =
    FutureProvider.autoDispose<Map<String, bool>>((ref) async {
      final settings = ref.watch(settingsRepositoryProvider);
      return {
        for (final skill in expertiseSkills)
          skill.id: await settings.isExpertiseSkillEnabled(skill.id),
      };
    });

/// Settings > Skills: the expertise skills Exa can take on for a turn -
/// accountant, social-media expert and the rest. A skill changes how
/// Exa works (guidance and guardrails), never what it is allowed to
/// do: the same approval rules apply in every role.
class SkillsScreen extends ConsumerWidget {
  const SkillsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enabledAsync = ref.watch(expertiseSkillEnabledProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Skills')),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text(
              'When you ask for this kind of work, Exa works as that '
              'expert for the turn - showing its workings, checking '
              'sources and staying inside what it can claim. Say '
              '"act as my accountant" to switch roles directly. '
              'Switch a skill off if it keeps firing when you did not '
              'mean it.',
            ),
          ),
          enabledAsync.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (error, _) => Center(child: Text('Error: $error')),
            data: (enabled) => Column(
              children: [
                for (final skill in expertiseSkills)
                  _SkillCard(skill: skill, enabled: enabled[skill.id] ?? true),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SkillCard extends ConsumerWidget {
  const _SkillCard({required this.skill, required this.enabled});

  final ExpertiseSkill skill;
  final bool enabled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: ExpansionTile(
        title: Text(_spoken(skill.title)),
        subtitle: Text(skill.description, maxLines: 2),
        trailing: Switch(
          value: enabled,
          onChanged: (value) async {
            await ref
                .read(settingsRepositoryProvider)
                .setExpertiseSkillEnabled(skill.id, value);
            ref.invalidate(expertiseSkillEnabledProvider);
          },
        ),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Try: ${skill.triggers.take(3).map((t) => '"$t"').join(', ')}'),
          const SizedBox(height: 8),
          const Text('Guardrails'),
          for (final rule in skill.guardrails)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text('• $rule'),
            ),
        ],
      ),
    );
  }

  static String _spoken(String title) =>
      title[0].toUpperCase() + title.substring(1);
}
