import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../models/brain_signal.dart';

/// What the collectors have noticed, deduplicated by fact.
///
/// Two lifecycles share the table. A **persistent** signal is a state ("this
/// task is overdue"): observed on every pass while it holds, resolved the
/// first pass its collector no longer sees it, reopened if it comes back. An
/// **event** signal ("order #4471 went on hold") happened once and stays
/// until it is handled. Either way the thinking pass only reads what has not
/// been consumed yet, so a fact is thought about once, not once per tick.
class BrainSignalRepository {
  BrainSignalRepository(this._database);

  final AppDatabase _database;
  static const _uuid = Uuid();

  /// How long a resolved signal is kept before it is pruned.
  static const retention = Duration(days: 30);

  /// Records what [source]'s collector sees right now. Every persistent
  /// signal of that source it does not see is resolved. Returns the keys
  /// that are new, or open again after having been resolved.
  Future<List<String>> observe(String source, List<BrainSignal> seen) async {
    final now = clock.now().toIso8601String();
    final fresh = <String>[];
    await _database.criticalWrite((txn) async {
      final existing = {
        for (final row in await txn.query('brain_signals',
            where: 'source = ?', whereArgs: [source]))
          row['signal_key'] as String: row,
      };
      final seenKeys = <String>{};
      for (final signal in seen) {
        seenKeys.add(signal.key);
        final row = existing[signal.key];
        if (row == null) {
          await txn.insert('brain_signals', _row(signal, now),
              conflictAlgorithm: ConflictAlgorithm.ignore);
          fresh.add(signal.key);
          continue;
        }
        final wasResolved = row['resolved_at'] != null;
        await txn.update(
          'brain_signals',
          {
            'title': signal.title,
            'detail': signal.detail,
            'refs_json': jsonEncode(signal.refs),
            'data_json': jsonEncode(signal.data),
            'external_content': signal.externalContent ? 1 : 0,
            'last_seen_at': now,
            // Back after having stopped: it is news again.
            if (wasResolved) 'resolved_at': null,
            if (wasResolved) 'consumed_at': null,
          },
          where: 'signal_key = ?',
          whereArgs: [signal.key],
        );
        if (wasResolved) fresh.add(signal.key);
      }
      for (final entry in existing.entries) {
        final row = entry.value;
        if (seenKeys.contains(entry.key)) continue;
        if ((row['persistent'] as int? ?? 1) != 1) continue;
        if (row['resolved_at'] != null) continue;
        await txn.update('brain_signals', {'resolved_at': now},
            where: 'signal_key = ?', whereArgs: [entry.key]);
      }
    });
    return fresh;
  }

  /// Records a one-off event. Returns false when the same key exists.
  Future<bool> record(BrainSignal event) async {
    final now = clock.now().toIso8601String();
    final id = await _database.db.insert(
      'brain_signals',
      _row(event, now, persistent: false),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    return id != 0;
  }

  /// Open signals nobody has thought about yet, oldest first.
  Future<List<BrainSignal>> unconsumed({int limit = 40}) async {
    final rows = await _database.db.query(
      'brain_signals',
      where: 'resolved_at IS NULL AND consumed_at IS NULL',
      orderBy: 'first_seen_at ASC',
      limit: limit,
    );
    return rows.map(BrainSignal.fromRow).toList();
  }

  /// All open signals, for context: what is still true, consumed or not.
  Future<List<BrainSignal>> open({int limit = 80}) async {
    final rows = await _database.db.query(
      'brain_signals',
      where: 'resolved_at IS NULL',
      orderBy: 'first_seen_at ASC',
      limit: limit,
    );
    return rows.map(BrainSignal.fromRow).toList();
  }

  Future<void> markConsumed(Iterable<String> keys) async {
    final list = keys.toList();
    if (list.isEmpty) return;
    final now = clock.now().toIso8601String();
    await _database.db.update(
      'brain_signals',
      {'consumed_at': now},
      where: 'signal_key IN (${List.filled(list.length, '?').join(',')})',
      whereArgs: list,
    );
    // An event, once handled, is over.
    await _database.db.update(
      'brain_signals',
      {'resolved_at': now},
      where: 'persistent = 0 AND resolved_at IS NULL AND signal_key IN '
          '(${List.filled(list.length, '?').join(',')})',
      whereArgs: list,
    );
  }

  /// Which of [keys] still describe something true. A key with no row at
  /// all is not open.
  Future<Set<String>> openKeys(Iterable<String> keys) async {
    final list = keys.toSet().toList();
    if (list.isEmpty) return const {};
    final rows = await _database.db.query(
      'brain_signals',
      columns: ['signal_key', 'persistent'],
      where: 'resolved_at IS NULL AND signal_key IN '
          '(${List.filled(list.length, '?').join(',')})',
      whereArgs: list,
    );
    return {for (final row in rows) row['signal_key'] as String};
  }

  /// Persistent signals that have resolved, among [keys]. Events are never
  /// in this set: an ERP change being handled does not make a proposal made
  /// about it pointless.
  Future<Set<String>> resolvedPersistentKeys(Iterable<String> keys) async {
    final list = keys.toSet().toList();
    if (list.isEmpty) return const {};
    final rows = await _database.db.query(
      'brain_signals',
      columns: ['signal_key'],
      where: 'persistent = 1 AND resolved_at IS NOT NULL AND signal_key IN '
          '(${List.filled(list.length, '?').join(',')})',
      whereArgs: list,
    );
    return {for (final row in rows) row['signal_key'] as String};
  }

  Future<int> prune() => _database.db.delete(
        'brain_signals',
        where: 'resolved_at IS NOT NULL AND resolved_at < ?',
        whereArgs: [clock.now().subtract(retention).toIso8601String()],
      );

  static Map<String, Object?> _row(BrainSignal signal, String now,
          {bool? persistent}) =>
      {
        'id': _uuid.v4(),
        'signal_key': signal.key,
        'source': signal.source,
        'kind': signal.kind,
        'title': signal.title,
        'detail': signal.detail,
        'refs_json': jsonEncode(signal.refs),
        'data_json': jsonEncode(signal.data),
        'persistent': (persistent ?? signal.persistent) ? 1 : 0,
        'external_content': signal.externalContent ? 1 : 0,
        'first_seen_at': now,
        'last_seen_at': now,
      };
}
