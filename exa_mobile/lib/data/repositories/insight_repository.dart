import 'package:clock/clock.dart';
import 'package:sqflite/sqflite.dart';

import '../database/app_database.dart';
import '../models/insight.dart';

/// What Exa concluded on its own: observations, suggestions and questions
/// shown in the Today panel until they are dismissed, answered, or stop
/// being true.
class InsightRepository {
  InsightRepository(this._database);

  final AppDatabase _database;

  /// Saves [insight]. False when one with the same dedupe key already
  /// exists, in whatever state - a dismissed insight is not raised again.
  Future<bool> add(Insight insight) async {
    final id = await _database.db.insert('insights', insight.toRow(),
        conflictAlgorithm: ConflictAlgorithm.ignore);
    return id != 0;
  }

  Future<Insight?> getById(String id) async {
    final rows = await _database.db
        .query('insights', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : Insight.fromRow(rows.first);
  }

  /// What the user should still see: high priority first, newest first.
  Future<List<Insight>> listOpen({int limit = 20}) async {
    final now = clock.now().toIso8601String();
    final rows = await _database.db.query(
      'insights',
      where: "status IN ('new', 'seen') "
          'AND (expires_at IS NULL OR expires_at > ?)',
      whereArgs: [now],
      orderBy: "CASE priority WHEN 'high' THEN 0 WHEN 'normal' THEN 1 "
          'ELSE 2 END, created_at DESC',
      limit: limit,
    );
    return rows.map(Insight.fromRow).toList();
  }

  Future<List<Insight>> listRecent({int limit = 50}) async {
    final rows = await _database.db
        .query('insights', orderBy: 'created_at DESC', limit: limit);
    return rows.map(Insight.fromRow).toList();
  }

  Future<void> _setStatus(String id, String status, {String? answer}) =>
      _database.db.update(
        'insights',
        {
          'status': status,
          'answer': ?answer,
          'updated_at': clock.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [id],
      );

  Future<void> markSeen(Iterable<String> ids) async {
    for (final id in ids) {
      await _database.db.update(
        'insights',
        {'status': Insight.statusSeen,
         'updated_at': clock.now().toIso8601String()},
        where: "id = ? AND status = 'new'",
        whereArgs: [id],
      );
    }
  }

  Future<void> dismiss(String id) => _setStatus(id, Insight.statusDismissed);

  Future<void> answer(String id, String answer) =>
      _setStatus(id, Insight.statusAnswered, answer: answer);

  /// Closes every open insight whose facts have all stopped being true.
  /// "Task X is overdue" is noise the moment X is done.
  Future<int> resolveWhere(bool Function(Insight insight) isResolved) async {
    var count = 0;
    for (final insight in await listOpen(limit: 500)) {
      if (insight.signalKeys.isEmpty || !isResolved(insight)) continue;
      await _setStatus(insight.id, Insight.statusResolved);
      count++;
    }
    return count;
  }

  Future<int> expireDue() => _database.db.update(
        'insights',
        {'status': Insight.statusExpired,
         'updated_at': clock.now().toIso8601String()},
        where: "status IN ('new', 'seen') AND expires_at IS NOT NULL "
            'AND expires_at <= ?',
        whereArgs: [clock.now().toIso8601String()],
      );

  /// Insights of [kind] created since [since] - the daily question cap.
  Future<int> countCreatedSince(DateTime since, {String? kind}) async {
    final rows = await _database.db.rawQuery(
      'SELECT COUNT(*) AS n FROM insights WHERE created_at >= ?'
      '${kind == null ? '' : ' AND kind = ?'}',
      [since.toIso8601String(), ?kind],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// How the user has treated insights from signals of [signalKind] since
  /// [since]: dismissed versus answered or still open.
  Future<({int dismissed, int kept})> decisions(
      String signalKind, DateTime since) async {
    final rows = await _database.db.rawQuery(
      'SELECT status, COUNT(*) AS n FROM insights '
      'WHERE signal_kind = ? AND updated_at >= ? GROUP BY status',
      [signalKind, since.toIso8601String()],
    );
    var dismissed = 0;
    var kept = 0;
    for (final row in rows) {
      final n = (row['n'] as int?) ?? 0;
      if (row['status'] == Insight.statusDismissed) {
        dismissed += n;
      } else if (row['status'] == Insight.statusAnswered) {
        kept += n;
      }
    }
    return (dismissed: dismissed, kept: kept);
  }
}
