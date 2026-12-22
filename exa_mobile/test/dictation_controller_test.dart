import 'dart:async';

import 'package:exa_mobile/features/transcribe/dictation_controller.dart';
import 'package:exa_mobile/features/transcribe/dictation_engine.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeDictationSource implements DictationSource {
  FakeDictationSource({this.startResult = true});

  bool startResult;
  Completer<void>? startGate;
  bool started = false;
  int stopCount = 0;

  void Function(DictationEvent event)? _onEvent;
  void Function()? _onFailed;

  @override
  Future<bool> start({
    required void Function(DictationEvent event) onEvent,
    required void Function() onFailed,
  }) async {
    _onEvent = onEvent;
    _onFailed = onFailed;
    if (startGate != null) await startGate!.future;
    if (!startResult) return false;
    started = true;
    return true;
  }

  void partial(String text) => _onEvent?.call(DictationPartial(text));
  void finalWords(String text) => _onEvent?.call(DictationFinal(text));
  void fail() => _onFailed?.call();

  @override
  Future<void> stop() async {
    stopCount++;
    started = false;
  }
}

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 5));

void main() {
  test(
    'finished segments append and partials replace only the live words',
    () async {
      final source = FakeDictationSource();
      final controller = DictationController(
        native: () async => source,
        fallback: () async => null,
      );
      addTearDown(controller.dispose);

      await controller.start();
      expect(controller.state.listening, isTrue);

      source.partial('Hello');
      expect(controller.state.fullText, 'Hello');
      source.finalWords('Hello world.');
      expect(controller.state.committed, 'Hello world.');
      expect(controller.state.partial, isEmpty);

      source.partial('Next sentence');
      expect(controller.state.fullText, 'Hello world. Next sentence');
      source.finalWords('Next sentence.');
      expect(controller.state.committed, 'Hello world. Next sentence.');
      expect(controller.state.partial, isEmpty);
    },
  );

  test(
    'stop commits a trailing partial in one listening:false update',
    () async {
      final source = FakeDictationSource();
      final controller = DictationController(
        native: () async => source,
        fallback: () async => null,
      );
      addTearDown(controller.dispose);
      final states = <DictationState>[];
      final sub = controller.stream.listen(states.add);
      addTearDown(sub.cancel);

      await controller.start();
      source.partial('trailing words');
      await controller.stop();
      await Future<void>.delayed(Duration.zero);

      expect(controller.state.listening, isFalse);
      expect(controller.state.committed, 'trailing words');
      expect(controller.state.partial, isEmpty);
      expect(controller.state.fullText, 'trailing words');
      expect(states.last.listening, isFalse);
      expect(states.last.committed, 'trailing words');
      expect(source.stopCount, 1);
    },
  );

  test('manual document text is kept ahead of dictated segments', () async {
    final source = FakeDictationSource();
    final controller = DictationController(
      native: () async => source,
      fallback: () async => null,
    );
    addTearDown(controller.dispose);

    controller.setCommitted('Existing note');
    await controller.start();
    source.finalWords('spoken words');
    expect(controller.state.fullText, 'Existing note spoken words');
  });

  test('native unavailable falls back to platform dictation', () async {
    final fallback = FakeDictationSource();
    final controller = DictationController(
      native: () async => null,
      fallback: () async => fallback,
    );
    addTearDown(controller.dispose);

    await controller.start();
    expect(controller.state.listening, isTrue);
    expect(fallback.started, isTrue);

    fallback.partial('First');
    fallback.finalWords('First sentence.');
    fallback.finalWords('Second sentence.');
    expect(controller.state.committed, 'First sentence. Second sentence.');
    expect(controller.state.error, isNull);
  });

  test('a native start failure releases it and uses the fallback', () async {
    final native = FakeDictationSource()..startResult = false;
    final fallback = FakeDictationSource();
    final controller = DictationController(
      native: () async => native,
      fallback: () async => fallback,
    );
    addTearDown(controller.dispose);

    await controller.start();
    expect(native.stopCount, 1);
    expect(fallback.started, isTrue);
    expect(controller.state.listening, isTrue);

    fallback.finalWords('Fallback works');
    expect(controller.state.committed, 'Fallback works');
  });

  test('native failing mid-session keeps rough words and switches', () async {
    final native = FakeDictationSource();
    final fallback = FakeDictationSource();
    final controller = DictationController(
      native: () async => native,
      fallback: () async => fallback,
    );
    addTearDown(controller.dispose);

    await controller.start();
    native.finalWords('Native sentence.');
    native.partial('rough trailing');
    native.fail();
    await settle();

    expect(controller.state.committed, 'Native sentence. rough trailing');
    expect(controller.state.partial, isEmpty);
    expect(controller.state.listening, isTrue);
    expect(fallback.started, isTrue);
    expect(native.stopCount, greaterThanOrEqualTo(1));

    fallback.finalWords('Fallback sentence.');
    expect(
      controller.state.committed,
      'Native sentence. rough trailing Fallback sentence.',
    );
  });

  test('no usable engine leaves an unavailable error', () async {
    final controller = DictationController(
      native: () async => null,
      fallback: () async => null,
    );
    addTearDown(controller.dispose);

    await controller.start();
    expect(controller.state.listening, isFalse);
    expect(controller.state.available, isFalse);
    expect(controller.state.error, contains('microphone permission'));
  });

  test('fallback failure stops listening with an error', () async {
    final fallback = FakeDictationSource();
    final controller = DictationController(
      native: () async => null,
      fallback: () async => fallback,
    );
    addTearDown(controller.dispose);

    await controller.start();
    fallback.fail();
    await settle();
    expect(controller.state.listening, isFalse);
    expect(controller.state.available, isFalse);
    expect(controller.state.error, contains('stopped unexpectedly'));
  });

  test('stopping while a source is opening still releases it', () async {
    final opening = Completer<DictationSource?>();
    final controller = DictationController(
      native: () => opening.future,
      fallback: () async => null,
    );
    addTearDown(controller.dispose);

    final starting = controller.start();
    expect(controller.state.listening, isTrue);
    await controller.stop();
    expect(controller.state.listening, isFalse);

    final late = FakeDictationSource();
    opening.complete(late);
    await starting;
    expect(late.stopCount, 1);
    expect(late.started, isFalse);
    expect(controller.state.listening, isFalse);
  });

  test('late events after stop are ignored', () async {
    final source = FakeDictationSource();
    final controller = DictationController(
      native: () async => source,
      fallback: () async => null,
    );
    addTearDown(controller.dispose);

    await controller.start();
    source.partial('Saved trailing');
    await controller.stop();
    source.partial('Late');
    source.finalWords('Late final');
    expect(controller.state.committed, 'Saved trailing');
    expect(controller.state.partial, isEmpty);
  });
}
