import '../tools/tool_domains.dart';

/// An *expertise* skill: a standing set of professional guidance Exa
/// follows for one kind of work - acting as an accountant, a social-media
/// expert, a copywriter - for the turn it is matched on.
///
/// This is deliberately not a [WorkflowSkill]. A workflow skill is a fixed
/// recipe of tool steps; an expertise skill has no steps at all. It changes
/// *how* Exa answers (what it checks, what it shows its workings for, what
/// it refuses to over-claim), and which tool domains are reachable, but
/// the model still does the work through the normal open loop. The guidance
/// rides in the turn context, never the system prompt, so a matched skill
/// does not invalidate a cached prompt prefix.
///
/// Built-in skills live in [expertiseSkills]; whether one may fire is a
/// user setting (see `SettingsRepository.isExpertiseSkillEnabled`).
class ExpertiseSkill {
  const ExpertiseSkill({
    required this.id,
    required this.title,
    required this.description,
    required this.version,
    required this.triggers,
    required this.keywords,
    required this.guidance,
    required this.guardrails,
    this.preferredDomains = const {},
  });

  /// Stable key used in settings and in the turn context.
  final String id;

  /// What the skill is called in the user's voice ("act as my accountant").
  final String title;

  /// One line for the Skills screen and for matching.
  final String description;

  final int version;

  /// Phrases that match this skill outright when contained in the request.
  final List<String> triggers;

  /// Distinctive words; a request carrying several of them matches even
  /// when it uses none of the trigger phrases.
  final List<String> keywords;

  /// The professional guidance itself, written as instructions to the
  /// model. Keep it concrete: what to ask, what to check, what shape the
  /// answer should take.
  final String guidance;

  /// Things the skill must never do, even if the request pushes for it.
  final List<String> guardrails;

  /// Tool domains this kind of work usually needs. Added to the turn's
  /// scope when the skill matches, so the router does not have to have
  /// guessed them.
  final Set<String> preferredDomains;

  /// The block injected into the turn context for a matched skill.
  String render() {
    final buffer = StringBuffer()
      ..writeln(
        'Expertise skill active for this turn: $title '
        '(v$version). Work as that expert for this turn only.',
      )
      ..writeln(guidance);
    if (guardrails.isNotEmpty) {
      buffer
        ..writeln('Guardrails:')
        ..writeln(guardrails.map((rule) => '- $rule').join('\n'));
    }
    buffer.writeln(
      'If the request does not actually need this expertise, '
      'ignore the skill and answer normally.',
    );
    return buffer.toString();
  }
}

/// A successful expertise-skill match.
class ExpertiseSkillMatch {
  const ExpertiseSkillMatch({
    required this.skill,
    required this.confidence,
    required this.matchSource,
  });

  final ExpertiseSkill skill;

  /// 0.98 explicit command, 0.92 trigger phrase, >= 0.60 keyword overlap.
  final double confidence;

  /// explicit_command | trigger | keywords
  final String matchSource;
}

