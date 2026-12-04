import 'dart:convert';

/// A read operation on a connected system that Exa checks while idle, and
/// what to look at in its answer.
class ApiWatch {
  const ApiWatch({
    required this.id,
    required this.connectionId,
    required this.operationName,
    required this.title,
    this.params = const {},
    this.idField,
    this.fields = const [],
    this.intervalMinutes = defaultIntervalMinutes,
    this.enabled = true,
    this.lastCheckedAt,
    this.lastError,
    required this.createdAt,
    required this.updatedAt,
  });

  static const defaultIntervalMinutes = 60;
  static const minIntervalMinutes = 15;

  final String id;
  final String connectionId;
  final String operationName;

  /// What the user calls it: "Open orders", "Overdue invoices".
  final String title;
  final Map<String, Object?> params;

  /// The field that identifies a record across checks. Guessed when unset
  /// (see `ApiWatchDiff.guessIdField`).
  final String? idField;

  /// The fields whose changes matter. Empty means every top-level field.
  final List<String> fields;
  final int intervalMinutes;
  final bool enabled;
  final DateTime? lastCheckedAt;
  final String? lastError;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool isDue(DateTime now) =>
      enabled &&
      (lastCheckedAt == null ||
          !lastCheckedAt!
              .add(Duration(minutes: intervalMinutes))
              .isAfter(now));

  Map<String, Object?> toRow() => {
        'id': id,
        'connection_id': connectionId,
        'operation_name': operationName,
        'title': title,
        'params_json': jsonEncode(params),
        'id_field': idField,
        'fields_json': jsonEncode(fields),
        'interval_minutes': intervalMinutes,
        'enabled': enabled ? 1 : 0,
        'last_checked_at': lastCheckedAt?.toIso8601String(),
        'last_error': lastError,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  factory ApiWatch.fromRow(Map<String, Object?> row) {
    Map<String, Object?> params = const {};
    List<String> fields = const [];
    try {
      final decoded = jsonDecode(row['params_json'] as String? ?? '{}');
      if (decoded is Map) params = decoded.cast<String, Object?>();
    } catch (_) {}
    try {
      final decoded = jsonDecode(row['fields_json'] as String? ?? '[]');
      if (decoded is List) fields = [for (final f in decoded) '$f'];
    } catch (_) {}
    DateTime? date(String column) => row[column] == null
        ? null
        : DateTime.tryParse(row[column] as String);
    return ApiWatch(
      id: row['id'] as String,
      connectionId: row['connection_id'] as String,
      operationName: row['operation_name'] as String,
      title: row['title'] as String,
      params: params,
      idField: row['id_field'] as String?,
      fields: fields,
      intervalMinutes:
          (row['interval_minutes'] as int?) ?? defaultIntervalMinutes,
      enabled: (row['enabled'] as int? ?? 1) == 1,
      lastCheckedAt: date('last_checked_at'),
      lastError: row['last_error'] as String?,
      createdAt: DateTime.parse(row['created_at'] as String),
      updatedAt: DateTime.parse(row['updated_at'] as String),
    );
  }

  Map<String, Object?> toAgentJson({String? connectionName}) => {
        'id': id,
        'title': title,
        'connection': ?connectionName,
        'operation': operationName,
        if (params.isNotEmpty) 'params': params,
        if (idField != null) 'id_field': idField,
        if (fields.isNotEmpty) 'fields': fields,
        'interval_minutes': intervalMinutes,
        'enabled': enabled,
        if (lastCheckedAt != null)
          'last_checked_at': lastCheckedAt!.toIso8601String(),
        if (lastError != null) 'last_error': lastError,
      };
}

/// One check of a watch, reduced to what the next check needs: each
/// record's id, a hash of its watched fields, and the fields themselves.
class ApiSnapshot {
  const ApiSnapshot({
    required this.id,
    required this.watchId,
    required this.takenAt,
    required this.items,
    this.metrics = const {},
    this.truncated = false,
  });

  final String id;
  final String watchId;
  final DateTime takenAt;

  /// Record id -> watched fields (with `_hash`).
  final Map<String, Map<String, Object?>> items;

  /// Count, plus the sum of every numeric watched field.
  final Map<String, num> metrics;
  final bool truncated;

  int get count => items.length;

  Map<String, Object?> toRow() => {
        'id': id,
        'watch_id': watchId,
        'taken_at': takenAt.toIso8601String(),
        'item_count': items.length,
        'items_json': jsonEncode(items),
        'metrics_json': jsonEncode(metrics),
        'truncated': truncated ? 1 : 0,
      };

  factory ApiSnapshot.fromRow(Map<String, Object?> row) {
    var items = <String, Map<String, Object?>>{};
    var metrics = <String, num>{};
    try {
      final decoded = jsonDecode(row['items_json'] as String);
      if (decoded is Map) {
        items = {
          for (final e in decoded.entries)
            '${e.key}': (e.value as Map).cast<String, Object?>(),
        };
      }
    } catch (_) {}
    try {
      final decoded = jsonDecode(row['metrics_json'] as String? ?? '{}');
      if (decoded is Map) {
        metrics = {
          for (final e in decoded.entries)
            if (e.value is num) '${e.key}': e.value as num,
        };
      }
    } catch (_) {}
    return ApiSnapshot(
      id: row['id'] as String,
      watchId: row['watch_id'] as String,
      takenAt: DateTime.parse(row['taken_at'] as String),
      items: items,
      metrics: metrics,
      truncated: (row['truncated'] as int? ?? 0) == 1,
    );
  }
}
