import 'package:clock/clock.dart';

import '../../data/repositories/settings_repository.dart';

/// The user's settings for Exa's proactive side (Settings > Proactive Exa).
/// Stored as plain values in the settings table so every isolate reads the
/// same thing.
class BrainSettings {
  const BrainSettings({
    this.enabled = true,
    this.planDay = true,
    this.planWeek = true,
    this.notify = true,
    this.workStartMinute = 9 * 60,
    this.workEndMinute = 17 * 60 + 30,
    this.idleMinutes = 5,
  });

  static const keyEnabled = 'brain.enabled';
  static const keyPlanDay = 'brain.plan_day';
  static const keyPlanWeek = 'brain.plan_week';
  static const keyNotify = 'brain.notify';
  static const keyWorkStart = 'brain.work_start';
  static const keyWorkEnd = 'brain.work_end';
  static const keyIdleMinutes = 'brain.idle_minutes';
  static const keyLastPass = 'brain.last_pass_at';
  static const mutedPrefix = 'brain.muted.';
  static const surveyedPrefix = 'brain.surveyed.';

  /// Whether Exa thinks on its own at all.
  final bool enabled;

  /// Propose a plan for today each morning, and tomorrow each evening.
  final bool planDay;

  /// Propose a plan for the coming week on Sunday.
  final bool planWeek;

  /// Notify when new actions are waiting for approval.
  final bool notify;

  /// The working day the planner fills, in minutes from midnight.
  final int workStartMinute;
  final int workEndMinute;

  /// How long since the user last wrote to Exa before it counts as idle. A
  /// conversation is more than the turn in flight: the gap between two
  /// questions is not a quiet moment to start thinking in.
  final int idleMinutes;

  int get workMinutes => workEndMinute - workStartMinute;

  static Future<BrainSettings> load(SettingsRepository settings) async {
    bool flag(String? raw, bool fallback) =>
        raw == null ? fallback : raw == 'true';
    final start = _hm(await settings.getValue(keyWorkStart)) ?? 9 * 60;
    var end = _hm(await settings.getValue(keyWorkEnd)) ?? 17 * 60 + 30;
    if (end <= start + 60) end = start + 60;
    final idle = int.tryParse(await settings.getValue(keyIdleMinutes) ?? '');
    return BrainSettings(
      enabled: flag(await settings.getValue(keyEnabled), true),
      planDay: flag(await settings.getValue(keyPlanDay), true),
      planWeek: flag(await settings.getValue(keyPlanWeek), true),
      notify: flag(await settings.getValue(keyNotify), true),
      workStartMinute: start,
      workEndMinute: end,
      idleMinutes: idle == null || idle < 1 ? 5 : idle,
    );
  }

  static Future<void> setFlag(
          SettingsRepository settings, String key, bool value) =>
      settings.setValue(key, value ? 'true' : 'false');

  static Future<void> setWorkHours(
      SettingsRepository settings, int startMinute, int endMinute) async {
    await settings.setValue(keyWorkStart, formatHm(startMinute));
    await settings.setValue(keyWorkEnd, formatHm(endMinute));
  }

  // ----------------------------------------------------- muted kinds --

  /// Signal kinds the user has kept dismissing, and until when they stay
  /// quiet. Learned, so they lapse - a preference inferred from dismissals
  /// is a hypothesis, like an inferred behaviour rule.
  static Future<Map<String, DateTime>> mutedKinds(
      SettingsRepository settings) async {
    final now = clock.now();
    final muted = <String, DateTime>{};
    for (final key in await settings.keysWithPrefix(mutedPrefix)) {
      final until = DateTime.tryParse(await settings.getValue(key) ?? '');
      if (until == null || !until.isAfter(now)) continue;
      muted[key.substring(mutedPrefix.length)] = until;
    }
    return muted;
  }

  static Future<void> mute(
          SettingsRepository settings, String kind, DateTime until) =>
      settings.setValue('$mutedPrefix$kind', until.toIso8601String());

  static Future<void> unmute(SettingsRepository settings, String kind) =>
      settings.removeValue('$mutedPrefix$kind');

  static int? _hm(String? raw) {
    if (raw == null) return null;
    final match = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(raw.trim());
    if (match == null) return null;
    final h = int.parse(match.group(1)!);
    final m = int.parse(match.group(2)!);
    if (h > 23 || m > 59) return null;
    return h * 60 + m;
  }

  static String formatHm(int minute) =>
      '${(minute ~/ 60).toString().padLeft(2, '0')}:'
      '${(minute % 60).toString().padLeft(2, '0')}';
}
