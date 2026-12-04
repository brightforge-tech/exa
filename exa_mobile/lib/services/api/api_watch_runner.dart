import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';

import '../../data/models/api_connection.dart';
import '../../data/models/api_watch.dart';
import '../../data/models/brain_signal.dart';
import '../../data/repositories/api_connection_repository.dart';
import '../../data/repositories/api_watch_repository.dart';
import '../../data/repositories/brain_signal_repository.dart';
import 'api_connector.dart';

/// What changed between two checks of one watch.
class WatchDelta {
  const WatchDelta({
    this.added = const [],
    this.removed = const [],
    this.changed = const [],
    required this.count,
    required this.previousCount,
    this.baseline,
    this.countShifted = false,
    this.metricShifts = const {},
  });

  /// New records, with their watched fields.
  final List<Map<String, Object?>> added;
  final List<Map<String, Object?>> removed;

  /// `{"id": ..., "changes": {"status": {"from": .., "to": ..}}}`.
  final List<Map<String, Object?>> changed;
  final int count;
  final int previousCount;

  /// Median record count over the recent checks, once there are enough of
  /// them to call it a baseline.
  final num? baseline;

  /// The count moved well away from the baseline.
  final bool countShifted;

  /// Watched numeric fields whose total moved well away from their baseline:
  /// `{"amount": {"total": .., "baseline": ..}}`.
  final Map<String, Map<String, num>> metricShifts;

  bool get isEmpty =>
      added.isEmpty &&
      removed.isEmpty &&
      changed.isEmpty &&
      !countShifted &&
      metricShifts.isEmpty;

  /// How many listed records the signal carries. The rest are counted, not
  /// listed - the model needs the shape of a change, not two hundred rows.
  static const listCap = 15;

  Map<String, Object?> toJson() => {
        'count': count,
        'previous_count': previousCount,
        if (baseline != null) 'baseline_count': baseline,
        if (countShifted) 'count_shifted': true,
        if (added.isNotEmpty) 'added_count': added.length,
        if (added.isNotEmpty) 'added': added.take(listCap).toList(),
        if (removed.isNotEmpty) 'removed_count': removed.length,
        if (removed.isNotEmpty) 'removed': removed.take(listCap).toList(),
        if (changed.isNotEmpty) 'changed_count': changed.length,
        if (changed.isNotEmpty) 'changed': changed.take(listCap).toList(),
        if (metricShifts.isNotEmpty) 'metric_shifts': metricShifts,
      };

  /// "3 new, 1 changed, count up from 40 to 52".
  String summary() {
    final parts = <String>[
      if (added.isNotEmpty) '${added.length} new',
      if (changed.isNotEmpty) '${changed.length} changed',
      if (removed.isNotEmpty) '${removed.length} gone',
      if (countShifted && baseline != null)
        'count ${count > baseline! ? 'up' : 'down'} to $count '
            '(usually about ${_round(baseline!)})',
      for (final entry in metricShifts.entries)
        '${entry.key} total ${_round(entry.value['total']!)} '
            '(usually about ${_round(entry.value['baseline']!)})',
    ];
    return parts.join(', ');
  }

  static String _round(num value) =>
      value == value.roundToDouble() ? '${value.round()}' : value.toStringAsFixed(1);
}

/// The pure half of a watch: reading records out of an answer, reducing
/// them to a snapshot, and comparing two snapshots. No I/O, so every rule is
/// pinned by tests rather than by reading.
class ApiWatchDiff {
  const ApiWatchDiff._();

  /// Records per snapshot. A watch over more than this needs a filter
  /// ("open orders only"); the snapshot says it was cut.
  static const maxItems = 2000;

  /// Longest string kept per field. Enough to show a status or a name; a
  /// free-text note is hashed whole but stored cut.
  static const maxFieldChars = 160;

  /// Keys an API commonly wraps its list in.
  static const _listKeys = [
    'data', 'items', 'results', 'records', 'value', 'rows', 'list',
    'entries', 'orders', 'invoices', 'customers', 'products',
  ];

  /// Fields that change on every save without the record meaning anything
  /// different. Ignored when the user has not said which fields matter -
  /// otherwise every record "changes" on every check.
  static final _volatileWord = RegExp(
      r'(updated|modified|changed|timestamp|etag|version|synced|last_?seen)',
      caseSensitive: false);

  /// `created_at`, `createdAt` - but not `format` or `seat`, which is why
  /// this one is case-sensitive.
  static final _timeSuffix = RegExp(r'(_at|At)$');

