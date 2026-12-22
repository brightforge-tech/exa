import 'package:clock/clock.dart';

import '../../data/database/app_database.dart';
import '../../data/models/brain_signal.dart';
import '../../data/models/insight.dart';
import '../../data/models/task_item.dart';
import '../../data/repositories/diagnostics_repository.dart';
import '../../data/repositories/settings_repository.dart';
import '../../data/repositories/system_one_decision_repository.dart';
import '../../data/repositories/task_repository.dart';
import '../../services/ai_client/system_one_client.dart';
import '../../services/api/api_watch_runner.dart';
import 'task_signals.dart';

/// What [FastDecisions.gate] kept for the judgement call, and what it set
/// aside.
class GateResult {
  const GateResult({required this.kept, this.dropped = const []});

  final List<BrainSignal> kept;
  final List<BrainSignal> dropped;
}

/// Exa's fast, typed decisions: a System One model (Kev on the user's PC,
/// or TypeSafe's Jev) answering yes/no and pick-one questions with a
/// probability, in well under a second, between the code that notices and
/// the model call that judges.
///
/// Rules, each from measuring Kev-0.8B on Exa's own kind of facts:
///
/// - **One fact per call, said in a plain sentence, with what yes and no
///   mean.** Several facts in one state, or a fact as raw JSON, and the
///   model cannot tell which one a question is about: a timestamp-only
///   change and a refund scored the same. One sentence each, and they
///   separated cleanly.
/// - **No date arithmetic.** Code says "due in about 30 hours"; the model
///   never compares two dates (Kev scores 35% at it).
/// - **What adds, acts; what takes away, waits.** Flagging a likely duplicate
///   only adds a fact the user still sees and approves anything from, so it
///   acts at once. Setting a signal aside saves a model call but could hide
///   something, so it only acts in [modeAct] - until then every decision is
///   recorded beside what the user did, which is what thresholds are set
///   from. Some facts are never set aside at all ([gatedKinds]).
/// - **Questions are never skipped.** Asked to predict the user's answer, the
///   model was as sure about a matter of taste ("call or email?") as about a
///   question the facts settled. Its guess is recorded against the user's
///   real answer, and that is all.
/// - **Down means off.** If the model cannot be reached, the pass carries on
///   exactly as it would without one, and stops asking it for the rest of
///   the pass.
class FastDecisions {
  FastDecisions({
    required this.client,
    required this.log,
    required this.diagnostics,
    required this.tasks,
    this.mode = modeObserve,
  });

  final SystemOneClient client;
  final SystemOneDecisionRepository log;
  final DiagnosticsRepository diagnostics;
  final TaskRepository tasks;

  /// [modeObserve] or [modeAct].
  final String mode;

  static const keyMode = 'system_one.mode';
  static const keyDuplicatesCheckedUntil = 'system_one.duplicates_until';

  /// Decide and record, but only let decisions that add something change
  /// what Exa does.
  static const modeObserve = 'observe';

  /// Also let decisions that set something aside take effect.
  static const modeAct = 'act';

  static const purposeNoise = 'watch_noise';
  static const purposeAttention = 'attention';
  static const purposeDuplicate = 'duplicate';
  static const purposeQuestion = 'question_guess';

  /// Which tool group a chat request needs; see `FastRouter`.
  static const purposeRoute = 'route';

  /// Speed decisions on a chat turn; see `FastRouter` and `ModelCalls`.
  /// Whether a message needs tools at all (small talk is answered without
  /// deliberation).
  static const purposeSmallTalk = 'small_talk';

  /// Whether a request needs careful reasoning (raises the thinking level).
  static const purposeCareful = 'careful';

  /// Whether the tool loop's own draft already answers the request (skips
  /// the rewrite).
  static const purposeDraftComplete = 'draft_complete';

  /// Whether a scheduled task reports every time or only on a find.
  static const purposeTaskKind = 'task_report_mode';

  /// Whether a scheduled run that changed nothing is still worth a card.
  static const purposeTaskResult = 'task_worth_telling';

  /// What the user meant by speaking while Exa was working.
  static const purposeSpeechWhileThinking = 'speech_while_thinking';

  static const kindDuplicate = 'task_duplicate';
  static const sourceSystemOne = 'system_one';

