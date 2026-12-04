import '../../data/database/app_database.dart';
import '../../data/repositories/settings_repository.dart';
import '../../data/repositories/system_one_decision_repository.dart';
import '../../services/ai_client/system_one_client.dart';
import '../brain/fast_decisions.dart';
import '../models/turn_contract.dart';
import '../tools/tool_domains.dart';
import 'domain_router.dart';

/// The fast decision model's pick of the tool group a chat request needs
/// most.
class FastRoute {
  const FastRoute({
    required this.choice,
    required this.probability,
    this.model,
    this.latencyMs,
  });

  /// A [ToolDomains.selectable] key, or [FastRouter.none].
  final String choice;
  final double probability;
  final String? model;
  final double? latencyMs;

  bool get confident => probability >= FastRouter.confidentAt;
}

/// What a [FastRoute] did to the turn.
enum FastRouteUse {
  /// Recorded only: not sure enough, too late, or the router asked for
  /// every tool anyway.
  observed,

  /// The main router already had that group.
  agreed,

  /// The main router missed a group it was sure of, so it was added.
  added,

  /// The main router failed, and its pick scoped the turn instead of every
  /// tool being sent.
  stoodIn,
}

/// Tool-group routing by the System One model, beside the main router.
///
/// The main router ([DomainRouter]) does more than pick groups: it writes
/// the turn contract (actions, outputs, exact tools, risk), which a model
/// that only returns probabilities cannot. So this never replaces it. It
/// asks one question - which group does this request need most - at the
/// same time as the main router, and:
///
/// - **adds** that group when it is sure ([confidentAt]) and the router left
///   it out. Adding costs a few tool definitions; missing one costs an
///   `expand_tools` round trip or a wrong answer.
/// - **stands in** when the main router fails, so the turn is scoped to the
///   group it is sure of instead of being sent every tool - which is what
///   overflows a small local model's window. `expand_tools` stays available
///   either way.
/// - never removes a group the main router chose.
///
/// Measured on 64 labelled requests with these exact descriptions
/// (d1-3B, CPU): the top pick was right for 58 (91%); 53 were at or above
/// [confidentAt] and 50 of those right, the 3 wrong ones adding a harmless
/// extra group. Every pick is recorded against what the main router chose
/// (purpose [FastDecisions.purposeRoute]), so agreement can be read in
/// Settings > Proactive Exa before anything more is handed to it.
class FastRouter {
  FastRouter({required this.settings, required this.database, this.client});

  final SettingsRepository settings;
  final AppDatabase database;

  /// Replaces the configured client (tests).
  final SystemOneClient? client;

  /// `off` turns routing off while keeping the other fast decisions.
  static const keyEnabled = 'system_one.routing';

  static const none = 'none';

  /// How sure the pick must be to change the turn.
  static const confidentAt = 0.8;

  /// How much longer a turn waits for the pick once the main router has
  /// answered. A slower pick is still recorded, but changes nothing.
  static const graceAfterRouter = Duration(milliseconds: 1500);

  /// Long requests are cut here: the group is in the first lines, and the
  /// call's time grows with its length.
  static const maxMessageChars = 600;

  static const question = ChoiceQuestion(
    "Which group of the assistant's tools does this request need most?",
    {
      ...ToolDomains.selectable,
      none: 'no tools: plain conversation, general knowledge, writing or '
          'arithmetic the assistant can answer itself',
    },
  );

  static String stateFor(String message) {
    final text = message.trim();
    final cut = text.length > maxMessageChars
        ? '${text.substring(0, maxMessageChars)}...'
        : text;
    return 'The user said to their assistant: "$cut"';
  }

  Future<bool> enabled() async =>
      (await settings.getValue(keyEnabled)) != 'off';

  /// The pick, or null when no model is set up, routing is off, or the
  /// model did not answer. Never throws.
  Future<FastRoute?> pick(String message) async {
    try {
      if (message.trim().isEmpty || !await enabled()) return null;
      final c = client ?? await SystemOneClient.fromSettings(settings);
      if (c == null) return null;
      final result = await c.decide(
          state: stateFor(message), questions: const {'route': question});
      final answer = result.answers['route'];
      final choice = answer?.choice;
      if (answer == null || choice == null) return null;
      return FastRoute(
        choice: choice,
        probability: answer.choiceProbability,
        model: result.model,
        latencyMs: result.latencyMs,
      );
    } catch (_) {
      return null;
    }
  }

