import 'package:clock/clock.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';

/// One answer from the fast decision model, as the brain used it.
class SystemOneDecision {
  const SystemOneDecision({
    required this.purpose,
    required this.subject,
    required this.probability,
    this.answer,
    this.applied = false,
    this.model,
    this.latencyMs,
    this.createdAt,
  });

  /// What was asked: see the `purpose*` constants on [FastDecisions].
  final String purpose;

  /// The signal key, task id or insight id it was about.
  final String subject;

  /// The winning option for a choice; null for a yes/no.
  final String? answer;

  /// For a yes/no, the probability of yes; for a choice, of [answer].
  final double probability;

  /// Whether it changed what Exa did, or was only observed.
  final bool applied;
  final String? model;
  final double? latencyMs;
  final DateTime? createdAt;
}

/// The record of what the fast decision model decided, so its thresholds
/// can be checked against what the user actually did.
class SystemOneDecisionRepository {
  SystemOneDecisionRepository(this._database);

  final AppDatabase _database;
  static const _uuid = Uuid();

  /// How long a decision is kept. Long enough to calibrate on.
  static const retention = Duration(days: 120);

  Future<void> record(SystemOneDecision d) =>
      _database.db.insert('system_one_decisions', {
        'id': _uuid.v4(),
        'purpose': d.purpose,
        'subject': d.subject,
        'answer': d.answer,
        'probability': d.probability,
        'applied': d.applied ? 1 : 0,
        'model': d.model,
        'latency_ms': d.latencyMs,
        'created_at': (d.createdAt ?? clock.now()).toIso8601String(),
      });

  Future<List<SystemOneDecision>> list({String? purpose, int limit = 200}) async {
    final rows = await _database.db.query(
      'system_one_decisions',
      where: purpose == null ? null : 'purpose = ?',
      whereArgs: purpose == null ? null : [purpose],
      orderBy: 'created_at DESC',
      limit: limit,
    );
    return [
      for (final r in rows)
        SystemOneDecision(
          purpose: r['purpose'] as String,
          subject: r['subject'] as String,
          answer: r['answer'] as String?,
          probability: (r['probability'] as num).toDouble(),
          applied: (r['applied'] as int? ?? 0) == 1,
          model: r['model'] as String?,
          latencyMs: (r['latency_ms'] as num?)?.toDouble(),
          createdAt: DateTime.tryParse(r['created_at'] as String? ?? ''),
        ),
    ];
  }

  /// Decisions per purpose since [since], and how many of them were applied.
  Future<Map<String, ({int total, int applied})>> countsSince(
      DateTime since) async {
    final rows = await _database.db.rawQuery(
      'SELECT purpose, COUNT(*) AS total, SUM(applied) AS applied '
      'FROM system_one_decisions WHERE created_at >= ? GROUP BY purpose',
      [since.toIso8601String()],
    );
    return {
      for (final r in rows)
        r['purpose'] as String: (
          total: (r['total'] as int?) ?? 0,
          applied: (r['applied'] as int?) ?? 0,
        ),
    };
  }

  Future<int> prune() => _database.db.delete(
        'system_one_decisions',
        where: 'created_at < ?',
        whereArgs: [clock.now().subtract(retention).toIso8601String()],
      );
}