  static bool _isVolatile(String field) =>
      _volatileWord.hasMatch(field) || _timeSuffix.hasMatch(field);

  /// The records in [body]: the body itself when it is a list, else the
  /// first list of objects under a usual wrapper key, else under any key.
  static List<Map<String, Object?>>? extractItems(Object? body) {
    List<Map<String, Object?>>? asRecords(Object? value) {
      if (value is! List) return null;
      if (value.isEmpty) return const [];
      if (value.every((v) => v is Map)) {
        return [for (final v in value) (v as Map).cast<String, Object?>()];
      }
      return null;
    }

    final direct = asRecords(body);
    if (direct != null) return direct;
    if (body is! Map) return null;
    for (final key in _listKeys) {
      final found = asRecords(body[key]);
      if (found != null) return found;
    }
    for (final value in body.values) {
      final found = asRecords(value);
      if (found != null) return found;
      // One level down: {"data": {"items": [...]}}.
      if (value is Map) {
        for (final inner in value.values) {
          final nested = asRecords(inner);
          if (nested != null) return nested;
        }
      }
    }
    return null;
  }

  /// A field whose value is present and different on every record.
  static String? guessIdField(List<Map<String, Object?>> items) {
    if (items.isEmpty) return null;
    bool identifies(String field) {
      final seen = <String>{};
      for (final item in items) {
        final value = item[field];
        if (value == null || value is Map || value is List) return false;
        if (!seen.add('$value')) return false;
      }
      return true;
    }

    const preferred = [
      'id', 'ID', 'Id', 'uuid', 'number', 'no', 'No', 'code', 'key',
      'reference', 'ref',
    ];
    for (final field in preferred) {
      if (items.first.containsKey(field) && identifies(field)) return field;
    }
    final keys = items.first.keys.where((k) {
      final lower = k.toLowerCase();
      return lower.endsWith('_id') ||
          lower.endsWith('id') ||
          lower.endsWith('number') ||
          lower.endsWith('_no');
    });
    for (final field in keys) {
      if (identifies(field)) return field;
    }
    return null;
  }

  /// Reduces [items] to the snapshot's map: id -> watched fields + `_hash`.
  /// Returns the map and whether records were dropped to fit.
  static (Map<String, Map<String, Object?>>, bool) reduce(
    List<Map<String, Object?>> items, {
    required String idField,
    List<String> fields = const [],
  }) {
    final out = <String, Map<String, Object?>>{};
    var cut = false;
    for (final item in items) {
      if (out.length >= maxItems) {
        cut = true;
        break;
      }
      final id = item[idField];
      if (id == null) continue;
      final watched = <String, Object?>{};
      final keys = fields.isNotEmpty
          ? fields
          : item.keys.where((k) => k != idField && !_isVolatile(k));
      for (final key in keys) {
        final value = item[key];
        if (value is Map || value is List) {
          // Nested values count towards the hash but are not stored.
          watched[key] = '#${_hash(jsonEncode(value)).substring(0, 10)}';
        } else if (value is String && value.length > maxFieldChars) {
          watched[key] = '${value.substring(0, maxFieldChars)}...';
          watched['_${key}_hash'] = _hash(value).substring(0, 10);
        } else {
          watched[key] = value;
        }
      }
      watched['_hash'] = _hash(jsonEncode(_sorted(watched)));
      out['$id'] = watched;
    }
    return (out, cut);
  }

  /// Totals of every numeric [fields] value across the records. Only for
  /// fields the user chose: summing whatever is numeric would total ids.
  static Map<String, num> metrics(
      Map<String, Map<String, Object?>> items, List<String> fields) {
    final totals = <String, num>{'count': items.length};
    for (final field in fields) {
      num total = 0;
      var any = false;
      for (final item in items.values) {
        final value = item[field];
        final number = value is num ? value : num.tryParse('${value ?? ''}');
        if (number != null) {
          total += number;
          any = true;
        }
      }
      if (any) totals[field] = total;
    }
    return totals;
  }

