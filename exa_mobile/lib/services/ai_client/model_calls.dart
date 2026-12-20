import '../../agent/tools/tool_domains.dart';
import 'ai_client.dart';

/// Every kind of model call Exa makes, each with the thinking level it
/// needs - decided here, in code, once, rather than left to the server's
/// default (on the local Qwen4 server that is "high" for every call) or
/// worked out per request.
///
/// A call site names its kind with [ModelCalls.run]; the level reaches the
/// request through [ReasoningEffort]. Backends without such a setting
/// ignore it.
enum ModelCall {
  /// Picking which tool areas a request needs. A classification - no
  /// thinking (the router also switches it off itself).
  route(ReasoningEffort.none),

  /// A tool step in everyday areas: tasks, reminders, the schedule,
  /// messages, email, calls. Short, well-defined steps.
  actEveryday(ReasoningEffort.low),

  /// A tool step that builds or wires something: apps and screens, data
  /// collections, connected systems and their APIs, workflows and background
  /// jobs, behavior rules, files, the web, driving other apps - and any
  /// request the path planner escalated or could not narrow down.
  actComplex(ReasoningEffort.high),

  /// A message the fast model judged to be small talk (thanks, OK, a
  /// greeting) right after something other than a question. Tools stay
  /// offered, in case it was wrong; only the thinking is skipped.
  smallTalk(ReasoningEffort.none),

  /// Writing the reply from results already gathered. Verified against
  /// those results in code afterwards.
  writeReply(ReasoningEffort.low),

  /// Correcting a reply the verifier found wrong: rare, and exactly where
  /// care pays.
  repairReply(ReasoningEffort.high),

  /// The proactive thinking pass. Runs only while Exa is idle, so its time
  /// costs the user nothing.
  proactiveThinking(ReasoningEffort.high),

  /// A background digest of new mail or messages: routine extraction.
  digest(ReasoningEffort.low),

  /// The one-line notification a background job leaves.
  jobReport(ReasoningEffort.low),

  /// The morning briefing, written from data already collected.
  briefing(ReasoningEffort.low),

  /// Summarizing a transcript the user is editing.
  transcriptSummary(ReasoningEffort.low),

  /// Pulling action items out of a transcript.
  transcriptTasks(ReasoningEffort.low);

  const ModelCall(this.effort);

  /// The thinking level this kind of call asks for.
  final String effort;
}

class ModelCalls {
  ModelCalls._();

  /// Settings > AI provider > "Think only as much as each step needs". Off
  /// leaves every call at the server's default. Per isolate: the
  /// orchestrator and the job runner refresh it from settings at the start
  /// of their work, the settings screen when it is switched.
  static bool adaptive = true;

  /// Runs [body] - one or more model calls - as [kind]. A level an
  /// enclosing caller already set (a background job running a whole turn as
  /// a digest) is kept: the job chose it for everything inside.
  static Future<T> run<T>(ModelCall kind, Future<T> Function() body) {
    if (!adaptive || ReasoningEffort.current != null) return body();
    return ReasoningEffort.run(kind.effort, body);
  }

  /// Tool areas whose steps are [ModelCall.actEveryday].
  static const everyday = {
    ToolDomains.core,
    ToolDomains.tasks,
    ToolDomains.reminders,
    ToolDomains.calendar,
    ToolDomains.email,
    ToolDomains.messages,
    ToolDomains.phone,
  };

  /// The kind of a tool step, from the request's current tool areas - read
  /// at every step, so a request that widens mid-way (the model asks for
  /// app-building tools) is [ModelCall.actComplex] from then on. [domains]
  /// is null when the request could not be narrowed down.
  ///
  /// The fast model's hints only move a step where it is safe to: small
  /// talk drops thinking for the first step only (once a tool has run, the
  /// turn is no longer small talk), and "careful" raises an everyday step
  /// to full thinking. Nothing here lowers a complex step.
  static ModelCall toolStep({
    required bool escalated,
    required Set<String>? domains,
    bool smallTalk = false,
    bool careful = false,
    bool firstStep = true,
  }) {
    final everydayOnly = !escalated &&
        !careful &&
        domains != null &&
        domains.every(everyday.contains);
    if (!everydayOnly) return ModelCall.actComplex;
    return smallTalk && firstStep ? ModelCall.smallTalk : ModelCall.actEveryday;
  }
}
