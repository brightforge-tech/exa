import 'package:clock/clock.dart';
import 'package:intl/intl.dart';

/// Only the current conversation may resolve a bare "actually, tomorrow".
class ScheduleSession {
  static const enabled = bool.fromEnvironment(
    'EXA_INSTANT_SCHEDULE',
    defaultValue: true,
  );
  DateTime? _answeredAt;
  bool _wholeDay = false;

  void reset() => _answeredAt = null;

  /// [request] is what was just answered: a bare "and tomorrow?" after it
  /// asks the same kind of question about another day.
  void answered([NextSchedule? request]) {
    _answeredAt = clock.now();
    _wholeDay = request?.wholeDay ?? false;
  }

  bool get canCorrect {
    final at = _answeredAt;
    if (at == null) return false;
    final elapsed = clock.now().difference(at);
    return !elapsed.isNegative && elapsed < const Duration(minutes: 2);
  }

  NextSchedule? preview(String text) => enabled
      ? NextSchedule.parse(text, followUp: canCorrect, wholeDay: _wholeDay)
      : null;

  NextSchedule? consume(String text) {
    final match = preview(text);
    reset();
    return match;
  }
}

/// Only whole requests. A second intent must reach the normal router.
///
/// Two questions are answered on the phone from the saved schedule, with no
/// model: what is next ("what's next on my schedule") and what is on a day
/// ("what's on my calendar tomorrow", "what do I have on Monday").
class NextSchedule {
  const NextSchedule(this.tomorrow, {this.wholeDay = false, this.weekday});

  final bool tomorrow;

  /// Every event on the day, not just the next one.
  final bool wholeDay;

  /// A named day ([DateTime.monday]..[DateTime.sunday]): the next one, or
  /// today when today is that day.
  final int? weekday;

  static const _weekdays = {
    'monday': DateTime.monday,
    'tuesday': DateTime.tuesday,
    'wednesday': DateTime.wednesday,
    'thursday': DateTime.thursday,
    'friday': DateTime.friday,
    'saturday': DateTime.saturday,
    'sunday': DateTime.sunday,
  };

  static final _question = RegExp(
    r"^(?:what(?:'s|s| is) next on my (?:schedule|calendar)|"
    r"(?:what(?:'s|s| is)|when(?:'s|s| is)) my next (?:calendar |scheduled )?event)"
    r"(?: (today|tomorrow))?$",
  );

  // The day, as said: "today", "tomorrow", "monday", "on monday",
  // "for monday", "this monday".
  static const _day =
      r"(?:(?:on|for|this) )?(today|tomorrow|monday|tuesday|wednesday|"
      r"thursday|friday|saturday|sunday)";
  static const _cal = r"(?:calendar|schedule|agenda)";

  static final _dayQuestions = [
    // what's on my calendar (tomorrow)
    RegExp("^what(?:'s|s| is) on my $_cal(?: $_day)?\$"),
    // what's my schedule (for) tomorrow / what does my calendar look like
    RegExp("^what(?:'s|s| is) my $_cal(?: $_day)?\$"),
    RegExp("^what does my (?:$_cal|day) look like(?: $_day)?\$"),
    // what's on (for) tomorrow / what's on monday
    RegExp("^what(?:'s|s| is) on $_day\$"),
    // what's on today's / tomorrow's / monday's calendar
    RegExp("^what(?:'s|s| is) on (today|tomorrow|monday|tuesday|wednesday|"
        "thursday|friday|saturday|sunday)(?:'s|s) $_cal\$"),
    // do I have anything (on my calendar|scheduled) tomorrow
    RegExp("^do i have anything(?: on my $_cal| scheduled)? $_day\$"),
    // what's on the calendar (for) tomorrow
    RegExp("^what(?:'s|s| is) on the $_cal(?: $_day)?\$"),
  ];

  static final _correction = RegExp(
    r"^(?:(?:actually|no|i meant|what about|how about|and) )?"
    r"(?:(?:on|for) )?(today|tomorrow|monday|tuesday|wednesday|thursday|"
    r"friday|saturday|sunday)(?: instead)?$",
  );

