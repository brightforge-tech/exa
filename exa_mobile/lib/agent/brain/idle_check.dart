import 'package:clock/clock.dart';

import '../../data/database/app_database.dart';
import '../../data/repositories/agent_activity_repository.dart';
import '../../data/repositories/job_repository.dart';

/// Why Exa is not idle, or null when it is.
class BusyReason {
  const BusyReason(this.code, this.message);

  /// `scheduled_run`, `job_due`, `turn_in_progress`, `recent_chat`.
  final String code;
  final String message;

  @override
  String toString() => message;
}

/// Decides whether the thinking pass may run: only when Exa is not
/// processing a scheduled run and the user is not in a conversation.
///
/// Every condition reads the database, never memory, because the pass runs
/// in a background isolate and the things it must yield to - a chat turn on
/// the screen, a job in another worker - live in other isolates.
class BrainIdleCheck {
  BrainIdleCheck(this._database, {AgentActivityRepository? activity})
      : activity = activity ?? AgentActivityRepository(_database),
        _jobs = JobRepository(_database);

  final AppDatabase _database;
  final AgentActivityRepository activity;
  final JobRepository _jobs;

  /// Null when idle; otherwise the first reason Exa is busy.
  ///
  /// [idleMinutes] is the quiet gap required after the user's last message.
  /// [ignoreChat] is for "Think now", where the user asking is the point.
  Future<BusyReason?> busyReason({
    int idleMinutes = 5,
    bool ignoreChat = false,
  }) async {
    final now = clock.now();

    // 1. A scheduled run in flight, in any isolate. Its lease is what proves
    //    it is still running; a run killed mid-flight stops counting when the
    //    lease lapses.
    final leases = await _jobs.liveLeases(now: now);
    if (leases.isNotEmpty) {
      return const BusyReason(
          'scheduled_run', 'A scheduled job is running.');
    }

    // 2. A job that is due. The user's own jobs always go first; thinking
    //    gets what is left of a background wake-up.
    if ((await _jobs.listDue(now: now)).isNotEmpty) {
      return const BusyReason('job_due', 'A scheduled job is due to run.');
    }

    // 3. Any agent turn in flight: chat, overlay, voice, or a job's turn.
    final claims = await activity.liveClaims(now: now);
    final interactive =
        claims.where((c) => c.surface == ActivitySurface.interactive);
    if (claims.isNotEmpty && !(ignoreChat && interactive.length == claims.length)) {
      return claims.any((c) => c.surface == ActivitySurface.scheduled)
          ? const BusyReason('scheduled_run', 'A scheduled job is running.')
          : const BusyReason(
              'turn_in_progress', 'Exa is answering a message.');
    }

    // 4. The user wrote recently. A chat is a conversation, not one turn.
    if (!ignoreChat) {
      final last = await _lastUserMessageAt();
      if (last != null &&
          now.difference(last) < Duration(minutes: idleMinutes)) {
        return const BusyReason(
            'recent_chat', 'You are in the middle of a conversation.');
      }
    }
    return null;
  }

  Future<bool> isIdle({int idleMinutes = 5, bool ignoreChat = false}) async =>
      await busyReason(idleMinutes: idleMinutes, ignoreChat: ignoreChat) ==
      null;

  Future<DateTime?> _lastUserMessageAt() async {
    try {
      final rows = await _database.db.query('chat_messages',
          columns: ['created_at'],
          where: "role = 'user'",
          orderBy: 'created_at DESC',
          limit: 1);
      if (rows.isEmpty) return null;
      return DateTime.tryParse('${rows.first['created_at']}');
    } catch (_) {
      return null;
    }
  }
}
