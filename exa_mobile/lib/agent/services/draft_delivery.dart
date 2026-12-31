import 'dart:convert';

import '../models/agent_execution_report.dart';
import '../models/tool_execution_record.dart';
import '../models/turn_contract.dart';
import '../security/capability_policy.dart';
import 'action_lexicon.dart';
import 'contract_action_resolver.dart';
import 'date_consistency.dart';
import 'recovered_failures.dart';

/// Decides whether the answer the action phase wrote can go to the user as
/// it is.
///
/// A turn that reads and reports - "what is on today", a morning summary -
/// ends its tool loop with the model writing the answer, the tool results in
/// front of it in full. That answer used to be set aside and written again
/// by a second call working from a trimmed copy of the same results, and
/// often a third to repair the second. On the device's local model the
/// first draft of a morning summary took 123 seconds and the rewrite 153,
/// to say the same thing from less.
///
/// The rewrite exists for turns whose own account cannot be taken on trust:
/// something failed, work was planned and not done, or a change was made
/// that the draft may misreport. A turn that only looked things up and did
/// everything it set out to is checked here, in code, and delivered. So is
/// one that created or sent things, when the draft names each of them and
/// claims no kind of change that did not happen; deletions, rule changes
/// and purchases are always rewritten. Anything this cannot vouch for is
/// rewritten as before.
class DraftDelivery {
  const DraftDelivery();

  /// Shorter than this is a remark, not an answer to a request that needed
  /// several reads.
  static const minimumLength = 40;

  /// Tools that take in what has arrived. They write, but nothing the
  /// reader asked to have changed, and nothing the answer has to account
  /// for.
  static const intakeTools = {
    'sync_messages',
    'sync_emails',
    'sync_device_calendar',
  };

  /// What a planned action is called when the answer itself carries it out.
  ///
  /// A router asked to plan "list my open tasks, then write them up" plans
  /// two actions, and only the first is a tool call. The second can never
  /// be matched to a tool record, so it stays unresolved - and the turn is
  /// then reported as having left required work undone when the work is
  /// sitting in its draft. Only consulted for an action that names no tool
  /// at all; one that needed a tool which did not run is never excused.
  static const writingVerbs = {
    'write', 'summarize', 'summarise', 'summary', 'report', 'tell', 'give',
    'explain', 'present', 'provide', 'describe', 'compile', 'compose',
    'format', 'produce', 'output', 'draft', 'list', 'rank', 'prioritize',
    'prioritise', 'order', 'sort', 'group', 'highlight', 'identify',
    'suggest', 'recommend', 'select', 'choose', 'pick', 'compare', 'answer',
    'respond', 'return', 'state', 'note', 'mention', 'outline', 'render',
    'generate', 'create',
  };

  static final _markup = RegExp(
      r'<\|?/?(tool_call|tool_response|think|im_start|im_end)\b|</think>');

  /// Whether [action] is something the answer does rather than a tool. It
  /// has to lead with a writing verb and name nothing that is only ever
  /// done through a tool to someone or something else.
  static bool _isCarriedOutByWriting(ContractAction action) {
    final words = action.description
        .toLowerCase()
        .split(RegExp(r'[^a-z0-9]+'))
        .where((word) => word.length > 2)
        .map(ActionLexicon.singular)
        .toList();
    if (words.isEmpty) return false;
    if (!writingVerbs.contains(words.first)) return false;
    const reachesOut = {
      'email', 'mail', 'message', 'sms', 'text', 'call', 'send', 'reply',
      'remind', 'reminder', 'schedule', 'event', 'meeting', 'file',
      'screen', 'job', 'rule',
    };
    // "create_task" and "generate_reminder" are tool work whatever they
    // lead with; "create_summary" is not.
    final leadsWithMaking =
        words.first == 'create' || words.first == 'generate';
    if (leadsWithMaking && !words.skip(1).any(_reportNouns.contains)) {
      return false;
    }
    return !words.skip(1).any(reachesOut.contains) ||
        words.skip(1).any(_reportNouns.contains);
  }

  static const _reportNouns = {
    'summary', 'report', 'list', 'rundown', 'overview', 'answer', 'reply',
    'response', 'breakdown', 'plan', 'brief', 'briefing', 'digest',
    'outline', 'recap',
  };

  /// Whether [draft] reads as a message at all: long enough to be an
  /// answer, and not a reply envelope or template markup.
  static bool isProse(String draft) {
    final text = draft.trim();
    return text.length >= minimumLength &&
        !text.startsWith('{') &&
        !text.startsWith('[{') &&
        !_markup.hasMatch(text);
  }