  static NextSchedule? parse(String text,
      {required bool followUp, bool wholeDay = false}) {
    final normalized = text
        .toLowerCase()
        .replaceAll('’', "'")
        .replaceAll(RegExp(r'[,.?!]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .replaceFirst(RegExp(r'^(?:hey|okay|ok) exa '), '');
    final next = _question.firstMatch(normalized);
    if (next != null) return NextSchedule(next[1] == 'tomorrow');
    for (final pattern in _dayQuestions) {
      final match = pattern.firstMatch(normalized);
      if (match != null) return _forDay(match[1], wholeDay: true);
    }
    if (followUp) {
      final match = _correction.firstMatch(normalized);
      if (match != null) return _forDay(match[1], wholeDay: wholeDay);
    }
    return null;
  }

  static NextSchedule _forDay(String? said, {required bool wholeDay}) {
    final weekday = _weekdays[said];
    return NextSchedule(said == 'tomorrow',
        wholeDay: wholeDay, weekday: weekday);
  }

  /// The request in words that [parse] reads back as the same request.
  String get question {
    final name = weekday == null
        ? (tomorrow ? 'tomorrow' : 'today')
        : 'on ${_weekdays.entries.firstWhere((e) => e.value == weekday).key}';
    return wholeDay
        ? "What's on my calendar $name?"
        : 'What is next on my schedule ${tomorrow ? 'tomorrow' : 'today'}?';
  }

  DateTime day(DateTime now) {
    final named = weekday;
    final offset = named != null
        ? (named - now.weekday) % 7
        : (tomorrow ? 1 : 0);
    return DateTime(now.year, now.month, now.day + offset);
  }

  /// How the day is said back: "today", "tomorrow", "on Monday".
  String spokenDay(DateTime now) {
    final offset = day(now).difference(DateTime(now.year, now.month, now.day));
    final days = (offset.inHours / 24).round();
    if (days == 0) return 'today';
    if (days == 1) return 'tomorrow';
    return 'on ${DateFormat('EEEE', 'en_US').format(day(now))}';
  }

  Map<String, Object?> arguments(DateTime now) {
    final start = day(now);
    // Calendar boundaries, including days with a daylight-saving transition.
    return {
      'from': start.toIso8601String(),
      'to': DateTime(start.year, start.month, start.day + 1).toIso8601String(),
    };
  }

  /// Only events from the audited list_schedule result. Reminders and
  /// events already in progress are not future starts.
  ({String text, String? eventId})? render(Object? data, DateTime now) {
    if (data is! Map || data['events'] is! List) return null;
    if (wholeDay) return _renderDay(data['events'] as List, now);
    final start = day(now);
    final end = DateTime(start.year, start.month, start.day + 1);
    DateTime? next;
    final titles = <String>[];
    String? id;
    for (final item in data['events'] as List) {
      if (item is! Map || item['title'] is! String) return null;
      final time = DateTime.tryParse(item['start_at'].toString())?.toLocal();
      if (time == null) return null;
      if (time.isBefore(now) || time.isBefore(start) || !time.isBefore(end)) {
        continue;
      }
      if (next == null || time.isBefore(next)) {
        next = time;
        titles.clear();
      }
      if (time.isAtSameMomentAs(next)) {
        titles.add(
          (item['title'] as String).replaceAll(RegExp(r'\s+'), ' ').trim(),
        );
        id = item['id'] as String?;
      }
    }
    final when = spokenDay(now);
    if (next == null) {
      return (
        text: 'Your saved schedule has no upcoming events $when.',
        eventId: null,
      );
    }
    final time = DateFormat('h:mm a', 'en_US').format(next);
    final names = titles.take(2).join(' and ');
    final count = titles.length - 2;
    final more = count > 0 ? ' and $count more' : '';
    return (
      text: '$names$more at $time $when on your saved schedule.',
      eventId: titles.length == 1 ? id : null,
    );
  }

  /// Every event starting on the day, in order, the way it is said:
  /// "Tomorrow you have Team B Cleaning from 9 AM to 12 PM."
  ({String text, String? eventId})? _renderDay(List events, DateTime now) {
    final start = day(now);
    final end = DateTime(start.year, start.month, start.day + 1);
    final found = <({DateTime at, DateTime? until, String title, String? id})>[];
    for (final item in events) {
      if (item is! Map || item['title'] is! String) return null;
      final at = DateTime.tryParse(item['start_at'].toString())?.toLocal();
      if (at == null) return null;
      if (at.isBefore(start) || !at.isBefore(end)) continue;
      final until = item['end_at'] == null
          ? null
          : DateTime.tryParse(item['end_at'].toString())?.toLocal();
      found.add((
        at: at,
        until: until,
        title: (item['title'] as String).replaceAll(RegExp(r'\s+'), ' ').trim(),
        id: item['id'] as String?,
      ));
    }
    found.sort((a, b) => a.at.compareTo(b.at));
    final when = spokenDay(now);
    final lead = when[0].toUpperCase() + when.substring(1);
    if (found.isEmpty) {
      return (text: 'Your calendar is clear $when.', eventId: null);
    }
    final parts = [
      for (final e in found) '${e.title} ${_spokenTimes(e.at, e.until)}',
    ];
    final String list;
    if (parts.length == 1) {
      list = parts.single;
    } else {
      list = '${parts.length} things: '
          '${parts.sublist(0, parts.length - 1).join(', ')}, '
          'and ${parts.last}';
    }
    return (
      text: '$lead you have $list.',
      eventId: found.length == 1 ? found.single.id : null,
    );
  }

  /// "at 9 AM", "from 9 AM to 12 PM", "from 1 to 2:30 PM", "all day".
  static String _spokenTimes(DateTime at, DateTime? until) {
    final midnight = at.hour == 0 && at.minute == 0;
    if (midnight &&
        until != null &&
        until.difference(at) >= const Duration(hours: 23)) {
      return 'all day';
    }
    String clock(DateTime t, {bool half = true}) {
      final hour = t.hour % 12 == 0 ? 12 : t.hour % 12;
      final minutes = t.minute == 0 ? '' : ':${t.minute.toString().padLeft(2, '0')}';
      return half ? '$hour$minutes ${t.hour < 12 ? 'AM' : 'PM'}' : '$hour$minutes';
    }
    if (until == null || !until.isAfter(at)) return 'at ${clock(at)}';
    final sameHalf = (at.hour < 12) == (until.hour < 12) &&
        until.day == at.day;
    return 'from ${clock(at, half: !sameHalf)} to ${clock(until)}';
  }
}
