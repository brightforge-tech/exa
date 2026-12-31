import 'dart:async';

import 'package:exa_mobile/services/voice/native_listening.dart';
import 'package:exa_voice/exa_voice.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late StreamController<AsrEvent> events;
  late NativeListening port;
  late List<int> released;

  AsrEvent word(
    String text, {
    int segment = 0,
    bool end = false,
    int session = 7,
  }) => AsrEvent(session: session, segment: segment, text: text, isFinal: end);

  setUp(() {
    events = StreamController<AsrEvent>(sync: true);
    released = [];
    port = NativeListening(
      7,
      events.stream,
      release: (s) async => released.add(s),
    );
  });

  tearDown(() => port.close());

  test('words said before anyone listens reach the first turn', () async {
    // "Hey Exa, what's next?" while the voice screen is still starting.
    events.add(word("Hey Exa, what's"));
    events.add(word("Hey Exa, what's next on my schedule?", end: true));
    events.add(word('Actually', segment: 1));
    final heard = <(String, bool)>[];
    await port.start((w, f) => heard.add((w, f)));
    expect(heard, [
      ("What's", false),
      ("What's next on my schedule?", true),
      ('Actually', false),
    ]);
    events.add(word('Actually tomorrow', segment: 1, end: true));
    expect(heard.last, ('Actually tomorrow', true));
    expect(port.isListening, isTrue);
  });

  test('speech over an approval prompt cannot answer it', () async {
    // "Should I send it?" plays while the user is already saying "yes".
    events.add(word('yes'));
    port.discard();
    final heard = <String>[];
    await port.start((w, _) => heard.add(w));
    events.add(word('yes', end: true));
    expect(heard, isEmpty);
    events.add(word('yes', segment: 1, end: true));
    expect(heard, ['yes']);
  });

  test('a discard with nothing in progress keeps the next sentence', () async {
    events.add(word('done', end: true));
    port.discard();
    final heard = <String>[];
    await port.start((w, _) => heard.add(w));
    events.add(word('next one', segment: 1));
    expect(heard, ['next one']);
  });

  test('other sessions and stopped listening are kept apart', () async {
    final heard = <String>[];
    await port.start((w, _) => heard.add(w));
    events.add(word('not mine', session: 8));
    expect(heard, isEmpty);
    await port.stop();
    events.add(word('held for later'));
    expect(heard, isEmpty);
    await port.start((w, _) => heard.add(w));
    expect(heard, ['held for later']);
  });

  test('literal dictation can keep a leading wake-like phrase', () async {
    final literalEvents = StreamController<AsrEvent>(sync: true);
    addTearDown(literalEvents.close);
    final literal = NativeListening(9, literalEvents.stream, removeWake: false);
    addTearDown(literal.close);
    final heard = <String>[];
    await literal.start((w, _) => heard.add(w));
    literalEvents.add(
      AsrEvent(
        session: 9,
        segment: 0,
        text: 'Hey Exa, keep these words',
        isFinal: true,
      ),
    );
    expect(heard, ['Hey Exa, keep these words']);
  });

  test('a recogniser that cannot start is reported', () async {
    var failed = false;
    unawaited(port.failed.then((_) => failed = true));
    events.add(const AsrEvent(session: 7, error: true));
    await Future<void>.delayed(Duration.zero);
    expect(failed, isTrue);
  });

  test('closing releases the microphone once', () async {
    await port.close();
    await port.close();
    expect(released, [7]);
    expect(port.isListening, isFalse);
  });

  test('the wake phrase is taken off the front, not out of a sentence', () {
    expect(NativeListening.stripWake("Hey Exa, what's next?"), "What's next?");
    expect(NativeListening.stripWake('Hi Exa add a task'), 'Add a task');
    expect(NativeListening.stripWake('Exa. Stop'), 'Stop');
    // Nemotron runs the two words together when it starts mid-phrase.
    expect(NativeListening.stripWake('Axa remind me to call'), 'Remind me to call');
    expect(NativeListening.stripWake('Hey Exa.'), 'Hey Exa.');
    expect(NativeListening.stripWake('Tell Exa thanks'), 'Tell Exa thanks');
    expect(NativeListening.stripWake('Example task'), 'Example task');
    expect(
      NativeListening.stripWake('hey, what time is it'),
      'hey, what time is it',
    );
  });

  test('a bare wake phrase is a call for attention, not a request', () {
    for (final call in [
      'Hey, Exa',
      'Hey Exa.',
      'hey exa',
      'Okay Exa!',
      'Exa',
    ]) {
      expect(NativeListening.isWakeOnly(call), isTrue, reason: call);
    }
    for (final turn in [
      "Hey Exa, what's next?",
      'Thank you',
      'Example',
      'Tell Exa thanks',
      '',
    ]) {
      expect(NativeListening.isWakeOnly(turn), isFalse, reason: turn);
    }
  });

  test('a settled sentence is not heard again, only what is added', () async {
    final heard = <(String, bool)>[];
    void on(String w, bool f) => heard.add((w, f));
    await port.start(on);
    events.add(word("What's on my calendar"));
    port.settle();
    await port.stop();
    heard.clear();
    // The recogniser's own final, respelled: nothing new.
    events.add(word("What's on my calendar?", end: true));
    await port.start(on);
    expect(heard, isEmpty);
    events.add(word('Actually Friday', segment: 1, end: true));
    expect(heard, [('Actually Friday', true)]);
  });

  test('words added to a settled sentence arrive alone', () async {
    final heard = <(String, bool)>[];
    void on(String w, bool f) => heard.add((w, f));
    await port.start(on);
    events.add(word("What's on my calendar"));
    port.settle();
    await port.stop();
    heard.clear();
    events.add(word("What's on my calendar tomorrow"));
    await port.start(on);
    events.add(word("What's on my calendar, tomorrow morning.", end: true));
    expect(heard, [('tomorrow', false), ('tomorrow morning.', true)]);
  });

  test('settling after a final does not touch the next sentence', () async {
    final heard = <String>[];
    await port.start((w, _) => heard.add(w));
    events.add(word('Show my tasks', end: true));
    port.settle();
    events.add(word('Show my tasks', segment: 1, end: true));
    expect(heard, ['Show my tasks', 'Show my tasks']);
  });
}
