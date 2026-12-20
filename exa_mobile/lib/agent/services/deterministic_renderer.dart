import '../models/agent_execution_report.dart';
import '../models/tool_execution_record.dart';
import '../models/turn_contract.dart';
import 'tool_labels.dart';

/// A message written in code rather than by the model.
class RenderedResponse {
  const RenderedResponse({
    required this.message,
    required this.kind,
    this.includedOutputs = const {},
    this.named = const [],
  });

  final String message;

  /// The titles a listing reads out. A draft that names none of them has
  /// not listed anything, however it is worded ("Here's what you have.").
  final List<String> named;

  /// Which renderer produced it, for diagnostics: `task_created`,
  /// `reminder_created`, `email_digest`, `permission_denied`, ...
  final String kind;

  final Set<ResponseOutputType> includedOutputs;
}

/// Deterministic responses for the turns that do not need a model to write
/// them.
///
/// The separate synthesis call earns its latency on a rundown or an
/// analysis. It does not earn it on "reminder created, Friday at 4" — and
/// worse, a model asked to confirm a stored date is the one component in
/// the pipeline that can get that date wrong. Rendering these in code makes
/// them faster, cheaper, and incapable of contradicting the database.
///
/// Every renderer copies the `..._label` value the tool returned verbatim.
/// None of them computes a weekday.
class DeterministicRenderer {
  const DeterministicRenderer();

  /// Outputs a rendered message can satisfy. Anything asking for analysis,
  /// a recommendation, or a rundown is beyond what code can honestly write.
  static const renderableOutputs = {
    ResponseOutputType.confirmation,
    ResponseOutputType.changeDescription,
    ResponseOutputType.resultList,
    ResponseOutputType.failureReport,
    // Listings of the user's own records, written from the rows with the
    // overdue flag and relative dates computed in code (see [_renderListing]).
    ResponseOutputType.taskList,
    ResponseOutputType.deadlineList,
    ResponseOutputType.meetingList,
    // Only the task listing claims these: its overdue tasks come first and
    // are named as overdue, which is what "anything to watch out for" means
    // on a turn that read nothing but the task list.
    ResponseOutputType.warningList,
    ResponseOutputType.attentionItems,
    // Only the task listing claims this too: it opens with the count and
    // how many are overdue. The router asks for "summary" beside
    // "task_list" on plain "what tasks do I have" turns, and that alone
    // sent them to the writer (8.5 s on the phone).
    ResponseOutputType.summary,
  };

  /// What a task listing answers.
  static const _taskListingOutputs = {
    ResponseOutputType.taskList,
    ResponseOutputType.summary,
    ResponseOutputType.deadlineList,
    ResponseOutputType.resultList,
    ResponseOutputType.warningList,
    ResponseOutputType.attentionItems,
  };

  /// Returns a finished message, or null when this turn needs the model.
  ///
  /// Null is the safe answer and the common one: rendering a turn that
  /// deserved a real answer produces a curt non-sequitur, while sending a
  /// renderable turn to the model merely costs a call.
  RenderedResponse? render({
    required CompletionContract contract,
    required AgentExecutionReport report,
    required List<ToolExecutionRecord> records,
  }) {
    final actionable = [
      for (final record in records)
        if (!record.isControlPlane) record,
    ];
    if (actionable.isEmpty) return null;
    // A turn that only listed the user's own rows: advice the router added
    // that their words never asked for is not owed. Seen on the phone:
    // "what tasks do I have this week, and the overdue ones" routed to
    // [task_list, attention_items, next_steps], and "next steps" alone sent
    // a plain listing to the writer.
    final listingTurn =
        actionable.every((r) => _listingRows.containsKey(r.toolName));
    final waived = listingTurn
        ? unaskedAdvice(contract.requiredOutputs, contract.originalRequest)
        : const <ResponseOutputType>{};
    final rendered = _render(
        contract.requiredOutputs.difference(waived), report, actionable);
    if (rendered == null || waived.isEmpty) return rendered;
    return RenderedResponse(
      message: rendered.message,
      kind: rendered.kind,
      includedOutputs: {...rendered.includedOutputs, ...waived},
      named: rendered.named,
    );
  }

