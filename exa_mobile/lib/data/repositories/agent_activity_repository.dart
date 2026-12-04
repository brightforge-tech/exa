import 'dart:async';

import 'package:clock/clock.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';

/// Where an agent turn came from. Recorded on the claim so "what is Exa busy
/// with?" has an answer on the Reliability screen, and so the idle check can
/// tell a person's turn from a scheduled one.
class ActivitySurface {
  ActivitySurface._();

  /// A turn someone is waiting on: the chat screen, the overlay, voice.
  static const interactive = 'interactive';

  /// A scheduled job's turn. Also busy - the thinking pass must not compete
  /// with a job for the model - but nobody is watching it.
  static const scheduled = 'scheduled';

  /// The thinking pass itself. Never counts as busy: it is the thing asking.
  static const brain = 'brain';
}

/// One claim on "Exa is doing something", as stored.
class ActivityClaim {
  const ActivityClaim({
    required this.id,
    required this.surface,
    required this.startedAt,
    required this.leaseUntil,
    this.detail,
  });

  final String id;
  final String surface;
  final DateTime startedAt;
  final DateTime leaseUntil;
  final String? detail;

  factory ActivityClaim.fromRow(Map<String, Object?> row) => ActivityClaim(
        id: row['id'] as String,
        surface: row['surface'] as String,
        startedAt: DateTime.parse(row['started_at'] as String),
        leaseUntil: DateTime.parse(row['lease_until'] as String),
        detail: row['detail'] as String?,
      );
}

/// Durable "is Exa busy?" across isolates.
///
/// The chat screen, the overlay and the voice session each keep their own
/// in-memory `sending` flag, and the background isolate that would like to
/// think while nobody needs the model can see none of them. A row here can be
/// seen by every isolate that opens the database.
///
/// Every claim is **leased**, never just set: a turn killed mid-flight (the
/// process dies, Android stops the worker) cannot clear its own row, and a
/// flag that outlives its turn would stop Exa thinking forever. A live turn
/// renews its lease; a dead one lapses on its own.
class AgentActivityRepository {
  AgentActivityRepository(this._database);

  final AppDatabase _database;
  static const _uuid = Uuid();

  /// How long a claim holds without renewal. Longer than any one model call
  /// on a slow local server, so a turn waiting on the model stays claimed.
  static const lease = Duration(minutes: 15);

  /// How often a running turn renews its claim.
  static const renewEvery = Duration(minutes: 5);

  /// The fixed id of the thinking-pass lock.
  static const brainLockId = 'brain';

  /// Claims "a turn is running" for [surface] and keeps the claim alive
  /// until the returned handle is ended. Never throws: a database that
  /// cannot record the claim costs the thinking pass one wrong guess, which
  /// is far cheaper than failing the user's turn over it.
  Future<ActivityHandle> begin(String surface, {String? detail}) async {
    final id = _uuid.v4();
    try {
      final now = clock.now();
      await _database.db.insert('agent_activity', {
        'id': id,
        'surface': surface,
        'started_at': now.toIso8601String(),
        'lease_until': now.add(lease).toIso8601String(),
        'detail': detail,
      });
    } catch (_) {
      return ActivityHandle._(null, id);
    }
    return ActivityHandle._(this, id);
  }

  Future<void> _renew(String id) async {
    try {
      await _database.db.update(
        'agent_activity',
        {'lease_until': clock.now().add(lease).toIso8601String()},
        where: 'id = ?',
        whereArgs: [id],
      );
    } catch (_) {
      // A missed renewal shortens the claim; the next one restores it.
    }
  }

  Future<void> _end(String id) async {
    try {
      await _database.db
          .delete('agent_activity', where: 'id = ?', whereArgs: [id]);
    } catch (_) {
      // The lease lapses on its own.
    }
  }

  /// Claims that are still live, excluding the thinking pass's own lock.
  /// Lapsed rows are swept on the way: nothing else ever removes the row a
  /// killed turn left behind.
  Future<List<ActivityClaim>> liveClaims({DateTime? now}) async {
    final at = (now ?? clock.now()).toIso8601String();
    try {
      await _database.db.delete('agent_activity',
          where: 'lease_until < ? AND id != ?', whereArgs: [at, brainLockId]);
      final rows = await _database.db.query(
        'agent_activity',
        where: 'lease_until >= ? AND surface != ?',
        whereArgs: [at, ActivitySurface.brain],
        orderBy: 'started_at ASC',
      );
      return rows.map(ActivityClaim.fromRow).toList();
    } catch (_) {
      return const [];
    }
  }

  /// Takes the thinking-pass lock for [holdFor], or returns false when
  /// another isolate holds a live one. One transaction, so two isolates
  /// racing for it cannot both win.
  Future<bool> tryLockBrain({
    Duration holdFor = const Duration(minutes: 20),
    String? detail,
  }) async {
    final now = clock.now();
    try {
      return await _database.criticalWrite((txn) async {
        final rows = await txn.query('agent_activity',
            where: 'id = ?', whereArgs: [brainLockId], limit: 1);
        if (rows.isNotEmpty) {
          final until = DateTime.tryParse('${rows.first['lease_until']}');
          if (until != null && until.isAfter(now)) return false;
          await txn.delete('agent_activity',
              where: 'id = ?', whereArgs: [brainLockId]);
        }
        await txn.insert('agent_activity', {
          'id': brainLockId,
          'surface': ActivitySurface.brain,
          'started_at': now.toIso8601String(),
          'lease_until': now.add(holdFor).toIso8601String(),
          'detail': detail,
        });
        return true;
      });
    } catch (_) {
      return false;
    }
  }

  Future<void> unlockBrain() => _end(brainLockId);
}

/// A live claim. [end] it when the turn finishes, whatever way it finishes.
class ActivityHandle {
  ActivityHandle._(this._repository, this.id) {
    final repository = _repository;
    if (repository != null) {
      _timer = Timer.periodic(
          AgentActivityRepository.renewEvery, (_) => repository._renew(id));
    }
  }

  final AgentActivityRepository? _repository;
  final String id;
  Timer? _timer;
  var _ended = false;

  Future<void> end() async {
    if (_ended) return;
    _ended = true;
    _timer?.cancel();
    await _repository?._end(id);
  }
}
