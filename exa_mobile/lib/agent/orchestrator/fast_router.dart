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
    this.needsTools,
    this.careful,
    this.model,
    this.latencyMs,
  });

  /// A [ToolDomains.selectable] key, or [FastRouter.none].
  final String choice;
  final double probability;

  /// Probability the message needs a tool at all; null when not asked.
  final double? needsTools;

  /// Probability the request needs careful, multi-step reasoning.
  final double? careful;
  final String? model;
  final double? latencyMs;

  bool get confident => probability >= FastRouter.confidentAt;

  /// Worth full thinking even in everyday tool areas.
  bool get needsCare => careful != null && careful! >= FastRouter.carefulAt;
}

/// What the fast model said about a turn, as the turn's model calls use it
/// (see `ModelCalls.toolStep`).
class TurnHints {
  const TurnHints({this.smallTalk = false, this.careful = false});

  static const none = TurnHints();

  /// Answer without deliberation: plain conversation, and not a short
  /// reply to something the assistant just asked (a "yes" to a question is
  /// an approval, never small talk).
  final bool smallTalk;

  /// Think fully whatever the tool areas.
  final bool careful;

  /// The hints from [speed] (see [FastRouter.pickSpeed]), with the tool
  /// group [route] when it has arrived, given what the assistant last said.
  ///
  /// Small talk: the fast model is all but sure no tool is needed, or sure
  /// enough and its group pick says "none" with confidence too.
  static TurnHints from(FastRoute? speed,
      {FastRoute? route, required String? lastAssistant, String? message}) {
    if (speed == null) return none;
    // After a question, a short reply ("yes", "no thanks", "sure, do it")
    // answers it. A full sentence of thanks after "How can I help?" does
    // not, and holding it to the full pipeline costs a router call.
    final asked = (lastAssistant ?? '').trimRight().endsWith('?') &&
        (message == null || _wordCount(message) <= shortReplyWords);
    final quiet = speed.needsTools;
    final smallTalk = !asked &&
        quiet != null &&
        (quiet <= FastRouter.smallTalkSureAt ||
            (quiet <= FastRouter.smallTalkAt &&
                route != null &&
                route.choice == FastRouter.none &&
                route.confident));
    return TurnHints(smallTalk: smallTalk, careful: speed.needsCare);
  }

  /// Replies this short, after a question, are taken as its answer.
  static const shortReplyWords = 4;

  static int _wordCount(String text) => text
      .trim()
      .split(RegExp(r'\s+'))
      .where((w) => w.replaceAll(RegExp(r'[^A-Za-z0-9]'), '').isNotEmpty)
      .length;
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

  /// How long a turn waits for the fast pick before going on with the
  /// main router alone. Measured at 0.5-2 s from the phone.
  static const smallTalkWait = Duration(seconds: 3);

  /// How long after the main router has answered a turn still waits for the
  /// fast model's "tools" answer before going on without it.
  ///
  /// The router used to be held back up to 1.5 s for that answer, so that a
  /// router small talk then cancelled could not occupy the main AI ahead of
  /// the small-talk reply. Since 2026-12-19 the router starts at once: the
  /// local server answers two requests at a time and routes in well under a
  /// second, so the hold - paid on every chat turn - cost more than the
  /// cancelled call it saved. Small talk still skips the router's answer
  /// when the fast model says so first (or within this grace); a later
  /// answer is recorded and changes nothing.
  static const smallTalkGrace = Duration(milliseconds: 250);

  /// The routing small talk gets in place of the main router's: no tools,
  /// and the answer is the reply - nothing to rewrite.
  static const smallTalkRouting = DomainRoutingResult(
    domains: <String>{},
    actions: [],
    responseOutputs: <ResponseOutputType>{},
    requiresConfirmation: false,
    requiresSynthesis: false,
    structured: false,
  );

  /// A message this unlikely to need a tool is small talk on that answer
  /// alone - decided before the slower group pick arrives.
  static const smallTalkSureAt = 0.05;

  /// A message this unlikely to need a tool, with the pick on "none", is
  /// small talk.
  static const smallTalkAt = 0.1;

  /// A request at least this likely to need careful reasoning thinks fully.
  static const carefulAt = 0.7;