  /// [routing] with [fast] applied; see the class comment. Pure.
  ///
  /// [toolsOf] names the tools of one group, used only when the router named
  /// exact tools: a group added without its tools would add nothing.
  static ({DomainRoutingResult? routing, FastRouteUse use}) apply({
    required DomainRoutingResult? routing,
    required FastRoute? fast,
    required Set<String> Function(String domain) toolsOf,
  }) {
    if (fast == null) return (routing: routing, use: FastRouteUse.observed);
    final isGroup = ToolDomains.selectable.containsKey(fast.choice);
    if (routing == null) {
      if (!fast.confident || (!isGroup && fast.choice != none)) {
        return (routing: null, use: FastRouteUse.observed);
      }
      // The same conservative contract a bare domain list gets: the reply
      // carried no outputs, so the turn still ends with a synthesis.
      return (
        routing: DomainRoutingResult(
          domains: isGroup ? {fast.choice} : <String>{},
          actions: const [],
          responseOutputs: const {ResponseOutputType.confirmation},
          requiresConfirmation: false,
          requiresSynthesis: true,
          structured: false,
        ),
        use: FastRouteUse.stoodIn,
      );
    }
    final domains = routing.domains;
    if (domains == null) return (routing: routing, use: FastRouteUse.observed);
    if (agrees(fast.choice, domains)) {
      return (routing: routing, use: FastRouteUse.agreed);
    }
    if (!fast.confident || !isGroup) {
      return (routing: routing, use: FastRouteUse.observed);
    }
    return (
      routing: DomainRoutingResult(
        domains: {...domains, fast.choice},
        actions: routing.actions,
        responseOutputs: routing.responseOutputs,
        requiresConfirmation: routing.requiresConfirmation,
        requiresSynthesis: routing.requiresSynthesis,
        requiresVerification: routing.requiresVerification,
        constraints: routing.constraints,
        assumptions: routing.assumptions,
        skillName: routing.skillName,
        skillConfidence: routing.skillConfidence,
        structured: routing.structured,
        primaryGoal: routing.primaryGoal,
        risk: routing.risk,
        requiredTools: routing.requiredTools.isEmpty
            ? routing.requiredTools
            : {...routing.requiredTools, ...toolsOf(fast.choice)},
      ),
      use: FastRouteUse.added,
    );
  }

  /// Whether [choice] matches what the main router chose: one of its groups,
  /// or "none" for a request it gave no group beyond navigation.
  static bool agrees(String choice, Set<String> routerDomains) =>
      choice == none
          ? routerDomains.every((d) => d == ToolDomains.core)
          : routerDomains.contains(choice);

  /// How the main router's answer is written into the record's subject.
  static String subjectFor(DomainRoutingResult? routing) {
    if (routing == null) return 'router:failed';
    final domains = routing.domains;
    if (domains == null) return 'router:all';
    return 'router:${(domains.toList()..sort()).join(',')}';
  }

  /// Records one pick against the main router's own answer (before the
  /// pick was applied). Never throws.
  Future<void> record({
    required DomainRoutingResult? routerAnswer,
    required FastRoute fast,
    required FastRouteUse use,
  }) async {
    try {
      await SystemOneDecisionRepository(database).record(SystemOneDecision(
        purpose: FastDecisions.purposeRoute,
        subject: subjectFor(routerAnswer),
        answer: fast.choice,
        probability: fast.probability,
        applied: use == FastRouteUse.added || use == FastRouteUse.stoodIn,
        model: fast.model,
        latencyMs: fast.latencyMs,
      ));
    } catch (_) {
      // A lost record must not cost the turn.
    }
  }

  /// Agreement with the main router over recorded picks, for Settings.
  /// Picks made while the router failed or asked for everything have
  /// nothing to agree with and are counted only in [total].
  static ({int total, int compared, int agreed, int applied}) summarize(
      Iterable<SystemOneDecision> picks) {
    var total = 0, compared = 0, agreed = 0, applied = 0;
    for (final p in picks) {
      if (p.purpose != FastDecisions.purposeRoute) continue;
      total++;
      if (p.applied) applied++;
      final s = p.subject;
      if (!s.startsWith('router:') ||
          s == 'router:failed' ||
          s == 'router:all') {
        continue;
      }
      compared++;
      final domains = s.substring('router:'.length);
      final set =
          domains.isEmpty ? <String>{} : domains.split(',').toSet();
      if (agrees(p.answer ?? '', set)) agreed++;
    }
    return (total: total, compared: compared, agreed: agreed, applied: applied);
  }
}