  /// Advice outputs in [outputs] that [request] does not ask for. A rundown
  /// of a listing is the listing itself, so it is always waived.
  static Set<ResponseOutputType> unaskedAdvice(
      Set<ResponseOutputType> outputs, String request) {
    final said = request.toLowerCase();
    bool asks(String pattern) => RegExp(pattern).hasMatch(said);
    return {
      for (final o in outputs)
        if (switch (o) {
          ResponseOutputType.rundown => true,
          ResponseOutputType.nextSteps => !asks(
              r"next step|what (?:should|do|can) i do|what now|"
              r"where (?:do|should) i start"),
          ResponseOutputType.recommendation => !asks(
              r"recommend|suggest|should i|advice|advise|what do you think"),
          ResponseOutputType.priorityPlan => !asks(
              r"priorit|plan|in what order|which (?:one )?first|"
              r"what first|tackle"),
          _ => false,
        })
          o,
    };
  }

  RenderedResponse? _render(Set<ResponseOutputType> required,
      AgentExecutionReport report, List<ToolExecutionRecord> actionable) {
    // Anything the contract wants that code cannot write honestly ends the
    // attempt here.
    if (required.any((output) => !renderableOutputs.contains(output))) {
      return null;
    }

    // A denial is the clearest case: the user needs to know what was
    // refused and why, and the reason is already written.
    final denied = [
      for (final record in actionable)
        if (record.status == ToolExecutionStatus.denied) record,
    ];
    if (denied.isNotEmpty && denied.length == actionable.length) {
      return RenderedResponse(
        kind: 'permission_denied',
        includedOutputs: const {
          ResponseOutputType.confirmation,
          ResponseOutputType.failureReport,
        },
        message: denied.length == 1
            ? "I couldn't do that. ${denied.first.errorMessage ?? 'It is not '
                'permitted here.'}"
            : "I couldn't do those. "
                '${denied.map((r) => '${ToolLabels.describe(r.toolName)}: '
                    '${_sentence(r.errorMessage ?? 'not permitted here')}').join(' ')}',
      );
    }

    // Mixed outcomes, partial work, or anything that failed: the user needs
    // the nuance a template cannot carry.
    if (report.hasFailures || report.hasWarnings) return null;

    final successes = [
      for (final record in actionable)
        if (record.status == ToolExecutionStatus.success) record,
    ];
    if (successes.length != actionable.length) return null;

    // One clean action is the sweet spot. Several unrelated ones read
    // better when a writer joins them up.
    if (successes.length == 1) {
      final single = _renderSingle(successes.first);
      if (single != null) return single;
    }

    if (successes.length > 1 && _allSameTool(successes)) {
      final batch = _renderBatch(successes);
      if (batch != null) return batch;
      final merged = _renderMergedListing(successes);
      if (merged != null) return merged;
    }

    return null;
  }

  static bool _allSameTool(List<ToolExecutionRecord> records) =>
      records.every((record) => record.toolName == records.first.toolName);

  RenderedResponse? _renderSingle(ToolExecutionRecord record) {
    final data = record.rawResult is Map
        ? (record.rawResult as Map).cast<String, Object?>()
        : const <String, Object?>{};
    String? field(String key) {
      final value = data[key] ?? record.arguments[key];
      return value is String && value.trim().isNotEmpty ? value.trim() : null;
    }

    // The label is copied, never recomputed: it is the same string the
    // Reminders and Schedule screens show, which is what stops the
    // confirmation and the screen contradicting each other.
    final title = field('title') ?? field('name');

    switch (record.toolName) {
      case 'list_tasks':
      case 'list_reminders':
      case 'list_schedule':
        return _renderListing(record.toolName, data);
      case 'create_task':
        if (title == null) return null;
        final due = field('due_at_label');
        return RenderedResponse(
          kind: 'task_created',
          includedOutputs: const {ResponseOutputType.confirmation},
          message: due == null
              ? 'I\'ve added "$title" to your tasks.'
              : 'I\'ve added "$title" to your tasks, due $due.',
        );
      case 'create_reminder':
        if (title == null) return null;
        final at = field('remind_at_label');
        return RenderedResponse(
          kind: 'reminder_created',
          includedOutputs: const {ResponseOutputType.confirmation},
          message: at == null
              ? 'Reminder set: "$title".'
              : 'Reminder set for $at: "$title".',
        );
      case 'complete_task':
        if (title == null) return null;
        return RenderedResponse(
          kind: 'task_completed',
          includedOutputs: const {ResponseOutputType.confirmation},
          message: 'Marked "$title" as done.',
        );
      case 'create_schedule_event':
        if (title == null) return null;
        final start = field('start_at_label');
        final location = field('location');
        return RenderedResponse(
          kind: 'event_created',
          includedOutputs: const {ResponseOutputType.confirmation},
          message: 'I\'ve added "$title" to your schedule'
              '${start == null ? '' : ' for $start'}'
              '${location == null ? '' : ' at $location'}.',
        );
      case 'create_scheduled_job':
        if (title == null) return null;
        final next = field('next_run_at_label');
        return RenderedResponse(
          kind: 'job_created',
          includedOutputs: const {
            ResponseOutputType.confirmation,
            ResponseOutputType.changeDescription,
          },
          message: next == null
              ? 'Scheduled "$title".'
              : 'Scheduled "$title". It first runs $next.',
        );
      case 'sync_emails':
        final fetched = data['fetched'] ?? data['new_emails'] ?? data['count'];
        if (fetched is! num) return null;
        return RenderedResponse(
          kind: 'email_sync',
          includedOutputs: const {ResponseOutputType.confirmation},
          message: fetched == 0
              ? 'Mail checked — nothing new.'
              : 'Mail checked — $fetched new '
                  'message${fetched == 1 ? '' : 's'}.',
        );
      case 'sync_messages':
        final added = data['new_messages'];
        if (added is! num) return null;
        return RenderedResponse(
          kind: 'message_sync',
          includedOutputs: const {ResponseOutputType.confirmation},
          message: added == 0
              ? 'Chats checked — nothing new.'
              : 'Chats checked — $added new '
                  'message${added == 1 ? '' : 's'}.',
        );
      case 'sync_device_calendar':
        final imported = data['imported'] ?? data['count'];
        if (imported is! num) return null;
        return RenderedResponse(
          kind: 'calendar_sync',
          includedOutputs: const {ResponseOutputType.confirmation},
          message: imported == 0
              ? 'Calendar synced — nothing new to import.'
              : 'Calendar synced — $imported '
                  'event${imported == 1 ? '' : 's'} imported.',
        );
      default:
        return null;
    }
  }

  /// Several of the same clean action: "3 tasks created", itemized.
  RenderedResponse? _renderBatch(List<ToolExecutionRecord> records) {
    const batchable = {
      'create_task': ('I\'ve added these tasks', 'title'),
      'create_reminder': ('I\'ve set these reminders', 'title'),
      'complete_task': ('I\'ve marked these done', 'title'),
    };
    final spec = batchable[records.first.toolName];
    if (spec == null) return null;
    if (records.length > 8) return null;

    final titles = <String>[];
    for (final record in records) {
      final data = record.rawResult is Map
          ? (record.rawResult as Map).cast<String, Object?>()
          : const <String, Object?>{};
      final title = (data[spec.$2] ?? record.arguments[spec.$2]);
      if (title is! String || title.trim().isEmpty) return null;
      titles.add(title.trim());
    }
    return RenderedResponse(
      kind: '${records.first.toolName}_batch',
      includedOutputs: const {
        ResponseOutputType.confirmation,
        ResponseOutputType.resultList,
      },
      message: '${spec.$1}: ${_spokenList(titles)}.',
    );
  }

  /// The rows each listing tool returns, keyed as in its result.
  static const _listingRows = {
    'list_tasks': 'tasks',
    'list_reminders': 'reminders',
    'list_schedule': 'events',
  };

  /// Several lookups of the same list - "this week's tasks" and "the
  /// overdue ones" - are one listing: their rows together, each once.
  RenderedResponse? _renderMergedListing(List<ToolExecutionRecord> records) {
    final tool = records.first.toolName;
    final key = _listingRows[tool];
    if (key == null || records.length > 4) return null;
    final rows = <Map<String, Object?>>[];
    final seen = <Object>{};
    for (final record in records) {
      final data = record.rawResult;
      if (data is! Map) return null;
      // Anything beside the rows (reminders found with events) needs the
      // model to join it in.
      for (final entry in data.entries) {
        if (entry.key != key && entry.value is List &&
            (entry.value as List).isNotEmpty) {
          return null;
        }
      }
      final list = data[key];
      if (list is! List) return null;
      for (final row in list) {
        if (row is! Map) return null;
        final id = row['id'] ?? row;
        if (seen.add(id)) rows.add(row.cast<String, Object?>());
      }
    }
    return _renderListing(tool, {key: rows});
  }

  /// The question a task listing ends with when some tasks are overdue:
  /// one complete action, so "yes" needs nothing more.
  static String? overdueOffer(int overdue) => switch (overdue) {
        0 => null,
        1 => 'Want me to move the overdue one to tomorrow?',
        _ => 'Want me to move the ${_count(overdue)} overdue ones to tomorrow?',
      };

  /// The kinds [_renderListing] produces: they give way to a draft the
  /// model already wrote, and replace only the rewrite.
  static const listingKinds = {'task_list', 'reminder_list', 'schedule_list'};

  /// Most items a listing reads out; the rest are counted, not read.
  static const maxListed = 8;

  /// A read-only listing said in sentences: what is overdue first, then
  /// what is coming, each with how far off it is. Null when the rows are
  /// not the shape expected, so the model writes it instead.
  RenderedResponse? _renderListing(String tool, Map<String, Object?> data) {
    List<Map<String, Object?>>? rows(String key) {
      final value = data[key];
      if (value is! List || value.any((row) => row is! Map)) return null;
      return [for (final row in value) (row as Map).cast<String, Object?>()];
    }

    String? text(Map<String, Object?> row, String key) {
      final value = row[key];
      return value is String && value.trim().isNotEmpty ? value.trim() : null;
    }

    // "today at 17:00", "in 3 days", "Monday, January 4 at 09:00": near
    // dates by distance, far ones by date - the year only when it is not
    // this one.
    String? when(Map<String, Object?> row, String prefix,
        {bool withTime = true}) {
      final relative = text(row, '${prefix}_relative');
      final label = text(row, '${prefix}_label');
      if (relative == null || label == null) return null;
      final at = label.indexOf(' at ');
      final time = at < 0 ? null : label.substring(at + 4);
      final near = {'today', 'tomorrow', 'yesterday'};
      if (near.contains(relative)) {
        return withTime && time != null ? '$relative at $time' : relative;
      }
      final days = RegExp(r'^in (\d+) days$').firstMatch(relative);
      if (days != null && int.parse(days.group(1)!) < 7) return relative;
      if (relative.endsWith(' ago')) return relative;
      final date = (at < 0 ? label : label.substring(0, at))
          .replaceFirst(', ${DateTime.now().year}', '');
      return withTime && time != null ? '$date at $time' : date;
    }

    String more(int total) => total > maxListed
        ? ' There are ${total - maxListed} more on the screen.'
        : '';

    switch (tool) {
      case 'list_tasks':
        final tasks = rows('tasks');
        if (tasks == null) return null;
        if (tasks.isEmpty) {
          return const RenderedResponse(
            kind: 'task_list',
            includedOutputs: _taskListingOutputs,
            message: 'You have no tasks that match.',
          );
        }
        String item(Map<String, Object?> t) {
          final title = text(t, 'title') ?? 'an untitled task';
          final due = when(t, 'due_at', withTime: false);
          final high = text(t, 'priority')?.toLowerCase() == 'high'
              ? ', high priority'
              : '';
          return due == null ? '$title$high' : '$title, due $due$high';
        }

        final overdue = [
          for (final t in tasks)
            if (t['overdue'] == true) t
        ];
        final rest = [
          for (final t in tasks)
            if (t['overdue'] != true) t
        ];
        final listed = [...overdue, ...rest].take(maxListed).toList();
        final listedOverdue = listed.where((t) => t['overdue'] == true);
        final listedRest = listed.where((t) => t['overdue'] != true);
        final n = tasks.length;
        final buffer = StringBuffer(n == 1
            ? 'You have one task'
            : 'You have ${_count(n)} tasks');
        buffer.write(overdue.isEmpty
            ? ', and none are overdue.'
            : overdue.length == n
                ? (n == 1 ? ', and it is overdue.' : ', all overdue.')
                : ', ${_count(overdue.length)} of them overdue.');
        if (listedOverdue.isNotEmpty) {
          buffer.write(' ${overdue.length == n ? '' : 'Overdue: '}'
              '${_spokenList([for (final t in listedOverdue) item(t)])}.');
        }
        if (listedRest.isNotEmpty) {
          buffer.write(' ${overdue.isEmpty ? '' : 'Still to come: '}'
              '${_spokenList([for (final t in listedRest) item(t)])}.');
        }
        buffer.write(more(n));
        // Overdue work has an obvious next step; offer it as a complete
        // action so a plain "yes" can be carried out without asking again.
        final offer = overdueOffer(overdue.length);
        if (offer != null) buffer.write(' $offer');
        return RenderedResponse(
          kind: 'task_list',
          includedOutputs: offer == null
              ? _taskListingOutputs
              : {..._taskListingOutputs, ResponseOutputType.nextSteps},
          message: _capitalized(buffer.toString().replaceAll('  ', ' ')),
          named: [for (final t in listed) ?text(t, 'title')],
        );

      case 'list_reminders':
        final reminders = rows('reminders');
        if (reminders == null) return null;
        if (reminders.isEmpty) {
          return const RenderedResponse(
            kind: 'reminder_list',
            includedOutputs: {ResponseOutputType.resultList},
            message: 'You have no reminders that match.',
          );
        }
        final items = [
          for (final r in reminders.take(maxListed))
            '${text(r, 'title') ?? 'a reminder'}'
                '${when(r, 'remind_at') == null ? '' : ', ${when(r, 'remind_at')}'}'
        ];
        return RenderedResponse(
          kind: 'reminder_list',
          includedOutputs: const {ResponseOutputType.resultList},
          message: '${reminders.length == 1 ? 'You have one reminder' : 'You have ${_count(reminders.length)} reminders'}: '
              '${_spokenList(items)}.${more(reminders.length)}',
          named: [
            for (final r in reminders.take(maxListed)) ?text(r, 'title')
          ],
        );

      case 'list_schedule':
        final events = rows('events');
        final reminderHits = rows('reminders');
        // Reminders found alongside events need the model to join the two.
        if (events == null || (reminderHits?.isNotEmpty ?? false)) return null;
        if (events.isEmpty) {
          return const RenderedResponse(
            kind: 'schedule_list',
            includedOutputs: {
              ResponseOutputType.meetingList,
              ResponseOutputType.resultList,
            },
            message: 'There is nothing on your schedule for that.',
          );
        }
        final items = [
          for (final e in events.take(maxListed))
            '${text(e, 'title') ?? 'an event'}'
                '${when(e, 'start_at') == null ? '' : ', ${when(e, 'start_at')}'}'
                '${text(e, 'location') == null ? '' : ', at ${text(e, 'location')}'}'
        ];
        return RenderedResponse(
          kind: 'schedule_list',
          includedOutputs: const {
            ResponseOutputType.meetingList,
            ResponseOutputType.resultList,
          },
          message: '${events.length == 1 ? 'You have one thing on your schedule' : 'You have ${_count(events.length)} things on your schedule'}: '
              '${_spokenList(items)}.${more(events.length)}',
          named: [for (final e in events.take(maxListed)) ?text(e, 'title')],
        );
    }
    return null;
  }

  static String _count(int n) => n >= 1 && n <= 10
      ? const [
          'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight',
          'nine', 'ten'
        ][n - 1]
      : '$n';

  static String _capitalized(String t) =>
      t.isEmpty ? t : t[0].toUpperCase() + t.substring(1);

  /// "a, b and c" - a list said in a sentence, the way it reads aloud.
  static String _spokenList(List<String> items) => items.length < 2
      ? items.join()
      : '${items.sublist(0, items.length - 1).join(', ')} and ${items.last}';

  static String _sentence(String text) {
    final t = text.trim();
    return t.isEmpty || '.!?'.contains(t[t.length - 1]) ? t : '$t.';
  }
}