  /// Asked in the same call as [question]: same state, about the same cost
  /// (two questions measured 0.6 s, as one).
  static const toolsQuestion = NoulQuestion(
    'Does this message need the assistant to look something up or do '
        'something with its tools?',
    yesMeans: 'it asks for information the assistant must fetch, or for an '
        'action: creating, sending, changing, finding or opening something',
    noMeans: 'it is small talk, thanks, an acknowledgement, a greeting or a '
        'general question the assistant can answer from what it knows',
  );

  static const carefulQuestion = NoulQuestion(
    'Does answering this need careful, multi-step reasoning?',
    yesMeans: 'it involves planning, comparing options, resolving a '
        'conflict, several steps that depend on each other, or building '
        'something',
    noMeans: 'it is one simple, clear step: a lookup, a single change or a '
        'short answer',
  );

  /// How much longer a turn waits for the pick once the main router has
  /// answered. A slower pick is still recorded, but changes nothing. Was
  /// 1.5 s; cut 2026-12-19, when the router became faster than the pick
  /// (~2 s on System One's CPU), so the turn waited out nearly the whole
  /// grace for a pick that only ever adds a group the router left out.
  /// When the router fails the pick still gets the client's full timeout.
  static const graceAfterRouter = Duration(milliseconds: 300);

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

  /// `off` stops the speed decisions (small talk, careful reasoning, draft
  /// check, speech while thinking) and keeps routing.
  static const keySpeed = 'system_one.speed';

  Future<bool> speedEnabled() async =>
      (await settings.getValue(keySpeed)) != 'off';

  /// The two quick questions - does this need a tool, does it need careful
  /// thought - each as its own request, "tools" first. The fast model
  /// answers one request at a time, so "tools" comes back in about 0.5 s
  /// without waiting behind "careful", and small talk is decided on it
  /// alone. Both go before [pick], whose long option list takes the CPU
  /// model 2-3 s.
  ///
  /// [quiet] has only `needsTools`; [speed] adds `careful` once it is in
  /// (or without it, if that request fails). Either is null when no model
  /// is set up, the speed decisions are off, or "tools" got no answer.
  /// Never throws.
  ({Future<FastRoute?> quiet, Future<FastRoute?> speed}) startSpeed(
      String message) {
    final quiet = _askSpeed(message, 'tools', toolsQuestion).then(
      (answer) => answer?.$1 == null
          ? null
          : FastRoute(
              choice: '',
              probability: 0,
              needsTools: answer!.$1,
              model: answer.$2.model,
              latencyMs: answer.$2.latencyMs,
            ),
    );
    // One after the other: sent together, the requests reach the server in
    // whatever order the connections open, and "tools" can end up queued
    // behind the others (seen on the phone: 3 s instead of 0.6 s).
    final careful =
        quiet.then((_) => _askSpeed(message, 'careful', carefulQuestion));
    final speed = quiet.then((q) async {
      if (q == null) return null;
      final c = await careful;
      return FastRoute(
        choice: '',
        probability: 0,
        needsTools: q.needsTools,
        careful: c?.$1,
        model: q.model,
        latencyMs: q.latencyMs,
      );
    });
    return (quiet: quiet, speed: speed);
  }

  /// Opens the connection to the fast model ahead of a turn - a voice
  /// session calls it while the user is still speaking. Never throws.
  Future<void> warmUp() async {
    try {
      if (!await enabled() || !await speedEnabled()) return;
      final c = client ?? await SystemOneClient.fromSettings(settings);
      await c?.warmUp();
    } catch (_) {
      // Only an optimisation.
    }
  }

  /// [startSpeed], then [pick] once both quick answers are in - the group
  /// question last, so it never holds up the small-talk decision.
  ({Future<FastRoute?> quiet, Future<FastRoute?> speed, Future<FastRoute?> route})
      startAll(String message) {
    final speed = startSpeed(message);
    return (
      quiet: speed.quiet,
      speed: speed.speed,
      route: speed.speed.then((_) => pick(message)),
    );
  }

  /// Both quick answers together: see [startSpeed].
  Future<FastRoute?> pickSpeed(String message) => startSpeed(message).speed;

