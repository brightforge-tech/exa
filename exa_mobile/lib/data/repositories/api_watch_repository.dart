import 'package:clock/clock.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../models/api_watch.dart';

/// Watches on connected systems and the snapshots their checks leave.
class ApiWatchRepository {
  ApiWatchRepository(this._database);

  final AppDatabase _database;
  static const _uuid = Uuid();

  /// Snapshots kept per watch. Enough for a week's baseline at the default
  /// hourly interval to be taken from the recent ones; older ones are noise.
  static const keepSnapshots = 30;

  Future<ApiWatch> create({
    required String connectionId,
    required String operationName,
    required String title,
    Map<String, Object?> params = const {},
    String? idField,
    List<String> fields = const [],
    int intervalMinutes = ApiWatch.defaultIntervalMinutes,
  }) async {
    final now = clock.now();
    final watch = ApiWatch(
      id: _uuid.v4(),
      connectionId: connectionId,
      operationName: operationName,
      title: title,
      params: params,
      idField: idField,
      fields: fields,
      intervalMinutes: intervalMinutes < ApiWatch.minIntervalMinutes
          ? ApiWatch.minIntervalMinutes
          : intervalMinutes,
      createdAt: now,
      updatedAt: now,
    );
    await _database.db.insert('api_watches', watch.toRow());
    return watch;
  }

  Future<ApiWatch?> getById(String id) async {
    final rows = await _database.db
        .query('api_watches', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : ApiWatch.fromRow(rows.first);
  }

  Future<List<ApiWatch>> list({String? connectionId}) async {
    final rows = await _database.db.query(
      'api_watches',
      where: connectionId == null ? null : 'connection_id = ?',
      whereArgs: connectionId == null ? null : [connectionId],
      orderBy: 'created_at ASC',
    );
    return rows.map(ApiWatch.fromRow).toList();
  }

  /// An existing watch over the same operation with the same parameters -
  /// proposing or creating it twice would check the same thing twice.
  Future<ApiWatch?> findSame(String connectionId, String operationName,
      Map<String, Object?> params) async {
    final key = _paramsKey(params);
    for (final watch in await list(connectionId: connectionId)) {
      if (watch.operationName == operationName &&
          _paramsKey(watch.params) == key) {
        return watch;
      }
    }
    return null;
  }

  Future<void> setEnabled(String id, bool enabled) => _database.db.update(
        'api_watches',
        {'enabled': enabled ? 1 : 0,
         'updated_at': clock.now().toIso8601String()},
        where: 'id = ?',
        whereArgs: [id],
      );

  Future<bool> delete(String id) async =>
      await _database.db
          .delete('api_watches', where: 'id = ?', whereArgs: [id]) ==
      1;

  Future<void> markChecked(String id, {String? error}) => _database.db.update(
        'api_watches',
        {
          'last_checked_at': clock.now().toIso8601String(),
          'last_error': error,
        },
        where: 'id = ?',
        whereArgs: [id],
      );

  Future<void> saveSnapshot(ApiSnapshot snapshot) async {
    await _database.db.insert('api_snapshots', snapshot.toRow());
    // Keep the newest [keepSnapshots]; everything older goes.
    await _database.db.rawDelete(
      'DELETE FROM api_snapshots WHERE watch_id = ? AND id NOT IN '
      '(SELECT id FROM api_snapshots WHERE watch_id = ? '
      'ORDER BY taken_at DESC LIMIT ?)',
      [snapshot.watchId, snapshot.watchId, keepSnapshots],
    );
  }

  /// The newest [limit] snapshots of [watchId], newest first.
  Future<List<ApiSnapshot>> recentSnapshots(String watchId,
      {int limit = 8}) async {
    final rows = await _database.db.query('api_snapshots',
        where: 'watch_id = ?',
        whereArgs: [watchId],
        orderBy: 'taken_at DESC',
        limit: limit);
    return rows.map(ApiSnapshot.fromRow).toList();
  }

  static String _paramsKey(Map<String, Object?> params) {
    final keys = params.keys.toList()..sort();
    return [for (final k in keys) '$k=${params[k]}'].join('&');
  }
}
