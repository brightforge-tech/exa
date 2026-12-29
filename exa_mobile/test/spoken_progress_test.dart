import 'dart:async';

import 'package:exa_mobile/agent/security/capability_policy.dart';
import 'package:exa_mobile/agent/services/tool_progress.dart';
import 'package:exa_mobile/agent/services/tool_start.dart';
import 'package:exa_mobile/features/voice/voice_session.dart';
import 'package:exa_mobile/services/voice/spoken_progress.dart';
import 'package:exa_mobile/services/voice/utterance_listener.dart';
import 'package:flutter_test/flutter_test.dart';

class _Mic implements RecognizerPort {
  void Function(String, bool)? hear;
  @override
  bool get isListening => hear != null;
  @override
  Future<void> start(void Function(String, bool) onWords) async =>
      hear = onWords;
  @override
  Future<void> stop() async => hear = null;
}

/// A voice whose lines each last [length].
class _Voice {
  _Voice([this.length = const Duration(seconds: 1)]);
  final Duration length;
  final said = <String>[];
  int stops = 0;
  Completer<bool>? _now;
  Timer? _end;

  Future<bool> speak(String line) {
    said.add(line);
    final now = _now = Completer<bool>();
    _end = Timer(length, () {
      if (!now.isCompleted) now.complete(true);
    });
    return now.future;
  }

  Future<void> stop() async {
    stops++;
    _end?.cancel();
    if (_now?.isCompleted == false) _now!.complete(false);
  }
}