  /// A watch change at least this likely to be routine noise is set aside.
  /// Measured: noise 0.61-0.82, real changes 0.13-0.24.
  static const noiseDropAt = 0.55;

  /// A task fact less likely than this to need attention today is set
  /// aside. Measured: 0.31-0.40 for facts that could wait, 0.55-0.75 for
  /// ones that could not - so this only catches the clear cases.
  static const attentionDropBelow = 0.35;

  /// A likely duplicate is raised at this probability of the match.
  static const duplicateAt = 0.6;

  /// Signal kinds a decision may set aside, and the question asked of each.
  /// Overdue work, clashes, overbooked days and failing watches are not
  /// here: code already knows they matter.
  static const gatedKinds = {
    ApiWatchRunner.kindChange: purposeNoise,
    TaskSignals.kindStale: purposeAttention,
    TaskSignals.kindDueSoon: purposeAttention,
  };

  /// At most this many gating calls per pass (about 0.6 s each on a CPU).
  static const maxGateCalls = 12;

  /// At most this many new tasks checked for duplicates per pass, against
  /// at most [maxCandidates] existing ones each.
  static const maxDuplicateChecks = 10;
  static const maxCandidates = 20;

  bool _down = false;

  /// Whether the model stopped answering during this pass.
  bool get isDown => _down;

  bool get acts => mode == modeAct;

  /// The configured fast decisions, or null when no System One model is set
  /// up. [client] replaces the configured one (tests).
  static Future<FastDecisions?> load({
    required AppDatabase database,
    required SettingsRepository settings,
    required DiagnosticsRepository diagnostics,
    required TaskRepository tasks,
    SystemOneClient? client,
  }) async {
    final resolved = client ?? await SystemOneClient.fromSettings(settings);
    if (resolved == null) return null;
    final mode = await settings.getValue(keyMode);
    return FastDecisions(
      client: resolved,
      log: SystemOneDecisionRepository(database),
      diagnostics: diagnostics,
      tasks: tasks,
      mode: mode == modeAct ? modeAct : modeObserve,
    );
  }

  /// One call, or null when the model is down or fails.
  Future<SystemOneResult?> _ask(
      String state, Map<String, SystemOneQuestion> questions) async {
    if (_down) return null;
    try {
      return await client.decide(state: state, questions: questions);
    } catch (e) {
      _down = true;
      await diagnostics.warn(
        code: 'SYSTEM_ONE_UNAVAILABLE',
        message: 'The fast decision model did not answer, so Exa decided '
            'without it this time: $e',
      );
      return null;
    }
  }

  Future<void> _record(
    String purpose,
    String subject,
    SystemOneResult result,
    double p, {
    String? answer,
    bool applied = false,
  }) async {
    try {
      await log.record(SystemOneDecision(
        purpose: purpose,
        subject: subject,
        answer: answer,
        probability: p,
        applied: applied,
        model: result.model,
        latencyMs: result.latencyMs,
      ));
    } catch (_) {
      // Losing one record of a decision must not cost the pass.
    }
  }

  // --------------------------------------------------------------- gate --

  static const _noiseQuestion = NoulQuestion(
    'Is this change routine noise that the business owner does not need to '
    'hear about?',
    yesMeans: 'Only timestamps, sync markers, versions or other bookkeeping '
        'fields moved.',
    noMeans: 'Something about the business changed: a status, a quantity, '
        'money, a new or removed record.',
  );

  static const _attentionQuestion = NoulQuestion(
    'Should Exa raise this with the user today?',
    yesMeans: 'Leaving it alone risks a missed deadline, lost money, an '
        'unhappy customer or a clash.',
    noMeans: 'It can wait, or the user already knows and nothing is at risk.',
  );