  /// What changed from [previous] to [current]. [history] is the recent
  /// snapshots' metrics, newest first, *excluding* [current]; three or more
  /// make a baseline.
  static WatchDelta diff({
    required Map<String, Map<String, Object?>> previous,
    required Map<String, Map<String, Object?>> current,
    required Map<String, num> currentMetrics,
    List<Map<String, num>> history = const [],
  }) {
    Map<String, Object?> visible(String id, Map<String, Object?> item) => {
          'id': id,
          for (final e in item.entries)
            if (!e.key.startsWith('_')) e.key: e.value,
        };

    final added = [
      for (final e in current.entries)
        if (!previous.containsKey(e.key)) visible(e.key, e.value),
    ];
    final removed = [
      for (final e in previous.entries)
        if (!current.containsKey(e.key)) visible(e.key, e.value),
    ];
    final changed = <Map<String, Object?>>[];
    for (final e in current.entries) {
      final before = previous[e.key];
      if (before == null || before['_hash'] == e.value['_hash']) continue;
      final changes = <String, Object?>{};
      final keys = {...before.keys, ...e.value.keys}
          .where((k) => !k.startsWith('_'));
      for (final key in keys) {
        if ('${before[key]}' != '${e.value[key]}') {
          changes[key] = {'from': before[key], 'to': e.value[key]};
        }
      }
      // A change only in a long field's hidden tail still shows as changed.
      changed.add({'id': e.key, 'changes': changes});
    }

    num? baseline;
    var countShifted = false;
    final shifts = <String, Map<String, num>>{};
    if (history.length >= 3) {
      final recent = history.take(7).toList();
      baseline = _median([for (final m in recent) m['count'] ?? 0]);
      countShifted = _shifted(current.length, baseline);
      for (final entry in currentMetrics.entries) {
        if (entry.key == 'count') continue;
        final past = [
          for (final m in recent)
            if (m[entry.key] != null) m[entry.key]!,
        ];
        if (past.length < 3) continue;
        final median = _median(past);
        if (_shifted(entry.value, median)) {
          shifts[entry.key] = {'total': entry.value, 'baseline': median};
        }
      }
    }
    return WatchDelta(
      added: added,
      removed: removed,
      changed: changed,
      count: current.length,
      previousCount: previous.length,
      baseline: baseline,
      countShifted: countShifted,
      metricShifts: shifts,
    );
  }

  /// Well away from usual: a quarter or more, and at least 3 - so 1 -> 2
  /// orders is not news and 400 -> 410 is not either.
  static bool _shifted(num value, num baseline) {
    final gap = (value - baseline).abs();
    return gap >= 3 && gap >= baseline.abs() * 0.25;
  }

  static num _median(List<num> values) {
    final sorted = [...values]..sort();
    final mid = sorted.length ~/ 2;
    return sorted.length.isOdd
        ? sorted[mid]
        : (sorted[mid - 1] + sorted[mid]) / 2;
  }

  static Map<String, Object?> _sorted(Map<String, Object?> map) {
    final keys = map.keys.toList()..sort();
    return {for (final k in keys) k: map[k]};
  }

  static String _hash(String text) => sha1.convert(utf8.encode(text)).toString();
}

/// The result of checking one watch.
class WatchCheckResult {
  const WatchCheckResult({
    required this.watch,
    this.snapshot,
    this.delta,
    this.error,
    this.firstCheck = false,
    this.signalRecorded = false,
  });

  final ApiWatch watch;
  final ApiSnapshot? snapshot;
  final WatchDelta? delta;
  final String? error;
  final bool firstCheck;
  final bool signalRecorded;

  bool get ok => error == null;
}

/// Checks watches: calls the read operation, snapshots the answer, compares
/// it with the last check in code, and records what changed as a signal for
/// the thinking pass. The model is never asked to compare two answers - it
/// is handed the difference.
class ApiWatchRunner {
  ApiWatchRunner({
    required this.connections,
    required this.watches,
    required this.connector,
    required this.signals,
  });

  final ApiConnectionRepository connections;
  final ApiWatchRepository watches;
  final ApiConnector connector;
  final BrainSignalRepository signals;
  static const _uuid = Uuid();

  /// Signal kinds this runner produces.
  static const kindChange = 'watch_change';
  static const kindStarted = 'watch_started';
  static const kindFailing = 'watch_failing';

  Future<List<ApiWatch>> due() async {
    final now = clock.now();
    return [
      for (final watch in await watches.list())
        if (watch.isDue(now)) watch,
    ];
  }