void main() {
  group('the line for a tool', () {
    test('exists for every tool Exa can run', () {
      final missing = [
        for (final name in CapabilityGate.capabilities.keys)
          if (!ToolProgress.lines.containsKey(name)) name,
      ];
      expect(missing, isEmpty, reason: 'add these to ToolProgress.lines');
    });

    test('is a short sentence that never claims the work is done', () {
      for (final line in ToolProgress.lines.values) {
        expect(line, matches(RegExp(r"^[A-Z][A-Za-z ]+\.$")));
        expect(line.length, lessThan(45), reason: line);
        expect(line.split(' ').first, endsWith('ing'), reason: line);
      }
    });

    test('is general for a tool it does not know', () {
      expect(ToolProgress.lineFor('list_gadgets'), 'Looking that up.');
      expect(ToolProgress.lineFor('frobnicate_widget'), 'Working on that.');
    });
  });

  group('tool starts', () {
    test('reach the listener through awaits, and only its own turn',
        () async {
      final heard = <String>[];
      await ToolStart.run(heard.add, () async {
        await Future<void>.delayed(Duration.zero);
        ToolStart.notify('list_tasks');
      });
      ToolStart.notify('list_reminders');
      expect(heard, ['list_tasks']);
    });

    test('a listener that throws does not stop the tool', () async {
      await ToolStart.run((_) => throw StateError('no'), () async {
        ToolStart.notify('list_tasks');
      });
    });
  });

  group('timing', () {
    late _Voice voice;
    late bool talking;
    late SpokenProgress progress;

    void begin({bool aloud = true, _Voice? as}) {
      voice = as ?? _Voice();
      talking = false;
      progress = SpokenProgress(
        speak: voice.speak,
        stopSpeaking: voice.stop,
        userTalking: () => talking,
        aloud: aloud,
      );
    }

    testWidgets('a quick answer is not introduced', (tester) async {
      begin();
      progress.toolStarted('list_schedule');
      await tester.pump(const Duration(milliseconds: 1300));
      await progress.finish();
      await tester.pump(const Duration(seconds: 30));
      expect(voice.said, isEmpty);
    });

    testWidgets('says the step under way once it takes a moment',
        (tester) async {
      begin();
      progress.toolStarted('list_schedule');
      expect(progress.status, 'Checking your schedule.');
      await tester.pump(const Duration(milliseconds: 1700));
      expect(voice.said, ['Checking your schedule.']);
      await progress.stop();
    });

    testWidgets('moves on to a new step, but never repeats one',
        (tester) async {
      begin();
      progress.toolStarted('sync_emails');
      await tester.pump(const Duration(seconds: 3));
      progress.toolStarted('read_email_context');
      await tester.pump(const Duration(seconds: 5));
      expect(voice.said, ['Checking your email.']);
      progress.toolStarted('create_task');
      await tester.pump(const Duration(milliseconds: 200));
      expect(voice.said, ['Checking your email.', 'Adding that task.']);
      await progress.stop();
    });

    testWidgets('fills a long silence, at most three lines in all',
        (tester) async {
      begin();
      for (var i = 0; i < 1200; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(voice.said, [
        SpokenProgress.waiting,
        SpokenProgress.still,
        SpokenProgress.still,
      ]);
      progress.toolStarted('list_tasks');
      await tester.pump(const Duration(seconds: 10));
      expect(voice.said, hasLength(3));
      await progress.stop();
    });

    testWidgets('keeps quiet while the user is talking', (tester) async {
      begin();
      progress.toolStarted('list_tasks');
      talking = true;
      await tester.pump(const Duration(seconds: 6));
      expect(voice.said, isEmpty);
      talking = false;
      await tester.pump(const Duration(milliseconds: 200));
      expect(voice.said, ['Checking your tasks.']);
      progress.yieldFloor();
      expect(voice.stops, 1);
      await progress.stop();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('an answer waits for the end of a line', (tester) async {
      begin();
      progress.toolStarted('list_tasks');
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 600));
      var ready = false;
      unawaited(progress.finish().then((_) => ready = true));
      await tester.pump(const Duration(milliseconds: 100));
      expect(ready, isFalse);
      await tester.pump(const Duration(milliseconds: 500));
      expect(ready, isTrue);
      expect(voice.stops, 0);
    });

    testWidgets('but not for one barely begun, or one that hangs',
        (tester) async {
      begin();
      progress.toolStarted('list_tasks');
      await tester.pump(const Duration(milliseconds: 1500));
      expect(voice.said, hasLength(1));
      await progress.finish();
      expect(voice.stops, 1);

      begin(as: _Voice(const Duration(minutes: 5)));
      progress.toolStarted('list_tasks');
      await tester.pump(const Duration(seconds: 3));
      var ready = false;
      unawaited(progress.finish().then((_) => ready = true));
      await tester.pump(const Duration(milliseconds: 2600));
      expect(ready, isTrue);
      expect(voice.stops, 1);
      await tester.pump(const Duration(minutes: 5));
    });

    testWidgets('an approval question is never talked over', (tester) async {
      begin();
      progress.toolStarted('list_tasks');
      await progress.pause();
      progress.toolStarted('send_email');
      await tester.pump(const Duration(seconds: 20));
      expect(voice.said, isEmpty);
      progress.resume();
      await tester.pump(const Duration(milliseconds: 200));
      expect(voice.said, ['Sending that email.']);
      await progress.stop();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('says nothing over a phone call it starts', (tester) async {
      begin();
      progress.toolStarted('place_call');
      expect(progress.status, 'Starting that call.');
      await tester.pump(const Duration(seconds: 40));
      expect(voice.said, isEmpty);
    });

    testWidgets('switched off, it only shows on screen', (tester) async {
      begin(aloud: false);
      progress.toolStarted('list_tasks');
      await tester.pump(const Duration(seconds: 40));
      expect(voice.said, isEmpty);
      expect(progress.status, 'Checking your tasks.');
      await progress.finish();
    });

    testWidgets('a voice that fails does not hold up the answer',
        (tester) async {
      final failing = SpokenProgress(
        speak: (_) async => throw StateError('no voice'),
        stopSpeaking: () async {},
        userTalking: () => false,
      )..toolStarted('list_tasks');
      await tester.pump(const Duration(seconds: 2));
      expect(failing.isSpeaking, isFalse);
      await failing.finish();
    });
  });

  group("Exa's own line in the microphone", () {
    const line = 'Checking your schedule.';
    String? kept(String heard) => ProgressEchoFilter.withoutEcho(heard, line,
        isCommand: isWorkingCommand);

    test('is dropped, misheard or cut short', () {
      for (final heard in [
        'checking',
        'checking your schedule',
        'check in your schedule',
        'your schedule',
        'checking your shed',
        '',
      ]) {
        expect(kept(heard), isNull, reason: heard);
      }
    });

    test('is cut off the front of what the user says', () {
      expect(kept('checking your schedule actually make it Friday'),
          'actually make it Friday');
      expect(kept('and tell Caleb about dinner'),
          'and tell Caleb about dinner');
    });

    test('never hides a short command', () {
      expect(kept('cancel'), 'cancel');
      expect(kept('checking your schedule never mind'), 'never mind');
      expect(kept('stop'), 'stop');
      expect(kept('goodbye'), 'goodbye');
    });

    test('is removed for the whole sentence it overlapped, and no longer',
        () async {
      final mic = _Mic();
      String? audible = line;
      final heard = <String>[];
      final filter = ProgressEchoFilter(mic,
          audible: () => audible, isCommand: isWorkingCommand);
      await filter.start((words, _) => heard.add(words));
      mic.hear!('checking your schedule', false);
      audible = null;
      mic.hear!('checking your schedule and also invite Flo', false);
      mic.hear!('checking your schedule and also invite Flo', true);
      expect(heard, ['and also invite Flo', 'and also invite Flo']);
      mic.hear!('tomorrow', true);
      expect(heard.last, 'tomorrow');
    });
  });
}
