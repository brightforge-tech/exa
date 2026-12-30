import 'package:exa_mobile/agent/skills/expertise_skill.dart';
import 'package:exa_mobile/agent/tools/tool_domains.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const allEnabled = {
    'accountant',
    'social_media',
    'copywriter',
    'research_analyst',
    'study_tutor',
    'travel_planner',
  };

  test('explicit command picks the named skill', () {
    final match = matchExpertiseSkill(
      'Act as my accountant, please.',
      enabled: allEnabled,
    );
    expect(match?.skill.id, 'accountant');
    expect(match?.matchSource, 'explicit_command');
    expect(match?.confidence, 0.98);
  });

  test('explicit command works for multi-word titles', () {
    final match = matchExpertiseSkill(
      'Be my social media expert for this.',
      enabled: allEnabled,
    );
    expect(match?.skill.id, 'social_media');
    expect(match?.matchSource, 'explicit_command');
  });

  test('trigger phrase matches without the explicit wording', () {
    final match = matchExpertiseSkill(
      'Do my bookkeeping for last month.',
      enabled: allEnabled,
    );
    expect(match?.skill.id, 'accountant');
    expect(match?.matchSource, 'trigger');
  });

  test('keyword overlap matches a reworded request', () {
    final match = matchExpertiseSkill(
      'I need a caption-style post for my Instagram reel to boost '
      'engagement.',
      enabled: allEnabled,
    );
    expect(match?.skill.id, 'social_media');
    expect(match?.matchSource, 'keywords');
    expect(match!.confidence, greaterThanOrEqualTo(0.6));
    expect(match.confidence, lessThan(0.9));
  });

  test('unrelated requests match nothing', () {
    expect(
      matchExpertiseSkill(
        'Remind me to call mum tomorrow at nine.',
        enabled: allEnabled,
      ),
      isNull,
    );
  });

  test('a disabled skill never fires', () {
    final match = matchExpertiseSkill(
      'Act as my accountant.',
      enabled: allEnabled.difference({'accountant'}),
    );
    expect(match, isNull);
  });

  test('an empty enabled set means nothing is enabled', () {
    expect(matchExpertiseSkill('Act as my accountant.'), isNull);
  });

  test('rendered guidance carries the guardrails', () {
    final accountant = expertiseSkills.firstWhere(
      (skill) => skill.id == 'accountant',
    );
    final rendered = accountant.render();
    expect(rendered, contains('Expertise skill active'));
    expect(rendered, contains('Guardrails'));
    expect(rendered, contains('not regulated tax'));
    expect(accountant.preferredDomains, contains(ToolDomains.integrations));
  });

  test('every built-in skill has guidance, guardrails and triggers', () {
    for (final skill in expertiseSkills) {
      expect(skill.guidance.trim(), isNotEmpty, reason: skill.id);
      expect(skill.guardrails, isNotEmpty, reason: skill.id);
      expect(skill.triggers, isNotEmpty, reason: skill.id);
      expect(skill.keywords.length, greaterThanOrEqualTo(5), reason: skill.id);
    }
  });
}
