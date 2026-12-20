import 'package:exa_mobile/agent/orchestrator/local_schedule.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  NextSchedule? parse(String text, {bool followUp = false}) =>
      NextSchedule.parse(text, followUp: followUp);

  // Thursday 31 December 2026.
  final now = DateTime(2026, 12, 31, 14);

  test('whole-day questions, however they are put', () {
    for (final said in [
      "What's on my calendar today?",
      "What's on my calendar?",
      'What is on my schedule for tomorrow?',
      "What's my schedule tomorrow?",
      'What does my day look like tomorrow?',
      "What's on tomorrow's calendar?",
      "What's on for Monday?",
      'Do I have anything on my calendar on Friday?',
      "Hey, Exa. What's on my calendar this Saturday?",
    ]) {
      final request = parse(said);
      expect(request, isNotNull, reason: said);
      expect(request!.wholeDay, isTrue, reason: said);
    }
  });

  test('the day each one means', () {
    expect(parse("What's on my calendar?")!.day(now), DateTime(2026, 12, 31));
    expect(parse("What's on my calendar tomorrow?")!.day(now),
        DateTime(2027, 1, 1));
    expect(parse("What's on my calendar on Monday?")!.day(now),
        DateTime(2027, 1, 4));
    expect(parse("What's on my calendar on Thursday?")!.day(now),
        DateTime(2026, 12, 31), reason: 'today is Thursday');
    expect(parse("What's on my calendar on Monday?")!.spokenDay(now),
        'on Monday');
  });

  test('"what is next" stays the next-event question', () {
    final next = parse("What's next on my schedule?")!;
    expect(next.wholeDay, isFalse);
    expect(parse(next.question)!.wholeDay, isFalse);
  });

  test('anything more than the question goes to the full agent', () {
    for (final said in [
      "What's on my calendar tomorrow and add a task to call Pat",
      'Move what is on my calendar tomorrow',
      'What do I have today?',
      "What's on my mind?",
      'Tuesday',
    ]) {
      expect(parse(said), isNull, reason: said);
    }
  });

  test('a bare day is a follow-up only right after an answer', () {
    expect(parse('And Tuesday?'), isNull);
    final follow = NextSchedule.parse('And Tuesday?',
        followUp: true, wholeDay: true)!;
    expect(follow.wholeDay, isTrue);
    expect(follow.day(now), DateTime(2027, 1, 5));
  });

  test('the spoken question reads back as the same request', () {
    final monday = parse("What's on my calendar on Monday?")!;
    final again = parse(monday.question)!;
    expect(again.wholeDay, isTrue);
    expect(again.day(now), monday.day(now));
  });

  test('times are said the way a person says them', () {
    final day = parse("What's on my calendar today?")!;
    final text = day.render({
      'events': [
        {
          'title': 'Offsite',
          'start_at': DateTime(2026, 12, 31).toIso8601String(),
          'end_at': DateTime(2027, 1, 1).toIso8601String(),
        },
        {
          'title': 'Cleaning',
          'start_at': DateTime(2026, 12, 31, 9).toIso8601String(),
          'end_at': DateTime(2026, 12, 31, 12).toIso8601String(),
        },
        {
          'title': 'Call',
          'start_at': DateTime(2026, 12, 31, 13, 15).toIso8601String(),
          'end_at': DateTime(2026, 12, 31, 14, 30).toIso8601String(),
        },
      ],
    }, now)!.text;
    expect(
        text,
        'Today you have 3 things: Offsite all day, Cleaning from 9 AM to '
        '12 PM, and Call from 1:15 to 2:30 PM.');
  });

  test('an event stored in UTC is said in local time', () {
    final day = parse("What's on my calendar today?")!;
    final local = DateTime(2026, 12, 31, 9);
    final text = day.render({
      'events': [
        {'title': 'Cleaning', 'start_at': local.toUtc().toIso8601String()},
      ],
    }, now)!.text;
    expect(text, 'Today you have Cleaning at 9 AM.');
  });
}