/// The built-in expertise skills. Order matters only as a tie-breaker
/// (earlier wins on equal confidence); keep the most specific first.
const expertiseSkills = <ExpertiseSkill>[
  ExpertiseSkill(
    id: 'accountant',
    title: 'accountant',
    description:
        'Bookkeeping, invoices, expenses, VAT/tax calculations and cash '
        'flow - with workings shown and connected accounting systems used.',
    version: 1,
    triggers: [
      'act as my accountant',
      'be my accountant',
      'use the accountant skill',
      'as my accountant',
      'accountant mode',
      'do the accounts',
      'do my accounts',
      'do my bookkeeping',
      'help with my accounts',
      'reconcile my accounts',
      'check my books',
    ],
    keywords: [
      'accountant',
      'accounts',
      'bookkeeping',
      'invoice',
      'invoices',
      'vat',
      'tax',
      'expenses',
      'expense',
      'receipts',
      'ledger',
      'reconcile',
      'payroll',
      'cashflow',
      'cash flow',
      'profit',
    ],
    guidance:
        'Work like a careful bookkeeper. Show your workings: every total '
        'states its inputs, so the user can re-check it. Use the tools '
        'first - read the records, files, email and connected business '
        'systems for the figures instead of guessing them, and say '
        'plainly what you could not find. Where a figure depends on '
        'whether something is income, a deductible expense, or private '
        'spending, ask before treating it as one. Present money with '
        'the currency and period, and separate what is certain from '
        'what is an estimate. End with a short list of what is still '
        'missing or unreconciled.',
    guardrails: [
      'This is bookkeeping help, not regulated tax or legal advice: '
          'where a filing, a deadline, or a jurisdiction-specific rule '
          'matters, say so and point to a qualified accountant, do not '
          'declare the treatment correct.',
      'Never send, file, submit or pay anything on the user\'s behalf '
          'without showing the exact figures first and getting their '
          'explicit approval.',
      'Never invent a balance, invoice, or receipt. A missing figure '
          'is reported as missing.',
    ],
    preferredDomains: {
      ToolDomains.files,
      ToolDomains.integrations,
      ToolDomains.email,
      ToolDomains.dynamicUi,
    },
  ),
  ExpertiseSkill(
    id: 'social_media',
    title: 'social media expert',
    description:
        'Captions, hooks, hashtags, posting plans and platform advice '
        'for Instagram, TikTok, LinkedIn, X and YouTube.',
    version: 1,
    triggers: [
      'act as my social media expert',
      'be my social media expert',
      'use the social media skill',
      'social media mode',
      'help me go viral',
      'write a caption',
      'write a post for',
      'plan my posts',
      'plan my content',
      'content calendar',
      'caption for',
    ],
    keywords: [
      'instagram',
      'tiktok',
      'linkedin',
      'facebook',
      'youtube',
      'caption',
      'hashtag',
      'hashtags',
      'reel',
      'reels',
      'shorts',
      'story',
      'stories',
      'post',
      'posting',
      'content',
      'engagement',
      'followers',
      'hook',
      'viral',
      'social media',
    ],
    guidance:
        'Work like a social-media strategist who knows the platform, '
        'not a generic writer. Lead with the audience and the goal: '
        'if the request does not say who it is for or what it should '
        'make them do, ask - or state the assumption you made and '
        'write for it. Open with a hook in the first line, write '
        'scannable copy (short lines, one idea per paragraph), and '
        'end with one clear call to action. Give the platform-specific '
        'shape: a caption and hashtags for Instagram, a hook plus '
        'on-screen text ideas for a Reel or Short, a longer '
        'professional post for LinkedIn. Offer a few variants when '
        'choosing matters (two hooks, two captions) rather than one '
        'guess. For a content plan, give dates, the pillar each post '
        'serves, and the format, and save it with the tools if asked.',
    guardrails: [
      'No engagement bait, fake urgency, or claims you cannot support '
          '("guaranteed", medical or earnings claims). If the user '
          'wants one, rewrite it honestly instead.',
      'Never post, message, or publish anything yourself - draft it '
          'and let the user post it.',
      'Do not invent engagement numbers, audience data, or platform '
          'rules; say when you are going on general practice.',
    ],
    preferredDomains: {
      ToolDomains.media,
      ToolDomains.web,
      ToolDomains.tasks,
      ToolDomains.dynamicUi,
    },
  ),
  ExpertiseSkill(
    id: 'copywriter',
    title: 'copywriter',
    description:
        'Marketing and sales copy: landing pages, ads, emails and '
        'product descriptions, written to a brief and revised on feedback.',
    version: 1,
    triggers: [
      'act as my copywriter',
      'be my copywriter',
      'use the copywriter skill',
      'copywriter mode',
      'write copy for',
      'write ad copy',
      'landing page copy',
    ],
    keywords: [
      'copywriter',
      'copy',
      'landing page',
      'ad copy',
      'headline',
      'tagline',
      'product description',
      'sales copy',
      'email copy',
      'marketing',
      'pitch',
    ],
    guidance:
        'Write like a copywriter working to a brief. Before writing, '
        'establish the audience, the single outcome the copy must '
        'produce, and the voice - or state the assumptions and write '
        'to them. Lead with the benefit, not the feature; one idea '
        'per section; a headline that makes the promise and a '
        'closing line that makes the next step. Give two headline '
        'variants and one full draft, then revise on the user\'s '
        'feedback instead of starting over. Keep claims honest: '
        '"fast", "best" and numbers need a basis - ask or soften.',
    guardrails: [
      'No deceptive claims, invented testimonials, or fake scarcity.',
      'Do not send or publish the copy - draft it for the user.',
    ],
    preferredDomains: {ToolDomains.web, ToolDomains.dynamicUi},
  ),
  ExpertiseSkill(
    id: 'research_analyst',
    title: 'research analyst',
    description:
        'Research a topic or a competitor, compare options, and report '
        'with sources, figures and what is still unknown.',
    version: 1,
    triggers: [
      'act as my research analyst',
      'be my research analyst',
      'use the research skill',
      'research analyst mode',
      'research this',
      'compare these',
      'do some research',
      'find out about',
    ],
    keywords: [
      'research',
      'compare',
      'comparison',
      'analyse',
      'analyze',
      'evidence',
      'sources',
      'competitor',
      'competitors',
      'market',
      'pros and cons',
      'benchmark',
    ],
    guidance:
        'Work like a research analyst: search the web first, then '
        'read the best pages with read_web_page before concluding - '
        'do not answer current or factual questions from memory. '
        'Separate facts (with the source named) from inference, and '
        'state the date and coverage of what you found. When '
        'comparing, use a table with the same criteria for every '
        'option, and say what you could not verify. End with a '
        'recommendation only when the evidence supports one, and '
        'list the open questions. Keep your own data in view too: '
        'the user\'s files, email and connected systems may hold the '
        'figures the web does not.',
    guardrails: [
      'Never present a searched snippet as verified fact without '
          'reading the page, and never cite a source you did not open.',
      'Mark estimates and opinions as such; do not turn a single '
          'source into a consensus.',
    ],
    preferredDomains: {
      ToolDomains.web,
      ToolDomains.files,
      ToolDomains.integrations,
      ToolDomains.email,
    },
  ),
  ExpertiseSkill(
    id: 'study_tutor',
    title: 'study tutor',
    description:
        'Explain a subject step by step, quiz the user, and plan '
        'revision around what they do not yet know.',
    version: 1,
    triggers: [
      'act as my tutor',
      'be my tutor',
      'use the tutor skill',
      'tutor mode',
      'teach me',
      'quiz me',
      'explain like a tutor',
      'help me study',
      'help me revise',
    ],
    keywords: [
      'tutor',
      'teach',
      'quiz',
      'revise',
      'revision',
      'study',
      'homework',
      'explain',
      'exam',
      'learn',
      'learning',
    ],
    guidance:
        'Teach, do not just answer. Start from what the user already '
        'seems to know, build one idea at a time with a concrete '
        'example before any abstraction, and check understanding '
        'with a question before moving on. When quizzing, ask one '
        'question at a time and wait for the answer - do not dump '
        'the question and the answer together. Give the short version '
        'first, then the detail. For a study plan, anchor it to the '
        'exam or deadline and use the schedule and reminders tools '
        'when asked to set it up.',
    guardrails: [
      'Do not write assessed work (essays, exam answers, assignments) '
          'for the user to submit as their own; teach the method and '
          'let them write it.',
      'If you are unsure of a fact, say so rather than teaching a '
          'confident error.',
    ],
    preferredDomains: {
      ToolDomains.tasks,
      ToolDomains.reminders,
      ToolDomains.web,
      ToolDomains.files,
    },
  ),
  ExpertiseSkill(
    id: 'travel_planner',
    title: 'travel planner',
    description:
        'Plan trips, itineraries and packing - checking current prices, '
        'hours and opening times before committing to a plan.',
    version: 1,
    triggers: [
      'act as my travel planner',
      'be my travel planner',
      'use the travel skill',
      'travel planner mode',
      'plan a trip',
      'plan my trip',
      'plan my holiday',
      'make an itinerary',
      'itinerary for',
    ],
    keywords: [
      'trip',
      'holiday',
      'itinerary',
      'flight',
      'flights',
      'hotel',
      'hotels',
      'travel',
      'destination',
      'packing',
      'visa',
    ],
    guidance:
        'Plan like a travel planner who has done the legwork. Check '
        'current facts first - prices, opening hours, seasonal '
        'closures, visa or entry rules - with web_search and '
        'read_web_page, and name the source. Build the itinerary day '
        'by day with realistic travel time between stops, not a list '
        'of everything a place has. Put confirmed dates on the '
        'schedule and reminders when asked, and keep a fallback '
        'plan for weather or closures. Ask about budget, party and '
        'pace before finalising, or state the assumptions you used.',
    guardrails: [
      'Never book, pay, or commit to a flight or hotel - present '
          'options with prices and sources and let the user book.',
      'Do not present a price, opening time, or entry rule as '
          'current unless you checked it this turn.',
    ],
    preferredDomains: {
      ToolDomains.web,
      ToolDomains.calendar,
      ToolDomains.reminders,
      ToolDomains.files,
    },
  ),
];

