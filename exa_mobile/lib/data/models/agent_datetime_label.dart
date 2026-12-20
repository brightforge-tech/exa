import 'package:clock/clock.dart';
import 'package:intl/intl.dart';

/// Renders a datetime the way the agent should repeat it back to the user.
///
/// Every scheduling field the model reads is also emitted as one of these
/// labels next to its ISO value. The ISO string is what tools consume; the
/// label is what the model quotes.
///
/// This exists because smaller local models cannot reliably answer "what
/// weekday is 2026-07-30?". Given only the ISO date they guess, and a wrong
/// guess is worse than no weekday at all: a reminder correctly stored for
/// Thursday gets announced as "set for Tuesday", so the confirmation and the
/// Reminders screen disagree and the user cannot tell which one is real.
/// Handing the model the weekday turns a computation into a copy.
///
/// Always in the phone's local time. Events synced from the phone's
/// calendar are stored in UTC, and formatted as stored a 9:00 event was
/// read out as "13:00" - the screens, which convert, showed 9:00.
String agentDateTimeLabel(DateTime value) {
  final local = value.toLocal();
  return DateFormat('EEEE, MMMM d, y').format(local) +
      DateFormat(" 'at' HH:mm").format(local);
}

/// How far [value] is from now in calendar days, said the way a person
/// would: "today", "tomorrow", "3 days ago", "in 2 weeks", "4 months ago".
///
/// The model is handed this rather than asked to subtract dates: asked to
/// judge from the dates alone, it called tasks due in September "not
/// overdue" in December.
String agentRelativeLabel(DateTime value, {DateTime? now}) {
  final at = (now ?? clock.now()).toLocal();
  // Local, like [agentDateTimeLabel]: a UTC evening is the next day there.
  final local = value.toLocal();
  final today = DateTime(at.year, at.month, at.day);
  final day = DateTime(local.year, local.month, local.day);
  final days = day.difference(today).inDays;
  if (days == 0) return 'today';
  if (days == 1) return 'tomorrow';
  if (days == -1) return 'yesterday';
  final n = days.abs();
  final String span;
  if (n < 14) {
    span = '$n days';
  } else if (n < 60) {
    final weeks = (n / 7).round();
    span = '$weeks weeks';
  } else if (n < 730) {
    final months = (n / 30.44).round();
    span = '$months months';
  } else {
    span = '${(n / 365.25).round()} years';
  }
  return days > 0 ? 'in $span' : '$span ago';
}

/// Date-only variant, for fields with no meaningful time component.
String agentDateLabel(DateTime value) =>
    DateFormat('EEEE, MMMM d, y').format(value.toLocal());

/// The next [days] calendar days as `Weekday = ISO date` lines.
///
/// Resolving "remind me Tuesday" into a date is the same weekday arithmetic
/// in the other direction, and just as unreliable. Listing the mapping turns
/// that into a lookup too, which is the difference between a reminder landing
/// on the day the user asked for and landing two days late.
String upcomingWeekdayMap(DateTime from, {int days = 7}) {
  final buffer = StringBuffer();
  for (var offset = 0; offset < days; offset++) {
    final day = DateTime(from.year, from.month, from.day + offset);
    final name = DateFormat('EEEE').format(day);
    final iso = DateFormat('yyyy-MM-dd').format(day);
    final suffix = switch (offset) {
      0 => ' (today)',
      1 => ' (tomorrow)',
      _ => '',
    };
    buffer.writeln('  $name = $iso$suffix');
  }
  return buffer.toString().trimRight();
}
