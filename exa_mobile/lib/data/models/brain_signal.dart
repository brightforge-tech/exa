import 'dart:convert';

/// A fact noticed in code: a task overdue, a day booked past its working
/// hours, an order that changed status in the ERP.
///
/// Signals are what the thinking pass notices *before* any model is asked
/// anything. A pass with no new signals makes no model call at all - the
/// same rule as a job's `only_if`, for the same reason: a slow local model
/// woken to find nothing is the cost that makes proactivity unaffordable.
class BrainSignal {
  const BrainSignal({
    required this.key,
    required this.source,
    required this.kind,
    required this.title,
    this.detail,
    this.refs = const {},
    this.data = const {},
    this.persistent = true,
    this.externalContent = false,
    this.id,
    this.firstSeenAt,
    this.lastSeenAt,
    this.resolvedAt,
    this.consumedAt,
  });

  /// Identity of the fact, e.g. `task_overdue:<task id>`. The same fact seen
  /// on every tick is one row.
  final String key;

  /// Which collector produced it (`tasks`, `calendar`, `watch:<id>`). A
  /// collector resolves its own persistent signals it no longer sees.
  final String source;

  /// What sort of fact this is (`task_overdue`, `day_overloaded`, ...). The
  /// unit the user mutes when they keep dismissing what it leads to.
  final String kind;

  final String title;
  final String? detail;

  /// Records the fact is about, by type: `{"task": ["id"]}`.
  final Map<String, List<String>> refs;

  /// Machine-readable detail for the model and the renderers.
  final Map<String, Object?> data;

  /// A state that holds until it stops being true (resolved when the
  /// collector no longer sees it), as against an event that happened once
  /// (an ERP change) and is resolved by being handled.
  final bool persistent;

  /// The fact was read from outside the app (an untrusted connected system).
  /// Anything proposed from it asks for an explicit yes.
  final bool externalContent;

  final String? id;
  final DateTime? firstSeenAt;
  final DateTime? lastSeenAt;
  final DateTime? resolvedAt;
  final DateTime? consumedAt;

  bool get isOpen => resolvedAt == null;

  Map<String, Object?> toModelJson() => {
        'key': key,
        'kind': kind,
        'title': title,
        if (detail != null) 'detail': detail,
        if (refs.isNotEmpty) 'refs': refs,
        if (data.isNotEmpty) 'data': data,
        if (externalContent) 'from_outside_content': true,
      };

  factory BrainSignal.fromRow(Map<String, Object?> row) => BrainSignal(
        id: row['id'] as String?,
        key: row['signal_key'] as String,
        source: row['source'] as String,
        kind: row['kind'] as String,
        title: row['title'] as String,
        detail: row['detail'] as String?,
        refs: decodeRefs(row['refs_json']),
        data: _decodeMap(row['data_json']),
        persistent: (row['persistent'] as int? ?? 1) == 1,
        externalContent: (row['external_content'] as int? ?? 0) == 1,
        firstSeenAt: _date(row['first_seen_at']),
        lastSeenAt: _date(row['last_seen_at']),
        resolvedAt: _date(row['resolved_at']),
        consumedAt: _date(row['consumed_at']),
      );

  static Map<String, List<String>> decodeRefs(Object? raw) {
    final map = _decodeMap(raw);
    return {
      for (final entry in map.entries)
        if (entry.value is List)
          entry.key: [for (final id in entry.value as List) '$id'],
    };
  }

  static Map<String, Object?> _decodeMap(Object? raw) {
    if (raw is! String || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map ? decoded.cast<String, Object?>() : const {};
    } catch (_) {
      return const {};
    }
  }

  static DateTime? _date(Object? raw) =>
      raw is String && raw.isNotEmpty ? DateTime.tryParse(raw) : null;
}