  /// Words a draft uses to say something was done. A draft written without
  /// any tool running must use none of them: there is no record a claim of
  /// doing could be held to.
  static final _doneWords = RegExp(
      r"\b(created|added|scheduled|set up|booked|sent|emailed|texted|"
      r"messaged|opened|saved|stored|updated|changed|edited|deleted|"
      r"removed|cancell?ed|moved|marked|enabled|disabled|turned (?:on|off)|"
      r"started|stopped|reminded|archived|forwarded|replied|called|"
      r"installed|connected|completed|done)\b"
      r"|\bi(?:'ve| have|'ll| will)? set\b|\bis now (?:open|on|off|set)\b");

  /// Whether [text] says that something was done.
  static bool claimsDone(String text) => _doneWords.hasMatch(text.toLowerCase());

  /// Whether [draft] - written by a turn that ran no tool although the
  /// router planned one - may be offered to the draft check rather than
  /// rewritten unseen.
  ///
  /// Only an answer in words to a request for general information: every
  /// planned action still open must either be carried out by the writing
  /// itself or need only [generalLookupTools] (the public web), which a
  /// model can stand in for from what it knows. A lookup of the user's own
  /// data that never ran cannot be stood in for, and is never offered. The
  /// draft must claim to have done nothing, name no tool, and state no date
  /// the request and its context do not contain - the checks a draft with
  /// no records behind it would otherwise skip.
  static bool answersInWords({
    required String draft,
    required String request,
    required CompletionContract contract,
    required Iterable<String> toolNames,
    required Set<String> generalLookupTools,
    String turnContext = '',
  }) {
    if (!isProse(draft)) return false;
    final lower = draft.toLowerCase();
    if (_doneWords.hasMatch(lower)) return false;
    final known = toolNames.toSet();
    var open = 0;
    // Every required action counts, whatever its status: with no tool run,
    // the resolver marks each one "completed" (answered in conversation),
    // which is the very claim this check exists to weigh.
    for (final action in contract.actions) {
      if (!action.required) continue;
      if (action.status == ContractItemStatus.cancelled ||
          action.status == ContractItemStatus.failed) {
        return false;
      }
      open++;
      final expected = ContractActionResolver.expectedToolsFor(action, known);
      if (expected.isEmpty) {
        if (!_isCarriedOutByWriting(action)) return false;
        continue;
      }
      // Matching by name puts the user's own-data `search` beside
      // `web_search` for any "search the web": only a web tool counts, and
      // anything else it could need besides that generic search refuses.
      if (!expected.any(generalLookupTools.contains)) return false;
      final other = expected.difference(generalLookupTools)..remove('search');
      if (other.isNotEmpty) return false;
    }
    if (open == 0) return false;
    for (final name in known) {
      if (name.contains('_') && lower.contains(name.toLowerCase())) {
        return false;
      }
    }
    return DateConsistency.unsupportedDates(
      message: draft,
      evidence: '$request\n$turnContext',
    ).isEmpty;
  }

  /// Changes a draft may report in its own words, once code has checked
  /// that it names each one. A create or a send leaves a record that says
  /// exactly what was made or sent; the draft is held to that record.
  static const accountableChanges = {
    ToolCapability.localWrite,
    ToolCapability.outbound,
  };

  /// What a change is called by, in the order a record usually carries it.
  static const _nameKeys = [
    'title', 'name', 'subject', 'invoice_number', 'quote_number', 'number',
    'reference',
  ];

  static final _sendWords =
      RegExp(r'\b(sent|emailed|texted|messaged|forwarded|replied)\b');
  static final _removeWords =
      RegExp(r'\b(deleted|removed|cancell?ed|archived)\b');

  /// Null when [text] accounts for every change; otherwise why it does not.
  ///
  /// The verifier checks a rewrite against the claims the model declares
  /// beside it. A draft is prose and declares none, so that check cannot
  /// run on it - which is why every turn that changed anything used to be
  /// rewritten, at a model call each. This is the same question asked of
  /// the prose: is each thing that was made named in it, and does it claim
  /// a kind of change that did not happen?
  static String? _unaccountedChange(
      String text, List<ToolExecutionRecord> changes) {
    if (changes.isEmpty) return null;
    final lower = text.toLowerCase();
    for (final record in changes) {
      final names = _namesOf(record);
      // Nothing to hold the draft to: it cannot be vouched for.
      if (names.isEmpty) return 'changed_something';
      if (!names.any((name) => lower.contains(name.toLowerCase()))) {
        return 'change_not_named';
      }
    }
    final sent = changes.any((record) =>
        CapabilityGate.capabilityOf(record.toolName) ==
        ToolCapability.outbound);
    if (!sent && _sendWords.hasMatch(lower)) return 'claims_unmade_change';
    // Nothing removed reaches here (see [accountableChanges]).
    if (_removeWords.hasMatch(lower)) return 'claims_unmade_change';
    return null;
  }

