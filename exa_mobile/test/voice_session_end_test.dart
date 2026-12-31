import 'package:exa_mobile/features/voice/voice_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ways of saying goodbye end the session; requests do not', () {
    for (final bye in [
      'No goodbye', 'Exit', 'Exit.', 'Okay bye Exa', 'goodbye for now',
      "I'm done", "No, that's all, thanks", 'see you later', 'Bye bye', 'The No goodbye',
    ]) {
      expect(voiceSessionEnd.hasMatch(bye), isTrue, reason: bye);
    }
    for (final ask in [
      'say goodbye to Flo', 'exit the meeting at 3', 'The', 'no',
      'end the meeting at five',
    ]) {
      expect(voiceSessionEnd.hasMatch(ask), isFalse, reason: ask);
    }
    expect(isFragment('The'), isTrue);
    expect(isFragment('um the'), isTrue);
    expect(isFragment('the laptop'), isFalse);
    expect(isFragment('no'), isFalse);
  });
}