  /// Asks about each signal of a [gatedKinds] kind whether it is worth the
  /// judgement call. Everything else is kept untouched. [keepGoing] is asked
  /// before each call; once it says no, the rest are kept unasked.
  Future<GateResult> gate(
    List<BrainSignal> signals, {
    Future<bool> Function()? keepGoing,
  }) async {
    final kept = <BrainSignal>[];
    final dropped = <BrainSignal>[];
    var calls = 0;
    var stopped = false;
    for (final signal in signals) {
      final purpose = gatedKinds[signal.kind];
      if (purpose == null || stopped || _down || calls >= maxGateCalls) {
        kept.add(signal);
        continue;
      }
      if (keepGoing != null && !await keepGoing()) {
        stopped = true;
        kept.add(signal);
        continue;
      }
      final state = purpose == purposeNoise
          ? describeWatchChange(signal)
          : await _describeTaskFact(signal);
      if (state == null) {
        kept.add(signal);
        continue;
      }
      calls++;
      final result = await _ask(state, {
        'q': purpose == purposeNoise ? _noiseQuestion : _attentionQuestion,
      });
      final p = result?.answers['q']?.noul;
      if (result == null || p == null) {
        kept.add(signal);
        continue;
      }
      final setAside = purpose == purposeNoise
          ? p >= noiseDropAt
          : p < attentionDropBelow;
      final applied = setAside && acts;
      await _record(purpose, signal.key, result, p, applied: applied);
      (applied ? dropped : kept).add(signal);
    }
    return GateResult(kept: kept, dropped: dropped);
  }

  /// A watch change as one plain sentence per record, from the signal's
  /// data. Values are cut short: the question is what moved, not what it
  /// says.
  static String describeWatchChange(BrainSignal signal) {
    final data = signal.data;
    final watch = '${data['watch'] ?? signal.title}';
    final b = StringBuffer("In the watch '$watch'");
    if (data['connection'] != null) b.write(' (${data['connection']})');
    b.write(':');
    final changed = data['changed'];
    var listed = 0;
    if (changed is List) {
      for (final record in changed) {
        if (record is! Map || listed >= 8) continue;
        final changes = record['changes'];
        if (changes is! Map || changes.isEmpty) continue;
        final parts = <String>[
          for (final e in changes.entries)
            if (e.value is Map)
              '${e.key} went from ${_value((e.value as Map)['from'])} to '
                  '${_value((e.value as Map)['to'])}'
            else
              '${e.key} changed',
        ];
        b.write(' Record ${_value(record['id'])} changed: '
            '${parts.join('; ')}.');
        listed++;
      }
      final more = (data['changed_count'] as num? ?? changed.length) - listed;
      if (more > 0) b.write(' $more more records changed.');
    }
    final added = data['added_count'];
    if (added is num && added > 0) b.write(' $added new records appeared.');
    final removed = data['removed_count'];
    if (removed is num && removed > 0) b.write(' $removed records disappeared.');
    final shifts = data['metric_shifts'];
    if (shifts is Map) {
      for (final e in shifts.entries) {
        if (e.value is! Map) continue;
        final m = e.value as Map;
        b.write(' The ${e.key} total is ${_value(m['total'])}, usually about '
            '${_value(m['baseline'])}.');
      }
    }
    if (data['count_shifted'] == true) {
      b.write(' There are ${data['count']} records, usually about '
          '${data['baseline_count']}.');
    }
    if (listed == 0 && added == null && removed == null && shifts == null) {
      b.write(' ${signal.title}');
    }
    return b.toString();
  }

  /// A task fact as one sentence, with every time already worked out.
  Future<String?> _describeTaskFact(BrainSignal signal) async {
    final ids = signal.refs['task'];
    if (ids == null || ids.isEmpty) return null;
    final task = await tasks.getById(ids.first);
    if (task == null) return null;
    final now = clock.now();
    final what = "Task '${task.title}' (${task.priority.toLowerCase()} "
        'priority)';
    switch (signal.kind) {
      case TaskSignals.kindDueSoon:
        final due = task.dueAt;
        if (due == null) return null;
        return '$what is due ${inAbout(due.difference(now))}, and no time '
            'is set aside for it on the plan.';
      case TaskSignals.kindStale:
        final days = signal.data['days_untouched'] ??
            now.difference(task.updatedAt).inDays;
        return '$what has no due date and has not been touched for $days '
            'days.';
    }
    return null;
  }

  /// "in about 30 hours", "in about 2 days", "now".
  static String inAbout(Duration d) {
    if (d.inMinutes <= 0) return 'now';
    if (d.inHours < 1) return 'in about ${d.inMinutes} minutes';
    if (d.inHours < 36) return 'in about ${d.inHours} hours';
    return 'in about ${(d.inHours / 24).round()} days';
  }

