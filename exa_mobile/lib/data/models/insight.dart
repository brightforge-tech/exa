import 'dart:convert';

import 'brain_signal.dart';

/// Something Exa concluded on its own and wants the user to see: an
/// observation, a suggestion, or a question. What it wants to *do* is an
/// [Approval] instead - an insight never changes anything by itself.
class Insight {
  static const kindObservation = 'observation';
  static const kindSuggestion = 'suggestion';
  static const kindQuestion = 'question';
  static const kinds = [kindObservation, kindSuggestion, kindQuestion];

  static const statusNew = 'new';
  static const statusSeen = 'seen';
  static const statusDismissed = 'dismissed';
  static const statusAnswered = 'answered';

  /// The facts it was about stopped being true (the task got done).
  static const statusResolved = 'resolved';
  static const statusExpired = 'expired';

  /// Statuses still shown to the user.
  static const openStatuses = [statusNew, statusSeen];

  static const priorities = ['high', 'normal', 'low'];

  const Insight({
    required this.id,
    required this.kind,
    required this.title,
    this.body,
    this.priority = 'normal',
    required this.source,
    this.signalKind,
    this.signalKeys = const [],
    this.refs = const {},
    this.options = const [],
    this.answer,
    this.status = statusNew,
    this.dedupeKey,
    required this.createdAt,
    required this.updatedAt,
    this.expiresAt,
  });

  final String id;
  final String kind;
  final String title;
  final String? body;
  final String priority;

  /// `brain` for the thinking pass, `planner`, `watch:<id>`.
  final String source;

  /// The kind of signal behind it, which is what dismissals teach against.
  final String? signalKind;
  final List<String> signalKeys;
  final Map<String, List<String>> refs;

  /// Quick replies for a question.
  final List<String> options;
  final String? answer;
  final String status;
  final String? dedupeKey;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? expiresAt;

  bool get isOpen => openStatuses.contains(status);
  bool get isQuestion => kind == kindQuestion;

  Map<String, Object?> toRow() => {
        'id': id,
        'kind': kind,
        'title': title,
        'body': body,
        'priority': priority,
        'source': source,
        'signal_kind': signalKind,
        'signal_keys_json': jsonEncode(signalKeys),
        'refs_json': jsonEncode(refs),
        'options_json': options.isEmpty ? null : jsonEncode(options),
        'answer': answer,
        'status': status,
        'dedupe_key': dedupeKey,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
        'expires_at': expiresAt?.toIso8601String(),
      };

  factory Insight.fromRow(Map<String, Object?> row) => Insight(
        id: row['id'] as String,
        kind: row['kind'] as String,
        title: row['title'] as String,
        body: row['body'] as String?,
        priority: row['priority'] as String? ?? 'normal',
        source: row['source'] as String,
        signalKind: row['signal_kind'] as String?,
        signalKeys: _strings(row['signal_keys_json']),
        refs: BrainSignal.decodeRefs(row['refs_json']),
        options: _strings(row['options_json']),
        answer: row['answer'] as String?,
        status: row['status'] as String? ?? statusNew,
        dedupeKey: row['dedupe_key'] as String?,
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: DateTime.parse(row['updated_at'] as String),
        expiresAt: row['expires_at'] == null
            ? null
            : DateTime.tryParse(row['expires_at'] as String),
      );

  static List<String> _strings(Object? raw) {
    if (raw is! String || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      return decoded is List ? [for (final v in decoded) '$v'] : const [];
    } catch (_) {
      return const [];
    }
  }
}