  /// The names a change is known by: what the tool returned, what it was
  /// given, and one level into an API call's body or result.
  static List<String> _namesOf(ToolExecutionRecord record) {
    final sources = <Map>[];
    void add(Object? value) {
      if (value is Map) sources.add(value);
    }

    add(record.rawResult);
    add(record.arguments);
    final raw = record.rawResult;
    if (raw is Map) {
      add(raw['result']);
      add(raw['task']);
      add(raw['event']);
    }
    add(record.arguments['params']);
    add(record.arguments['body']);
    return [
      for (final source in sources)
        for (final key in _nameKeys)
          if (source[key] is String && (source[key] as String).trim().length > 2)
            (source[key] as String).trim(),
    ];
  }

  /// Null when [draft] may be delivered as written; otherwise the reason it
  /// is rewritten, as a short code for the turn's diagnostics.
  String? reasonToRewrite({
    required String draft,
    required String request,
    required CompletionContract contract,
    required AgentExecutionReport report,
    required List<ToolExecutionRecord> records,
    required Iterable<String> toolNames,
    String turnContext = '',
    bool escalated = false,
  }) {
    final text = draft.trim();
    if (text.length < minimumLength) return 'too_short';
    // A reply envelope or template markup that leaked into the text.
    if (text.startsWith('{') || text.startsWith('[{')) return 'not_prose';
    if (_markup.hasMatch(text)) return 'not_prose';
    if (escalated) return 'escalated';

    var looked = false;
    final recovered = RecoveredFailures.idsIn(records);
    final changes = <ToolExecutionRecord>[];
    for (final record in records) {
      if (record.isControlPlane) continue;
      // A wrong first lookup put right by a later one: the draft was
      // written with the right result in front of it.
      if (recovered.contains(record.toolCallId)) continue;
      if (record.status != ToolExecutionStatus.success) return 'tool_failed';
      if (record.wasDeduplicated) return 'changed_something';
      final capability = CapabilityGate.capabilityOf(record.toolName);
      if (capability == ToolCapability.read) {
        looked = true;
      } else if (intakeTools.contains(record.toolName)) {
        continue;
      } else if (accountableChanges.contains(capability)) {
        changes.add(record);
      } else {
        // Deletions, rule changes and purchases are always written up
        // from the record: the reader must be told exactly what went.
        return 'changed_something';
      }
    }
    // Nothing was read or done, so there is nothing for the draft to be a
    // report of.
    if (!looked && changes.isEmpty) return 'read_nothing';

    if (report.hasFailures || report.hasWarnings) return 'has_failures';
    if (report.emailDigestItems.isNotEmpty ||
        report.filesAffected.isNotEmpty ||
        report.screensCreated.isNotEmpty ||
        report.rulesChanged.isNotEmpty) {
      return 'changed_something';
    }
    final unaccounted = _unaccountedChange(text, changes);
    if (unaccounted != null) return unaccounted;
    final known = toolNames.toSet();
    for (final action in contract.actions) {
      if (!action.required || action.isResolved) continue;
      // It needed a tool, and the tool did not run.
      if (ContractActionResolver.expectedToolsFor(action, known).isNotEmpty) {
        return 'unresolved_action';
      }
      if (!_isCarriedOutByWriting(action)) return 'unresolved_action';
    }

    // The reader is never shown the machinery's own names for things.
    final lower = text.toLowerCase();
    for (final name in toolNames) {
      if (name.contains('_') && lower.contains(name.toLowerCase())) {
        return 'names_a_tool';
      }
    }

    // Every date it states has to be one the turn actually saw - which
    // includes today and the days ahead: the model was told those with the
    // request, and "today, Sunday September 27" is not an invention.
    final seen = StringBuffer()
      ..writeln(request)
      ..writeln(turnContext)
      ..writeln(jsonEncode(report.toJson()));
    for (final record in records) {
      if (record.rawResult == null) continue;
      try {
        seen.writeln(jsonEncode(record.rawResult));
      } catch (_) {
        seen.writeln('${record.rawResult}');
      }
    }
    if (DateConsistency.unsupportedDates(
      message: text,
      evidence: seen.toString(),
    ).isNotEmpty) {
      return 'unsupported_date';
    }
    return null;
  }
}
