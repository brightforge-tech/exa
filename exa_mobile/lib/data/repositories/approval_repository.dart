import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:sqflite/sqflite.dart';

import '../database/app_database.dart';
import '../models/approval.dart';

/// The review queue: everything Exa wants to do and has not been allowed to
/// yet.
class ApprovalRepository {
  ApprovalRepository(this._database);

  final AppDatabase _database;

  static const _waiting = "status IN ('pending', 'stale')";

  /// Queues [approval]. False when one with the same dedupe key already
  /// exists in any state: a dismissed proposal is an answer, and asking the
  /// same thing again on the next pass would ignore it.
  Future<bool> propose(Approval approval) async {
    final id = await _database.db.insert(
      'approvals',
      approval.toRow(),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    return id != 0;
  }

  Future<Approval?> getById(String id) async {
    final rows = await _database.db.query(
      'approvals',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : Approval.fromRow(rows.first);
  }

  /// What is waiting for a decision, newest first.
  Future<List<Approval>> listWaiting() async {
    final rows = await _database.db.query(
      'approvals',
      where: _waiting,
      orderBy: 'created_at DESC',
    );
    return rows.map(Approval.fromRow).toList();
  }

  /// Task candidates proposed from saved recordings that still wait for a
  /// yes, newest first. The home panel lists these beside tasks/reminders.
  Future<List<Approval>> waitingRecordingTasks({int limit = 4}) async {
    final rows = await _database.db.query(
      'approvals',
      where: '$_waiting AND source = ? AND signal_kind = ?',
      whereArgs: [Approval.sourceRecording, Approval.recordingTaskKind],
      orderBy: 'created_at DESC',
      limit: limit,
    );
    return rows.map(Approval.fromRow).toList();
  }

  /// Decided ones, for the history under the queue.
  Future<List<Approval>> listDecided({int limit = 30}) async {
    final rows = await _database.db.query(
      'approvals',
      where: 'NOT ($_waiting)',
      orderBy: 'decided_at DESC',
      limit: limit,
    );
    return rows.map(Approval.fromRow).toList();
  }

  Future<int> waitingCount() async {
    final rows = await _database.db.rawQuery(
      'SELECT COUNT(*) AS n FROM approvals WHERE $_waiting',
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// A plan still waiting for [planDate] (YYYY-MM-DD), for the board.
  Future<Approval?> waitingPlanFor(String planDate) async {
    final rows = await _database.db.query(
      'approvals',
      where: '$_waiting AND plan_date = ?',
      whereArgs: [planDate],
      orderBy: 'created_at DESC',
      limit: 1,
    );
    return rows.isEmpty ? null : Approval.fromRow(rows.first);
  }

  /// Takes a waiting approval for running. One update guarded on status, so
  /// two taps - or the screen and a notification - cannot both run it.
  Future<bool> claimForRun(String id) async {
    final changed = await _database.db.update(
      'approvals',
      {'status': Approval.statusRunning},
      where: 'id = ? AND $_waiting',
      whereArgs: [id],
    );
    return changed == 1;
  }

  Future<void> finish(
    String id, {
    required bool success,
    required List<Map<String, Object?>> result,
    String? error,
  }) => _database.db.update(
    'approvals',
    {
      'status': success ? Approval.statusDone : Approval.statusFailed,
      'result_json': jsonEncode(result),
      'error_message': error,
      'decided_at': clock.now().toIso8601String(),
    },
    where: 'id = ?',
    whereArgs: [id],
  );

  Future<bool> dismiss(String id, {String? reason}) async {
    final changed = await _database.db.update(
      'approvals',
      {
        'status': Approval.statusDismissed,
        'dismiss_reason': reason,
        'decided_at': clock.now().toIso8601String(),
      },
      where: 'id = ? AND $_waiting',
      whereArgs: [id],
    );
    return changed == 1;
  }

  /// Closes waiting task proposals for [recordingId] when the user runs the
  /// manual task review for that recording, so they cannot later approve a
  /// duplicate. This is a supersede, not a dismissal, so it does not teach the
  /// proactive layer to mute recording task suggestions.
  Future<int> supersedeRecordingProposals(
    String recordingId, {
    String reason = 'Reviewed manually in the recording',
  }) async {
    final waiting = await listWaiting();
    var closed = 0;
    for (final approval in waiting) {
      if (approval.source != Approval.sourceRecording) continue;
      final refs = approval.refs['recordings'];
      if (refs == null || !refs.contains(recordingId)) continue;
      final changed = await _database.db.update(
        'approvals',
        {
          'status': Approval.statusDismissed,
          'dismiss_reason': reason,
          'decided_at': clock.now().toIso8601String(),
        },
        where: 'id = ? AND $_waiting',
        whereArgs: [approval.id],
      );
      if (changed == 1) closed++;
    }
    return closed;
  }

  /// Marks waiting approvals whose time has passed (a plan for a day that is
  /// over) as expired.
  Future<int> expireDue() => _database.db.update(
    'approvals',
    {
      'status': Approval.statusExpired,
      'decided_at': clock.now().toIso8601String(),
    },
    where: '$_waiting AND expires_at IS NOT NULL AND expires_at <= ?',
    whereArgs: [clock.now().toIso8601String()],
  );

  /// Marks pending approvals stale when [isStale] says the facts behind them
  /// stopped being true.
  Future<int> markStaleWhere(bool Function(Approval approval) isStale) async {
    var count = 0;
    final rows = await _database.db.query(
      'approvals',
      where: 'status = ?',
      whereArgs: [Approval.statusPending],
    );
    for (final approval in rows.map(Approval.fromRow)) {
      if (!isStale(approval)) continue;
      await _database.db.update(
        'approvals',
        {'status': Approval.statusStale},
        where: 'id = ? AND status = ?',
        whereArgs: [approval.id, Approval.statusPending],
      );
      count++;
    }
    return count;
  }

  /// Waiting approvals nobody has been told about yet.
  Future<List<Approval>> unnotified() async {
    final rows = await _database.db.query(
      'approvals',
      where: "status = 'pending' AND notified_at IS NULL",
      orderBy: 'created_at ASC',
    );
    return rows.map(Approval.fromRow).toList();
  }

  Future<void> markNotified(Iterable<String> ids) async {
    final now = clock.now().toIso8601String();
    for (final id in ids) {
      await _database.db.update(
        'approvals',
        {'notified_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
    }
  }

  /// How the user decided on proposals from signals of [signalKind] since
  /// [since].
  Future<({int dismissed, int approved})> decisions(
    String signalKind,
    DateTime since,
  ) async {
    final rows = await _database.db.rawQuery(
      'SELECT status, COUNT(*) AS n FROM approvals '
      'WHERE signal_kind = ? AND decided_at >= ? GROUP BY status',
      [signalKind, since.toIso8601String()],
    );
    var dismissed = 0;
    var approved = 0;
    for (final row in rows) {
      final n = (row['n'] as int?) ?? 0;
      if (row['status'] == Approval.statusDismissed) dismissed += n;
      if (row['status'] == Approval.statusDone ||
          row['status'] == Approval.statusFailed) {
        approved += n;
      }
    }
    return (dismissed: dismissed, approved: approved);
  }
}