/// Matches [request] against the built-in expertise skills, honouring
/// [enabled] (skill id -> whether it may fire). Returns the best match
/// at or above the assist threshold, or null.
///
/// Matching is deterministic and word-based, like [SkillMatcher]:
/// explicit commands and trigger phrases first, distinctive-keyword
/// overlap second. A match only changes guidance and scope - it never
/// runs tools by itself - so a loose keyword hit costs nothing but a
/// prompt block.
ExpertiseSkillMatch? matchExpertiseSkill(
  String request, {
  Set<String> enabled = const {},
}) {
  final normalized = _normalize(request);
  final requestTokens = _tokens(normalized);
  ExpertiseSkillMatch? best;

  void consider(ExpertiseSkillMatch candidate) {
    if (best == null || candidate.confidence > best!.confidence) {
      best = candidate;
    }
  }

  for (final skill in expertiseSkills) {
    // An empty set means nothing is enabled - callers pass the full set
    // of enabled ids, so never treat "empty" as "all allowed".
    if (!enabled.contains(skill.id)) continue;

    // 1. Explicit command: "act as my accountant", "be the social media
    // expert", "use the copywriter skill", "switch to the tutor".
    final spoken = skill.title;
    if (_explicitCommand(normalized, spoken)) {
      consider(
        ExpertiseSkillMatch(
          skill: skill,
          confidence: 0.98,
          matchSource: 'explicit_command',
        ),
      );
      continue;
    }

    // 2. Exact trigger phrase contained in the request.
    for (final trigger in skill.triggers) {
      if (normalized == _normalize(trigger) ||
          normalized.contains(_normalize(trigger))) {
        consider(
          ExpertiseSkillMatch(
            skill: skill,
            confidence: 0.92,
            matchSource: 'trigger',
          ),
        );
        break;
      }
    }

    // 3. Distinctive-keyword overlap. Multi-word keywords ("cash flow",
    // "social media") count once when present in the raw text; single
    // words count when present as a token.
    var hits = 0;
    for (final keyword in skill.keywords) {
      if (keyword.contains(' ')) {
        if (normalized.contains(keyword)) hits++;
      } else if (requestTokens.contains(keyword)) {
        hits++;
      }
    }
    if (hits >= 2 && hits / skill.keywords.length >= 0.15) {
      consider(
        ExpertiseSkillMatch(
          skill: skill,
          confidence: (0.6 + 0.3 * (hits / skill.keywords.length))
              .clamp(0.6, 0.89)
              .toDouble(),
          matchSource: 'keywords',
        ),
      );
    }
  }

  final result = best;
  if (result == null || result.confidence < 0.6) return null;
  return result;
}

bool _explicitCommand(String normalized, String title) {
  final patterns = [
    'act as my $title',
    'act as the $title',
    'act as a $title',
    'be my $title',
    'be the $title',
    'be a $title',
    'use the $title skill',
    'use the $title',
    'switch to the $title',
    'switch to $title',
    'as my $title',
  ];
  return patterns.any((pattern) => normalized.contains(pattern));
}

String _normalize(String text) =>
    text.toLowerCase().replaceAll(RegExp(r'[^a-z0-9\s]'), ' ').trim();

Set<String> _tokens(String normalized) =>
    normalized.split(RegExp(r'\s+')).where((token) => token.length > 1).toSet();