  Future<(double?, SystemOneResult)?> _askSpeed(
      String message, String key, SystemOneQuestion question) async {
    try {
      if (message.trim().isEmpty || !await enabled() || !await speedEnabled()) {
        return null;
      }
      final c = client ?? await SystemOneClient.fromSettings(settings);
      if (c == null) return null;
      final result =
          await c.decide(state: stateFor(message), questions: {key: question});
      return (result.answers[key]?.noul, result);
    } catch (_) {
      return null;
    }
  }

  /// The group pick, or null when no model is set up, routing is off, or
  /// the model did not answer. Never throws.
  Future<FastRoute?> pick(String message) async {
    try {
      if (message.trim().isEmpty || !await enabled()) return null;
      final c = client ?? await SystemOneClient.fromSettings(settings);
      if (c == null) return null;
      final result = await c
          .decide(state: stateFor(message), questions: const {'route': question});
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

  /// A draft this likely to answer the request completely is sent as it is
  /// when the only objection to it is a soft one (see [softRewriteReasons]).
  static const draftCompleteAt = 0.85;

  /// How long the reply waits for that check before rewriting as usual. The
  /// rewrite is started beside the check (2026-12-19), so this no longer
  /// adds to a rewritten turn: it only bounds how long a draft can be kept.
  static const draftCheckWait = Duration(milliseconds: 2000);

  /// `DraftDelivery` objections a confident "it already answers" may
  /// overrule. The hard ones - failed tools, changes, escalation, markup,
  /// tool names, unsupported dates - always rewrite.
  static const softRewriteReasons = {
    'too_short',
    'unresolved_action',
    'read_nothing',
  };

  static const draftQuestion = NoulQuestion(
    'Does the assistant\'s draft reply fully answer what the user asked?',
    yesMeans: 'it gives everything the user asked for, or says plainly that '
        'it was done, and needs nothing added',
    noMeans: 'it misses part of the request, only promises to do something, '
        'is cut off, or answers a different question',
  );

  /// Whether [draft] already answers [request]: the probability, or null
  /// when System One is off, unreachable or too slow. Recorded either way.
  Future<double?> draftAnswers({
    required String request,
    required String draft,
    required String reason,
  }) async {
    try {
      if (!await enabled() || !await speedEnabled()) return null;
      final c = client ?? await SystemOneClient.fromSettings(settings);
      if (c == null) return null;
      String cut(String t, int n) =>
          t.length > n ? '${t.substring(0, n)}...' : t;
      final result = await c.decide(
        state: 'The user said to their assistant: "${cut(request.trim(), maxMessageChars)}"\n'
            'After using its tools, the assistant drafted this reply: '
            '"${cut(draft.trim(), 1200)}"',
        questions: const {'complete': draftQuestion},
      ).timeout(draftCheckWait);
      final p = result.answers['complete']?.noul;
      if (p == null) return null;
      try {
        await SystemOneDecisionRepository(database).record(SystemOneDecision(
          purpose: FastDecisions.purposeDraftComplete,
          subject: '$reason: ${cut(request.trim(), 200)}',
          probability: p,
          applied: p >= draftCompleteAt,
          model: result.model,
          latencyMs: result.latencyMs,
        ));
      } catch (_) {}
      return p;
    } catch (_) {
      return null;
    }
  }

  /// Below this the task only matters when it finds something; from here up
  /// it is told every time, which is also what an unsure answer gets.
  ///
  /// Measured on d1-3B with 18 made-up tasks: reports, briefings and reviews
  /// scored 0.81-0.98, tasks that watch for something 0.07-0.31.
  static const reportsBelow = 0.4;

  static const taskKindQuestion = NoulQuestion(
    'Does the user expect a message from this task every time it runs?',
    yesMeans: 'the task is to write or send something each time: a summary, '
        'report, briefing, review or answer',
    noMeans: 'the task watches or checks for something, and only matters '
        'when it finds something',
  );

  /// Whether the user wants to hear from [task] on every run. Null when the
  /// model cannot say (not set up, unreachable): nothing is decided then.
  Future<bool?> taskReportsEveryTime(String task, String schedule) async {
    try {
      final c = client ?? await SystemOneClient.fromSettings(settings);
      if (c == null || task.trim().isEmpty) return null;
      final result = await c.decide(
        state: 'The user scheduled this task, $schedule: '
            '"${_clip(task.trim(), maxResultChars)}"',
        questions: const {'q': taskKindQuestion},
      );
      final p = result.answers['q']?.noul;
      if (p == null) return null;
      await _keep(FastDecisions.purposeTaskKind, task, p, true, result);
      return p >= reportsBelow;
    } catch (_) {
      return null;
    }
  }

  /// A result is kept to the job history when both answers are below this.
  ///
  /// Measured on d1-3B with 58 made-up results, 30 of them not used to pick
  /// the numbers. With [personalNewsQuestion], all 30 worth telling are told;
  /// 22 of 28 routine ones are kept quiet.
  static const resultQuietBelow = 0.2;

  /// With no news at all in it (under [noNewsBelow]), a result needs a
  /// clearer sign that the task found what it was for. The model is shaky on
  /// "anything that needs me" when all that came was a sticker.
  static const noNewsBelow = 0.05;
  static const hitQuietBelow = 0.45;

  /// Longer results are told unasked: a cut one could hide the very line
  /// that matters.
  static const maxResultChars = 3000;

  /// Asked with the task's own words: did what it is for happen?
  static const taskHitQuestion = NoulQuestion(
    'Did the thing this task watches for happen, or did the check fail?',
    yesMeans: 'the result says it was found, the limit was crossed, there is '
        'a problem, or the check could not be done',
    noMeans: 'the result says it was not found, the limit was not crossed, '
        'or everything is normal',
  );

  /// Asked about the result alone. Knowing the task makes the model overlook
  /// news the task was not about ("the meeting is cancelled").
  static const resultNewsQuestion = NoulQuestion(
    'Does this report tell the user something they need to know?',
    yesMeans: 'a change of plans, a problem, a security or money warning, a '
        'deadline, personal or real news, or someone wanting something from '
        'them',
    noMeans: 'nothing was found, all is normal, or only small talk, '
        'reactions, greetings, links, adverts, newsletters, receipts or '
        'automatic notices',
  );

  /// Asked beside [resultNewsQuestion], which misses family news ("your
  /// mother had a fall but is fine" scored 0.17). On 23 made-up results such
  /// news scored 0.94-0.99 here and everything else at most 0.39.
  static const personalNewsQuestion = NoulQuestion(
    'Does this report say that something happened in the life of someone the '
        'user knows?',
    yesMeans: 'an accident, illness, hospital, death, birth, exam, new job, '
        'engagement, arrest, or other good or bad personal news',
    noMeans: 'no such event: only greetings, jokes, thanks, photos, links, '
        'adverts, orders, prices, status checks or everyday chat',
  );
  static const personalNewsAt = 0.6;

  static bool isQuietResult({required double hit, required double news}) =>
      (hit < resultQuietBelow && news < resultQuietBelow) ||
      (news < noNewsBelow && hit < hitQuietBelow);

  /// Whether [result] - of a run of [task] that changed nothing - is worth a
  /// chat card and a notification. True whenever the model cannot say: not
  /// set up, unreachable, or unsure. Never throws.
  Future<bool> taskWorthTelling({
    required String task,
    required String result,
  }) async {
    try {
      final text = result.trim();
      if (text.isEmpty || text.length > maxResultChars) return true;
      final c = client ?? await SystemOneClient.fromSettings(settings);
      if (c == null) return true;
      var last = await c.decide(
        state: 'An assistant ran a check for the user and reported: "$text"',
        questions: const {
          'news': resultNewsQuestion,
          'personal': personalNewsQuestion,
        },
      );
      final news = last.answers['news']?.noul;
      final personal = last.answers['personal']?.noul;
      if (news == null || personal == null) return true;
      var p = personal >= personalNewsAt && personal > news ? personal : news;
      var quiet = false;
      if (p < resultQuietBelow) {
        last = await c.decide(
          state: 'The user scheduled this task: '
              '"${_clip(task.trim(), maxResultChars)}"\n'
              'Result of this run: "$text"',
          questions: const {'hit': taskHitQuestion},
        );
        final hit = last.answers['hit']?.noul;
        if (hit == null) return true;
        quiet = isQuietResult(hit: hit, news: news);
        if (hit > p) p = hit;
      }
      await _keep(FastDecisions.purposeTaskResult, text, p, quiet, last);
      return !quiet;
    } catch (_) {
      return true;
    }
  }

  static String _clip(String text, int max) =>
      text.length > max ? '${text.substring(0, max)}...' : text;

  /// Records a decision for Settings > Proactive. Losing the record never
  /// loses the decision.
  Future<void> _keep(String purpose, String subject, double p, bool applied,
      SystemOneResult? result) async {
    try {
      await SystemOneDecisionRepository(database).record(SystemOneDecision(
        purpose: purpose,
        subject: _clip(subject.trim(), 200),
        probability: p,
        applied: applied,
        model: result?.model,
        latencyMs: result?.latencyMs,
      ));
    } catch (_) {}
  }

  /// What something said while the assistant was working means.
  static const speechQuestion = ChoiceQuestion(
    'While the assistant was working on the request, the user said '
        'something more. What is it?',
    {
      'addition': 'adds to or corrects the request: more detail, another '
          'thing to do as well, a changed time, name or amount',
      'new_request': 'drops the first request and asks for something '
          'unrelated instead',
      'cancel': 'tells the assistant to stop or not do it',
      'acknowledgement': 'filler or an acknowledgement such as "okay", '
          '"sure", "take your time"',
      'not_for_assistant': 'speech to someone else in the room, not to the '
          'assistant',
    },
  );

  /// How sure that answer must be to act on it. Below this, the words are
  /// added to the request and the main AI works out what they meant.
  static const speechSureAt = 0.8;

  /// How long the session waits for it. The run it is about carries on
  /// meanwhile, so waiting costs little; the answer itself takes the CPU
  /// model about 0.7 s, plus about 0.7 s from the phone through the Funnel.
  static const speechCheckWait = Duration(milliseconds: 2500);

  /// The choice for [said] (one of [speechQuestion]'s options) when sure,
  /// else null. Recorded either way.
  Future<String?> speechWhileWorking({
    required String request,
    required String said,
  }) async {
    try {
      if (!await enabled() || !await speedEnabled()) return null;
      final c = client ?? await SystemOneClient.fromSettings(settings);
      if (c == null) return null;
      String cut(String t) => t.length > maxMessageChars
          ? '${t.substring(0, maxMessageChars)}...'
          : t;
      final result = await c.decide(
        state: 'The user asked their assistant: "${cut(request.trim())}"\n'
            'While it worked, the user said: "${cut(said.trim())}"',
        questions: const {'speech': speechQuestion},
      ).timeout(speechCheckWait);
      final answer = result.answers['speech'];
      final choice = answer?.choice;
      if (answer == null || choice == null) return null;
      final sure = answer.choiceProbability >= speechSureAt;
      try {
        await SystemOneDecisionRepository(database).record(SystemOneDecision(
          purpose: FastDecisions.purposeSpeechWhileThinking,
          subject: '$choice: ${cut(said.trim())}',
          probability: answer.choiceProbability,
          applied: sure,
          model: result.model,
          latencyMs: result.latencyMs,
        ));
      } catch (_) {}
      return sure ? choice : null;
    } catch (_) {
      return null;
    }
  }

  /// Records what the speed questions said and whether the turn used it.
  Future<void> recordHints(
      FastRoute fast, TurnHints hints, String subject) async {
    final repo = SystemOneDecisionRepository(database);
    try {
      if (fast.needsTools != null) {
        await repo.record(SystemOneDecision(
          purpose: FastDecisions.purposeSmallTalk,
          subject: subject,
          probability: fast.needsTools!,
          applied: hints.smallTalk,
          model: fast.model,
          latencyMs: fast.latencyMs,
        ));
      }
      if (fast.careful != null) {
        await repo.record(SystemOneDecision(
          purpose: FastDecisions.purposeCareful,
          subject: subject,
          probability: fast.careful!,
          applied: hints.careful,
          model: fast.model,
          latencyMs: fast.latencyMs,
        ));
      }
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
