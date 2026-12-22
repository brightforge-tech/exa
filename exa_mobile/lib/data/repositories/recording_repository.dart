import 'package:sqflite/sqflite.dart';

import '../database/app_database.dart';
import '../models/recording.dart';

/// Stores saved recordings and their optional transcription state.
///
/// File ownership sits one level up in `RecordingIngestService`: this
/// repository only manages rows, so deleting a row never unlinks a file that
/// a caller still needs to inspect (the service checks references first).
class RecordingRepository {
  RecordingRepository(this._database);

  final AppDatabase _database;

  /// Inserts [recording], returning false when a row with the same id or
  /// origin_ref already exists. The partial unique index on origin_ref makes
  /// concurrent spool drains / voice-note imports idempotent.
  Future<bool> add(Recording recording) async {
    final rowId = await _database.db.insert(
      'recordings',
      recording.toRow(),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    return rowId != 0;
  }

  Future<Recording?> get(String id) async {
    final rows = await _database.db.query(
      'recordings',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : Recording.fromRow(rows.first);
  }

  Future<Recording?> getByOriginRef(String originRef) async {
    final rows = await _database.db.query(
      'recordings',
      where: 'origin_ref = ?',
      whereArgs: [originRef],
      limit: 1,
    );
    return rows.isEmpty ? null : Recording.fromRow(rows.first);
  }

  /// Newest-started first; `created_at` breaks same-timestamp ties so a paged
  /// list is deterministic.
  Future<List<Recording>> list({int limit = 200}) async {
    final rows = await _database.db.query(
      'recordings',
      orderBy: 'started_at DESC, created_at DESC',
      limit: limit,
    );
    return rows.map(Recording.fromRow).toList();
  }

  Future<int> unseenCount() async {
    final rows = await _database.db.rawQuery(
      'SELECT COUNT(*) AS c FROM recordings WHERE seen_at IS NULL',
    );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  /// Voice-note recordings that still have no transcript while their origin
  /// media may have gained one since import (the background chat-sync pass
  /// transcribes captured voice notes independently).
  Future<List<Recording>> voiceNotesAwaitingTranscript() async {
    final rows = await _database.db.query(
      'recordings',
      where:
          'source = ? AND origin_ref IS NOT NULL '
          'AND transcript_status IN (?, ?)',
      whereArgs: [
        Recording.sourceVoiceNote,
        Recording.statusNone,
        Recording.statusFailed,
      ],
      orderBy: 'created_at ASC, id ASC',
    );
    return rows.map(Recording.fromRow).toList();
  }

  /// Saved recordings that have never had a transcription attempt, oldest
  /// first so a growing library drains predictably.
  Future<List<Recording>> recordingsAwaitingTranscription({
    int limit = 3,
  }) async {
    final rows = await _database.db.query(
      'recordings',
      where: 'transcript_status = ?',
      whereArgs: [Recording.statusNone],
      orderBy: 'started_at ASC, created_at ASC, id ASC',
      limit: limit,
    );
    return rows.map(Recording.fromRow).toList();
  }

  /// Recordings with usable text whose automatic task extraction has not run.
  Future<List<Recording>> recordingsAwaitingTaskExtraction({
    int limit = 3,
  }) async {
    final rows = await _database.db.query(
      'recordings',
      where: 'transcript_status = ? AND task_status = ?',
      whereArgs: [Recording.statusDone, Recording.taskNone],
      orderBy: 'started_at ASC, created_at ASC, id ASC',
      limit: limit,
    );
    return rows.map(Recording.fromRow).toList();
  }

  Future<void> markSeen(String id, {DateTime? at}) async {
    final now = (at ?? DateTime.now()).toIso8601String();
    await _database.db.rawUpdate(
      'UPDATE recordings SET seen_at = COALESCE(seen_at, ?), updated_at = ? '
      'WHERE id = ?',
      [now, now, id],
    );
  }

  Future<void> markNotified(String id, {DateTime? at}) async {
    final now = (at ?? DateTime.now()).toIso8601String();
    await _database.db.update(
      'recordings',
      {'notified_at': now, 'updated_at': now},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Writes one transcription outcome. Only `done` keeps text; every other
  /// state clears it so status and text can never disagree. New transcription
  /// text queues automatic task extraction again.
  Future<void> recordTranscription(
    String id, {
    String? text,
    required String status,
    String? error,
    String? transcriptId,
  }) async {
    final now = DateTime.now().toIso8601String();
    final done = status == Recording.statusDone;
    await _database.db.update(
      'recordings',
      {
        'transcript_text': done ? text?.trim() : null,
        'transcript_status': status,
        'transcript_error': done ? null : error,
        'transcript_id': ?transcriptId,
        'task_status': Recording.taskNone,
        'task_error': null,
        'updated_at': now,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Stores one automatic task-extraction outcome without touching the
  /// transcript or its editable document link.
  Future<void> markTaskExtraction(
    String id, {
    required String status,
    String? error,
  }) async {
    final now = DateTime.now().toIso8601String();
    await _database.db.update(
      'recordings',
      {
        'task_status': status,
        'task_error': status == Recording.taskFailed ? error : null,
        'updated_at': now,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> linkTranscript(String id, String transcriptId) async {
    await _database.db.update(
      'recordings',
      {
        'transcript_id': transcriptId,
        'updated_at': DateTime.now().toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<bool> delete(String id) async {
    final count = await _database.db.delete(
      'recordings',
      where: 'id = ?',
      whereArgs: [id],
    );
    return count > 0;
  }

  /// Number of rows still pointing at [audioPath]. Used before unlinking a
  /// file so two rows sharing a path never destroy each other's audio.
  Future<int> countByAudioPath(String audioPath) async {
    final rows = await _database.db.rawQuery(
      'SELECT COUNT(*) AS c FROM recordings WHERE audio_path = ?',
      [audioPath],
    );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  /// Stable notification id for a Dart-posted recording alert (FNV-1a over
  /// the row id), kept in a high range so it can never collide with the
  /// low native recording notification ids.
  static int stableNotificationId(String id) {
    var hash = 0x811c9dc5;
    for (final unit in id.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return 1100000 + (hash & 0x0fffffff);
  }
}
