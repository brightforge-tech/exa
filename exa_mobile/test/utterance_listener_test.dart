import 'package:exa_mobile/services/voice/utterance_listener.dart';
import 'package:flutter_test/flutter_test.dart';

/// A recogniser that behaves like Android's: each session ends at the
/// first pause, with whatever it heard marked final.
class FakeRecognizer implements RecognizerPort, RecognizerCleanup {
  bool _listening = false;
  void Function(String, bool)? _onWords;
  int starts = 0;
  int finishes = 0;

  @override
  bool get isListening => _listening;

  @override
  Future<void> start(void Function(String words, bool isFinal) onWords) async {
    starts++;
    _listening = true;
    _onWords = onWords;
  }

  @override
  Future<void> stop() async => _listening = false;

  @override
  Future<void> finish() async => finishes++;

  void hear(String words) => _onWords?.call(words, false);

  /// The engine's own end-of-session at a short pause.
  void pause(String finalWords) {
    _onWords?.call(finalWords, true);
    _listening = false;
  }
}

class SettlingRecognizer extends FakeRecognizer implements RecognizerSettle {
  int settled = 0;
  @override
  void settle() => settled++;
}

UtteranceListener listener(FakeRecognizer r) => UtteranceListener(
  r,
  endSilence: const Duration(milliseconds: 400),
  noSpeech: const Duration(milliseconds: 600),
  maxLength: const Duration(seconds: 5),
  pollEvery: const Duration(milliseconds: 20),
  restartAfter: const Duration(milliseconds: 20),
);

Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  test('a pause mid-sentence does not end the turn', () async {
    final r = FakeRecognizer();
    final heard = listener(r).listen();
    await wait(30);
    r.hear('remind me to call');
    await wait(50);
    // The engine gives up at a breath - this used to end the turn.
    r.pause('remind me to call');
    await wait(150);
    expect(r.starts, greaterThan(1), reason: 'the session is restarted');
    r.hear('Sam tomorrow at nine');
    await wait(50);
    r.pause('Sam tomorrow at nine');
    expect(await heard, 'remind me to call Sam tomorrow at nine');
  });

  test('the turn ends after real silence', () async {
    final r = FakeRecognizer();
    final watch = Stopwatch()..start();
    final heard = listener(r).listen();
    await wait(30);
    r.hear('what is on today');
    expect(await heard, 'what is on today');
    expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(400));
  });

  test('saying nothing returns nothing', () async {
    final r = FakeRecognizer();
    expect(await listener(r).listen(), isNull);
  });

  test('words grow as they are heard', () async {
    final r = FakeRecognizer();
    final seen = <String>[];
    final heard = listener(r).listen(onWords: seen.add);
    await wait(30);
    r.hear('add');
    r.hear('add milk');
    r.pause('add milk');
    await wait(100);
    r.hear('and eggs');
    await heard;
    expect(seen, ['add', 'add milk', 'add milk', 'add milk and eggs']);
  });

  test('cancel ends the turn at once and discards it', () async {
    final r = FakeRecognizer();
    final l = listener(r);
    final heard = l.listen();
    await wait(30);
    r.hear('never mind this');
    l.cancel();
    expect(await heard, isNull);
    expect(r.finishes, 1);
  });

  test('port finish releases after the engine stopped itself', () async {
    final r = FakeRecognizer();
    final heard = listener(r).listen();
    await wait(30);
    r.pause('done');
    expect(await heard, 'done');
    expect(r.finishes, 1);
  });

  test('a sentence that sounds complete ends before it is final', () async {
    final r = SettlingRecognizer();
    final watch = Stopwatch()..start();
    final heard = listener(r).listen(
      soundsComplete: (t) => t.endsWith('tomorrow'),
      quickSilence: const Duration(milliseconds: 100),
    );
    await wait(30);
    r.hear('what is on');
    await wait(150);
    r.hear('what is on tomorrow');
    expect(await heard, 'what is on tomorrow');
    expect(watch.elapsedMilliseconds, lessThan(450));
    expect(r.settled, 1);
  });

  test('more words cancel an early ending', () async {
    final r = SettlingRecognizer();
    final heard = listener(r).listen(
      soundsComplete: (t) => t.endsWith('tomorrow'),
      quickSilence: const Duration(milliseconds: 150),
    );
    await wait(30);
    r.hear('what is on tomorrow');
    await wait(60);
    r.hear('what is on tomorrow at the office');
    await wait(200);
    r.pause('what is on tomorrow at the office');
    expect(await heard, 'what is on tomorrow at the office');
    expect(r.settled, 0, reason: 'a final leaves nothing on its way');
  });
}