  // --------------------------------------------------------- duplicates --

  /// The existing task [task] most likely repeats, with the probability of
  /// that match - or null when none is likely enough.
  Future<({TaskItem other, double p})?> duplicateOf(
      TaskItem task, List<TaskItem> open) async {
    final candidates = rankCandidates(task, open);
    if (candidates.isEmpty) return null;
    final options = <String, String?>{
      for (var i = 0; i < candidates.length; i++)
        't${i + 1}': candidates[i].title,
      'none': 'None of these: it is a different piece of work',
    };
    final result = await _ask("New task: '${task.title}'.", {
      'q': ChoiceQuestion(
          'Which existing task is the same piece of work as the new task?',
          options),
    });
    final answer = result?.answers['q'];
    if (result == null || answer?.choice == null) return null;
    final choice = answer!.choice!;
    final p = answer.choiceProbability;
    final index = choice.startsWith('t') ? int.tryParse(choice.substring(1)) : null;
    final match = index != null && index >= 1 && index <= candidates.length
        ? candidates[index - 1]
        : null;
    final raise = match != null && p >= duplicateAt;
    await _record(purposeDuplicate, task.id, result, p,
        answer: match?.id ?? 'none', applied: raise);
    return raise ? (other: match, p: p) : null;
  }

  /// The open tasks worth comparing [task] with: most shared words first,
  /// at most [maxCandidates]. Kept in a stable order, because the order of
  /// options can sway a choice.
  static List<TaskItem> rankCandidates(TaskItem task, List<TaskItem> open) {
    final mine = _words(task.title);
    final scored = [
      for (final other in open)
        if (other.id != task.id)
          (other: other, score: _words(other.title).intersection(mine).length),
    ]..sort((a, b) {
        final byScore = b.score.compareTo(a.score);
        return byScore != 0
            ? byScore
            : a.other.createdAt.compareTo(b.other.createdAt);
      });
    return [for (final s in scored.take(maxCandidates)) s.other];
  }

  static const _stopWords = {
    'the', 'and', 'for', 'with', 'about', 'from', 'into', 'this', 'that',
    'get', 'make', 'some', 'more', 'our', 'your', 'out',
  };

  static Set<String> _words(String text) => {
        for (final w in text.toLowerCase().split(RegExp(r'[^a-z0-9]+')))
          if (w.length >= 3 && !_stopWords.contains(w)) w,
      };

  /// The signal for a likely duplicate.
  static BrainSignal duplicateSignal(TaskItem task, TaskItem other, double p) =>
      BrainSignal(
        key: '$kindDuplicate:${task.id}',
        source: sourceSystemOne,
        kind: kindDuplicate,
        title: other.status == 'Completed'
            ? '"${task.title}" looks like "${other.title}", which is '
                'already done.'
            : '"${task.title}" looks like the same work as '
                '"${other.title}".',
        refs: {'task': [task.id, other.id]},
        data: {
          'new_task': {'id': task.id, 'title': task.title},
          'existing_task': {
            'id': other.id,
            'title': other.title,
            if (other.status == 'Completed') 'completed': true,
          },
          'match_probability': double.parse(p.toStringAsFixed(2)),
        },
        persistent: false,
      );

  // ---------------------------------------------------------- questions --

  /// Records the model's guess at how the user will answer [question], to
  /// be compared with the real answer later. Never changes what is asked.
  Future<void> guessAnswer(Insight question) async {
    if (question.options.length < 2) return;
    final state = [question.title, ?question.body].join(' ');
    final result = await _ask(state, {
      'q': ChoiceQuestion('How will the user answer: ${question.title}',
          {for (final o in question.options) o: null}),
    });
    final answer = result?.answers['q'];
    if (result == null || answer?.choice == null) return;
    await _record(purposeQuestion, question.id, result,
        answer!.choiceProbability,
        answer: answer.choice);
  }

  static String _value(Object? v) {
    final text = v == null ? 'nothing' : '$v';
    return text.length > 60 ? '${text.substring(0, 59)}…' : text;
  }
}