  Future<WatchCheckResult> check(ApiWatch watch) async {
    Future<WatchCheckResult> fail(String error) async {
      await watches.markChecked(watch.id, error: error);
      await _observeFailure(watch, error);
      return WatchCheckResult(watch: watch, error: error);
    }

    final connection = await connections.getConnection(watch.connectionId);
    if (connection == null || !connection.enabled) {
      return fail('The connected system is missing or switched off.');
    }
    final operation =
        await connections.getOperation(connection.id, watch.operationName);
    if (operation == null || !operation.enabled) {
      return fail("'${watch.operationName}' no longer exists or is switched "
          'off in ${connection.title}.');
    }
    if (operation.effect != ApiEffect.read) {
      // A watch runs unattended on a schedule. Only reads, ever - even if
      // the user later reclassified the operation.
      return fail("'${operation.name}' is no longer a read operation, so "
          'Exa will not call it on its own.');
    }
    String? secret;
    if (connection.authType.needsSecret) {
      try {
        secret = await connections.secrets.read(connection.id);
      } catch (_) {
        return fail('The saved credentials for ${connection.title} could '
            'not be read. Re-enter them in Settings > Business systems.');
      }
    }

    final ApiCallResult result;
    try {
      result = await connector.call(
        connection: connection,
        operation: operation,
        params: watch.params,
        secret: secret,
        fitForModel: false,
      );
    } on ApiCallException catch (e) {
      return fail(e.message);
    } catch (e) {
      return fail('The check failed: $e');
    }
    if (!result.ok) {
      return fail('${connection.title} answered ${result.statusCode}.');
    }
    final items = ApiWatchDiff.extractItems(result.body);
    if (items == null) {
      return fail('The answer has no list of records to watch.');
    }
    final idField = watch.idField ?? ApiWatchDiff.guessIdField(items);
    if (idField == null && items.isNotEmpty) {
      return fail('Could not tell the records apart. Set which field '
          'identifies a record for this watch.');
    }
    final (reduced, cut) = idField == null
        ? (<String, Map<String, Object?>>{}, false)
        : ApiWatchDiff.reduce(items, idField: idField, fields: watch.fields);
    final snapshot = ApiSnapshot(
      id: _uuid.v4(),
      watchId: watch.id,
      takenAt: clock.now(),
      items: reduced,
      metrics: ApiWatchDiff.metrics(reduced, watch.fields),
      truncated: cut || result.truncated,
    );

    final history = await watches.recentSnapshots(watch.id, limit: 8);
    await watches.saveSnapshot(snapshot);
    await watches.markChecked(watch.id);
    // It works again: a failure signal from before is over.
    await signals.observe('watch_health:${watch.id}', const []);

    if (history.isEmpty) {
      final recorded = await signals.record(BrainSignal(
        key: 'watch:${watch.id}:started',
        source: 'watch:${watch.id}',
        kind: kindStarted,
        title: 'Now watching ${watch.title} in ${connection.title}: '
            '${snapshot.count} record${snapshot.count == 1 ? '' : 's'}'
            '${snapshot.truncated ? ' (more than Exa keeps per check)' : ''}.',
        refs: {'api_watch': [watch.id]},
        data: {'count': snapshot.count, 'connection': connection.name},
        persistent: false,
      ));
      return WatchCheckResult(
          watch: watch,
          snapshot: snapshot,
          firstCheck: true,
          signalRecorded: recorded);
    }

    final delta = ApiWatchDiff.diff(
      previous: history.first.items,
      current: snapshot.items,
      currentMetrics: snapshot.metrics,
      history: [for (final s in history) s.metrics],
    );
    if (delta.isEmpty) {
      return WatchCheckResult(watch: watch, snapshot: snapshot, delta: delta);
    }
    final recorded = await signals.record(BrainSignal(
      key: 'watch:${watch.id}:${snapshot.id}',
      source: 'watch:${watch.id}',
      kind: kindChange,
      title: '${watch.title} in ${connection.title}: ${delta.summary()}.',
      refs: {'api_watch': [watch.id]},
      data: {
        'watch': watch.title,
        'connection': connection.name,
        'operation': operation.name,
        'id_field': idField,
        ...delta.toJson(),
      },
      persistent: false,
      // A customer can type into an order note. Unless the user said this
      // system is theirs, what it returns is outside content.
      externalContent: !connection.trusted,
    ));
    return WatchCheckResult(
        watch: watch,
        snapshot: snapshot,
        delta: delta,
        signalRecorded: recorded);
  }

  /// A watch that has failed is a fact worth knowing once - not once per
  /// check. Persistent, so it resolves itself when the watch works again.
  Future<void> _observeFailure(ApiWatch watch, String error) async {
    await signals.observe('watch_health:${watch.id}', [
      BrainSignal(
        key: 'watch_failing:${watch.id}',
        source: 'watch_health:${watch.id}',
        kind: kindFailing,
        title: "Exa could not check '${watch.title}': $error",
        refs: {'api_watch': [watch.id]},
      ),
    ]);
  }
}
