import 'package:exa_mobile/features/transcribe/dictation_engine.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeSpeechToTextDriver implements SpeechToTextDriver {
  bool listening = false;
  bool initResult = true;
  bool failListen = false;
  int listenCount = 0;
  int stopCount = 0;
  int cancelCount = 0;

  void Function(String status)? status;
  void Function()? error;
  void Function(String words, SpeechRecognitionKind kind)? result;

  @override
  bool get isListening => listening;

  @override
  Future<bool> initialize({
    required void Function(String status) onStatus,
    required void Function() onError,
  }) async {
    status = onStatus;
    error = onError;
    return initResult;
  }

  @override
  Future<void> listen(
    void Function(String words, SpeechRecognitionKind kind) onResult,
  ) async {
    listenCount++;
    if (failListen) throw StateError('listen failed');
    listening = true;
    result = onResult;
  }

  @override
  Future<void> stop() async {
    listening = false;
    stopCount++;
  }

  @override
  Future<void> cancel() async {
    cancelCount++;
  }

  void partial(String text) =>
      result?.call(text, SpeechRecognitionKind.partial);

  void intermediate(String text) =>
      result?.call(text, SpeechRecognitionKind.intermediate);

  void finalResult(String text) =>
      result?.call(text, SpeechRecognitionKind.finalResult);

  void finishSession() {
    listening = false;
    status?.call('notListening');
    status?.call('done');
  }

  void emitError() {
    listening = false;
    error?.call();
  }
}

List<String> describe(List<DictationEvent> events) =>
    events.map((e) => '${e is DictationFinal ? 'F' : 'P'}:${e.text}').toList();

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 5));

void main() {
  late FakeSpeechToTextDriver driver;
  late List<DictationEvent> events;
  late DateTime now;
  late SpeechToTextDictationSource source;
  late int failed;

  Future<void> startSource() async {
    driver = FakeSpeechToTextDriver();
    events = [];
    failed = 0;
    now = DateTime(2026, 1, 1, 12);
    source = SpeechToTextDictationSource(
      driver: driver,
      restartDelay: Duration.zero,
      clock: () => now,
    );
    expect(
      await source.start(onEvent: events.add, onFailed: () => failed++),
      isTrue,
    );
  }

  tearDown(() => source.stop());

  test(
    'intermediate finals append and the next partial starts a segment',
    () async {
      await startSource();
      driver.partial('Hello world');
      driver.intermediate('Hello world.');
      driver.partial('Next');
      driver.partial('Next sentence');
      driver.finalResult('Next sentence.');

      expect(describe(events), [
        'P:Hello world',
        'F:Hello world.',
        'P:Next',
        'P:Next sentence',
        'F:Next sentence.',
      ]);
    },
  );

  test('a session ending banks the partial before restarting', () async {
    await startSource();
    driver.partial('First sentence');
    driver.finishSession();

    expect(describe(events), ['P:First sentence', 'F:First sentence']);
    await settle();
    expect(driver.listenCount, 2);

    driver.partial('Second');
    driver.finalResult('Second sentence.');
    expect(describe(events), [
      'P:First sentence',
      'F:First sentence',
      'P:Second',
      'F:Second sentence.',
    ]);
  });

  test('an empty final does not erase the last partial', () async {
    await startSource();
    driver.partial('Still here');
    driver.finalResult('');
    expect(describe(events), ['P:Still here']);

    driver.finishSession();
    expect(describe(events), ['P:Still here', 'F:Still here']);
  });

  test('a divergent hypothesis after a pause banks the old sentence', () async {
    await startSource();
    driver.partial('Old words');
    now = now.add(const Duration(seconds: 2));
    driver.partial('Brand new');

    expect(describe(events), ['P:Old words', 'F:Old words', 'P:Brand new']);
  });

  test(
    'duplicate and cumulative finals do not repeat earlier segments',
    () async {
      await startSource();
      driver.partial('Hello');
      driver.intermediate('Hello');
      driver.finalResult('Hello');
      driver.finalResult('Hello. World.');

      expect(describe(events), ['P:Hello', 'F:Hello', 'F:World.']);
    },
  );

  test('repeated segments and shared opening words are not stripped', () async {
    await startSource();
    driver.partial('Hello');
    driver.intermediate('Hello.');
    // A new utterance may start with the previous final's words.
    driver.partial('Hello world');
    driver.intermediate('Hello world.');
    driver.partial('Yes');
    driver.intermediate('Yes');
    driver.partial('Yes');
    driver.intermediate('Yes');

    expect(describe(events), [
      'P:Hello',
      'F:Hello.',
      'P:Hello world',
      'F:Hello world.',
      'P:Yes',
      'F:Yes',
      'P:Yes',
      'F:Yes',
    ]);
  });

  test('a cumulative final keeps only the unfinalized tail', () async {
    await startSource();
    driver.partial('First');
    driver.intermediate('First.');
    driver.partial('Second');
    driver.finalResult('First. Second.');

    expect(describe(events), ['P:First', 'F:First.', 'P:Second', 'F:Second.']);
  });

  test('a stale final from the previous session is ignored once', () async {
    await startSource();
    driver.partial('Last');
    driver.finishSession();
    await settle();
    expect(driver.listenCount, 2);

    driver.finalResult('Last');
    expect(describe(events), ['P:Last', 'F:Last']);

    // Saying the same thing again starts with a fresh partial, so it counts.
    driver.partial('Last');
    driver.finalResult('Last');
    expect(describe(events), ['P:Last', 'F:Last', 'P:Last', 'F:Last']);
  });

  test(
    'an error restarts and banks the partial before the new session',
    () async {
      await startSource();
      driver.partial('Before error');
      driver.emitError();
      await settle();
      expect(driver.listenCount, 2);

      driver.partial('After error');
      expect(describe(events), [
        'P:Before error',
        'F:Before error',
        'P:After error',
      ]);
    },
  );

  test('stopping ignores late results and stops the driver', () async {
    await startSource();
    driver.partial('Trailing');
    await source.stop();
    driver.finalResult('Late final');
    driver.partial('Late partial');

    expect(describe(events), ['P:Trailing']);
    expect(driver.stopCount, 1);
  });

  test(
    'a synthesized final after stop does not duplicate trailing words',
    () async {
      await startSource();
      driver.partial('Trailing');
      await source.stop();

      events.clear();
      expect(
        await source.start(onEvent: events.add, onFailed: () => failed++),
        isTrue,
      );
      // The plugin's finalTimeout can fire into the next listen session.
      driver.partial('New');
      driver.finalResult('Trailing');
      expect(describe(events), ['P:New']);

      driver.finalResult('New');
      expect(describe(events), ['P:New', 'F:New']);
    },
  );

  test('initialization failure prevents listening', () async {
    await startSource();
    await source.stop();

    driver = FakeSpeechToTextDriver()..initResult = false;
    events = [];
    failed = 0;
    source = SpeechToTextDictationSource(
      driver: driver,
      restartDelay: Duration.zero,
    );
    expect(
      await source.start(onEvent: events.add, onFailed: () => failed++),
      isFalse,
    );
    expect(driver.listenCount, 0);
    expect(events, isEmpty);
  });

  test('repeated listen failures report the engine as failed', () async {
    driver = FakeSpeechToTextDriver()..failListen = true;
    events = [];
    failed = 0;
    source = SpeechToTextDictationSource(
      driver: driver,
      restartDelay: Duration.zero,
    );
    expect(
      await source.start(onEvent: events.add, onFailed: () => failed++),
      isTrue,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(driver.listenCount, 5);
    expect(failed, 1);
  });
}
