import 'dart:convert';

import 'brain_signal.dart';

/// One tool call an approval will make, exactly as it will be made.
class ProposedAction {
  const ProposedAction({required this.tool, required this.input, this.label});

  final String tool;
  final Map<String, Object?> input;

  /// What the call does, in words, for the card. Falls back to the tool's
  /// human description.
  final String? label;

  Map<String, Object?> toJson() => {
    'tool': tool,
    'input': input,
    if (label != null) 'label': label,
  };

  factory ProposedAction.fromJson(Map<String, Object?> json) => ProposedAction(
    tool: json['tool'] as String,
    input: (json['input'] as Map? ?? const {}).cast<String, Object?>(),
    label: json['label'] as String?,
  );
}

/// Something Exa wants to do and will not do until the user says yes.
///
/// This is how a background run is proactive without being trusted to act
/// on its own judgement: the run *writes a proposal* (a local write, which
/// an unattended run may make), and the action happens on the user's tap,
/// as an interactive call with every gate applied.
class Approval {
  static const statusPending = 'pending';
  static const statusRunning = 'running';
  static const statusDone = 'done';
  static const statusFailed = 'failed';
  static const statusDismissed = 'dismissed';
  static const statusExpired = 'expired';

  /// The facts it was proposed for stopped being true before anyone
  /// decided. Shown, and still approvable, but not counted as waiting.
  static const statusStale = 'stale';

  static const sourceBrain = 'brain';
  static const sourcePlanner = 'planner';
  static const sourceWatchSetup = 'watch_setup';
  static const sourceRecording = 'recording';

  /// Signal kind used for task candidates proposed from saved recordings.
  static const recordingTaskKind = 'recording_tasks';

  const Approval({
    required this.id,
    required this.title,
    this.reason,
    required this.source,
    this.signalKind,
    required this.actions,
    this.signalKeys = const [],
    this.refs = const {},
    this.planDate,
    this.externalContent = false,
    this.status = statusPending,
    this.result,
    this.errorMessage,
    this.dismissReason,
    this.dedupeKey,
    this.notifiedAt,
    required this.createdAt,
    this.decidedAt,
    this.expiresAt,
  });

  final String id;
  final String title;

  /// Why Exa thinks this should happen.
  final String? reason;
  final String source;
  final String? signalKind;
  final List<ProposedAction> actions;
  final List<String> signalKeys;
  final Map<String, List<String>> refs;

  /// For a day plan: the day it lays out, so the board can show it.
  final String? planDate;

  /// Built from content read outside the app. Approving it always asks once
  /// more, whatever the autonomy setting: a customer can type "refund me
  /// $5,000" into an order note.
  final bool externalContent;
  final String status;
  final List<Map<String, Object?>>? result;
  final String? errorMessage;
  final String? dismissReason;
  final String? dedupeKey;
  final DateTime? notifiedAt;
  final DateTime createdAt;
  final DateTime? decidedAt;
  final DateTime? expiresAt;

  bool get isPending => status == statusPending || status == statusStale;
  bool get isPlan => planDate != null;

  bool isExpired(DateTime now) => expiresAt != null && !expiresAt!.isAfter(now);

  Map<String, Object?> toRow() => {
    'id': id,
    'title': title,
    'reason': reason,
    'source': source,
    'signal_kind': signalKind,
    'actions_json': jsonEncode([for (final a in actions) a.toJson()]),
    'signal_keys_json': jsonEncode(signalKeys),
    'refs_json': jsonEncode(refs),
    'plan_date': planDate,
    'external_content': externalContent ? 1 : 0,
    'status': status,
    'result_json': result == null ? null : jsonEncode(result),
    'error_message': errorMessage,
    'dismiss_reason': dismissReason,
    'dedupe_key': dedupeKey,
    'notified_at': notifiedAt?.toIso8601String(),
    'created_at': createdAt.toIso8601String(),
    'decided_at': decidedAt?.toIso8601String(),
    'expires_at': expiresAt?.toIso8601String(),
  };

  factory Approval.fromRow(Map<String, Object?> row) {
    List<ProposedAction> actions;
    try {
      actions = [
        for (final a in jsonDecode(row['actions_json'] as String) as List)
          ProposedAction.fromJson((a as Map).cast<String, Object?>()),
      ];
    } catch (_) {
      actions = const [];
    }
    List<Map<String, Object?>>? result;
    final rawResult = row['result_json'];
    if (rawResult is String && rawResult.isNotEmpty) {
      try {
        result = [
          for (final r in jsonDecode(rawResult) as List)
            (r as Map).cast<String, Object?>(),
        ];
      } catch (_) {}
    }
    List<String> keys;
    try {
      keys = [
        for (final k
            in jsonDecode(row['signal_keys_json'] as String? ?? '[]') as List)
          '$k',
      ];
    } catch (_) {
      keys = const [];
    }
    DateTime? date(String column) =>
        row[column] == null ? null : DateTime.tryParse(row[column] as String);
    return Approval(
      id: row['id'] as String,
      title: row['title'] as String,
      reason: row['reason'] as String?,
      source: row['source'] as String,
      signalKind: row['signal_kind'] as String?,
      actions: actions,
      signalKeys: keys,
      refs: BrainSignal.decodeRefs(row['refs_json']),
      planDate: row['plan_date'] as String?,
      externalContent: (row['external_content'] as int? ?? 0) == 1,
      status: row['status'] as String? ?? statusPending,
      result: result,
      errorMessage: row['error_message'] as String?,
      dismissReason: row['dismiss_reason'] as String?,
      dedupeKey: row['dedupe_key'] as String?,
      notifiedAt: date('notified_at'),
      createdAt: DateTime.parse(row['created_at'] as String),
      decidedAt: date('decided_at'),
      expiresAt: date('expires_at'),
    );
  }
}
