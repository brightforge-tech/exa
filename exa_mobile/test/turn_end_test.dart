import 'package:exa_mobile/services/voice/turn_end.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('whole questions and lookups sound complete', () {
    for (final text in [
      "What's on my calendar tomorrow",
      "What's on my calendar tomorrow?",
      'Did anyone message me',
      'How long is the drive to Arima',
      'Show me my tasks',
      'Can you check my email',
      'Is it going to rain today',
    ]) {
      expect(TurnEnd.complete(text), isTrue, reason: text);
    }
  });

  test('anything open, or that changes something, keeps its full pause', () {
    for (final text in [
      "What's on",
      "What's on my",
      "What's on my calendar on",
      'Do I have anything at five',
      'What is on at 5',
      "What's on my calendar and",
      "What's on my calendar and move the",
      'What I want is a holiday',
      'When I get home',
      'Do not send that email',
      'Remind me to call Flo tomorrow',
      'Text Priya I am running late',
      'Can you delete that task',
      'Can you send Flo the notes',
      'Add milk to my list',
      'Call the dentist',
      'What time is it,',
      '',
    ]) {
      expect(TurnEnd.complete(text), isFalse, reason: text);
    }
  });

  test('a sentence that cannot end there trails off', () {
    for (final text in [
      'Remind me to',
      'Remind me',
      'Text Priya and',
      'Send it to my',
      'Set a meeting for',
      'Um',
    ]) {
      expect(TurnEnd.trailsOff(text), isTrue, reason: text);
    }
    for (final text in [
      "Who's it from",
      'What is that about',
      'Turn the lights on',
      'Remind me to call Flo',
      '',
    ]) {
      expect(TurnEnd.trailsOff(text), isFalse, reason: text);
    }
  });
}
