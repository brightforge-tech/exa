import 'package:exa_mobile/agent/services/early_sentence.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the first sentence counts once the next has begun', () {
    expect(EarlySentence.of('Mars has two moons.'), isNull);
    expect(EarlySentence.of('Mars has two moons. Ph'), 'Mars has two moons.');
    expect(EarlySentence.of('Yes. Mars has two moons. Ph'),
        'Yes. Mars has two moons.');
    expect(EarlySentence.of('Your meeting with Dr. Lee is at 3 p.m. today and'),
        isNull);
    expect(EarlySentence.of('It costs about 3.50 dollars a litre. That'),
        'It costs about 3.50 dollars a litre.');
  });

  test('claims, promises and layout are never said early', () {
    for (final text in [
      "I've sent the message to Flo.",
      'The task has been created for you.',
      'Let me check your calendar first.',
      'Sure, I’ll look that up now.',
      'Checking the weather in Arima.',
      '- Buy milk and some bread.',
      '# Your day at a glance.',
      '{"message": "Hello there."}',
      'Two things\nBuy milk today.',
    ]) {
      expect(EarlySentence.isSafe(text), isFalse, reason: text);
    }
    expect(EarlySentence.isSafe('Mars has two small moons.'), isTrue);
  });

  test('only what is left is said afterwards', () {
    const said = 'Mars has two moons.';
    expect(EarlySentence.remainder('$said They are small.', said),
        'They are small.');
    expect(EarlySentence.remainder('Mars has\ntwo moons.', said), '');
    expect(EarlySentence.remainder('Mars has one moon.', said), isNull);
  });
}
