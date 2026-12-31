import 'dart:async';

import 'package:exa_mobile/agent/orchestrator/agent_orchestrator.dart';
import 'package:exa_mobile/agent/orchestrator/fast_router.dart';
import 'package:exa_mobile/agent/services/tool_start.dart';
import 'package:exa_mobile/agent/tools/tool_registry.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/repositories/chat_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/features/voice/voice_session.dart';
import 'package:exa_mobile/services/voice/speech_output.dart';
import 'package:exa_voice/exa_voice.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A phone with the on-device recogniser; [say] is the user talking.
class _Phone implements ExaVoice {
  final _events = StreamController<AsrEvent>.broadcast();
  int _segment = 0;

  void say(String text, {bool isFinal = true}) {
    _events.add(AsrEvent(
        session: 1, segment: _segment, text: text, isFinal: isFinal));
    if (isFinal) _segment++;
  }

  @override
  Stream<AsrEvent> get transcripts => _events.stream;
  @override
  Stream<VoiceLaunch> get launches => const Stream.empty();
  @override
  Future<VoiceLaunch?> consumeLaunch() async => null;
  @override
  Future<bool> isLocked() async => false;
  @override
  Future<bool> hasNativeAsr() async => true;
  @override
  Future<int> beginListening() async => 1;
  @override
  Future<void> renewListening(int session) async {}
  @override
  Future<void> endListening(int session) async {}
  @override
  Future<void> finishSession() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

class _Speech implements SpeechOutput {
  final said = <String>[];
  Completer<bool>? _now;
  @override
  bool get isSpeaking => _now?.isCompleted == false;
  @override
  Future<bool> speak(String text) {
    _finish(false);
    said.add(text);
    final now = _now = Completer<bool>();
    Timer(const Duration(milliseconds: 700), () {
      if (!now.isCompleted) now.complete(true);
    });
    return now.future;
  }

  void _finish(bool complete) {
    if (_now?.isCompleted == false) _now!.complete(complete);
  }

  @override
  Future<void> stop() async => _finish(false);
  @override
  void dispose() {}
}

class _Registry implements ToolRegistry {
  _Registry(this.database);
  @override
  final AppDatabase database;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

typedef _Turn = Future<String> Function(String text, ConfirmToolCall? confirm);
typedef _Early = void Function(String sentence);

class _Exa implements AgentOrchestrator {
  _Exa(AppDatabase database, this.turn)
      : registry = _Registry(database),
        settings = SettingsRepository(database);
  final _Turn turn;
  final asked = <String>[];

  /// The session's ear for the first sentence, as of the latest turn.
  late _Early early;
  @override
  final ToolRegistry registry;
  @override
  final SettingsRepository settings;
  @override
  FastRouter? get fastRouter => null;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #run) return super.noSuchMethod(invocation);
    final text = invocation.positionalArguments.first as String;
    asked.add(text);
    early = invocation.namedArguments[#onFirstSentence] as _Early;
    return turn(text, invocation.namedArguments[#onConfirm] as ConfirmToolCall?)
        .then((reply) => AgentTurnResult(assistantText: reply));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase database;
  late _Phone phone;
  late _Speech speech;
  late VoiceSessionController session;

  setUp(() async {
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    phone = _Phone();
    speech = _Speech();
  });
  tearDown(() async {
    await session.end();
    session.dispose();
    await database.close();
  });

  Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

  Future<void> until(bool Function() done, String what) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await wait(50);
    }
    expect(done(), isTrue, reason: '$what; said ${speech.said}');
  }

  Future<_Exa> start(_Turn turn) async {
    final exa = _Exa(database, turn);
    session = VoiceSessionController(
        orchestrator: exa,
        chat: ChatRepository(database),
        voice: phone,
        speech: speech);
    unawaited(session.start());
    await until(() => session.phase == VoicePhase.listening, 'listening');
    return exa;
  }

  test('the line is spoken, its echo ignored, then the answer', () async {
    final exa = await start((_, _) async {
      ToolStart.notify('list_schedule');
      await wait(2600);
      return 'You have lunch with Flo at noon.';
    });
    phone.say('What do I have on today');
    await until(() => speech.said.isNotEmpty, 'a progress line');
    expect(speech.said, ['Checking your schedule.']);
    expect(session.working, 'Checking your schedule.');
    phone.say('checking your schedule', isFinal: false);
    await wait(100);
    phone.say('checking your schedule');
    await until(() => speech.said.length == 2, 'the answer');
    // Late, over the answer itself.
    phone.say('checking your schedule');
    await until(() => session.phase == VoicePhase.listening, 'next turn');
    expect(speech.said.last, 'You have lunch with Flo at noon.');
    expect(exa.asked, ['What do I have on today']);
  });

  test('"cancel" said over a line still cancels', () async {
    final exa = await start((_, _) async {
      ToolStart.notify('list_tasks');
      await wait(4000);
      return 'Too late.';
    });
    phone.say('Read me every task');
    await until(() => speech.said.isNotEmpty, 'a progress line');
    phone.say('cancel');
    await until(() => speech.said.contains('Okay.'), 'cancelled');
    await wait(3000);
    expect(speech.said, ['Checking your tasks.', 'Okay.']);
    expect(exa.asked, hasLength(1));
  });

  test('a correction over a line becomes the turn', () async {
    var turns = 0;
    final exa = await start((_, _) async {
      if (++turns > 1) return 'Moved to Friday.';
      ToolStart.notify('update_task');
      await wait(4000);
      return 'Old answer.';
    });
    phone.say('Move the dentist task to Thursday');
    await until(() => speech.said.isNotEmpty, 'a progress line');
    phone.say('updating that task actually make it Friday');
    await until(() => speech.said.contains('Moved to Friday.'), 'new answer');
    expect(exa.asked.last.toLowerCase(), contains('actually make it friday'));
    expect(exa.asked.last, isNot(contains('updating that task')));
    expect(speech.said, isNot(contains('Old answer.')));
  });

  test('an approval is asked in silence, and the step said after a yes',
      () async {
    await start((_, confirm) async {
      final yes = await confirm!('send_email', const {});
      if (!yes) return 'Not sent.';
      ToolStart.notify('send_email');
      await wait(2000);
      return 'Sent.';
    });
    phone.say('Email Flo the notes');
    await until(() => session.phase == VoicePhase.listening &&
        speech.said.isNotEmpty, 'the question');
    await wait(1500);
    expect(speech.said, ['Should I send an email? Say yes or no.']);
    phone.say('yes');
    await until(() => speech.said.contains('Sent.'), 'the answer');
    expect(speech.said.sublist(1), ['Sending that email.', 'Sent.']);
  });

  test('switched off in settings, only the screen shows it', () async {
    await SettingsRepository(database).setSpokenProgressEnabled(false);
    await start((_, _) async {
      ToolStart.notify('list_tasks');
      await wait(2500);
      return 'Nothing due.';
    });
    phone.say('What is due');
    await until(() => session.working != null, 'the status');
    expect(session.working, 'Checking your tasks.');
    await until(() => speech.said.isNotEmpty, 'the answer');
    expect(speech.said, ['Nothing due.']);
  });

  test('a progress line echoing over the early sentence is not a turn',
      () async {
    late _Exa exa;
    exa = await start((_, _) async {
      ToolStart.notify('list_schedule');
      await wait(2300);
      exa.early('Here is your day.');
      await wait(1500);
      return 'Here is your day. Lunch with Flo at noon.';
    });
    phone.say('What do we have on today');
    await until(() => speech.said.length == 2, 'the early sentence');
    expect(speech.said, ['Checking your schedule.', 'Here is your day.']);
    phone.say('checking your', isFinal: false);
    await wait(200);
    phone.say('checking your schedule');
    await until(() => speech.said.length == 3, 'the rest');
    await until(() => session.phase == VoicePhase.listening, 'next turn');
    await wait(1600);
    expect(exa.asked, ['What do we have on today']);
    expect(speech.said.last, 'Lunch with Flo at noon.');
  });

  test('"No goodbye" ends it, and a lone "The" is never sent', () async {
    final exa = await start((_, _) async => 'Sure.');
    phone.say('The');
    await wait(3000);
    expect(exa.asked, isEmpty);
    phone.say('No goodbye');
    await until(() => session.phase == VoicePhase.ended ||
        speech.said.contains('Okay. Talk soon.'), 'goodbye');
    expect(exa.asked, isEmpty);
  });

  group('the first sentence, said while the rest is written', () {
    const first = 'Mars has two small moons.';
    const rest = 'They are called Phobos and Deimos.';

    test('is not repeated, and its echo is not a turn', () async {
      late _Exa exa;
      exa = await start((_, _) async {
        await wait(100);
        exa.early(first);
        await wait(1500);
        return '$first $rest';
      });
      phone.say('Tell me about the moons of Mars');
      await until(() => speech.said.isNotEmpty, 'the opening');
      expect(speech.said, [first]);
      await wait(900);
      phone.say('mars has two small moons');
      await until(() => speech.said.length > 1, 'the rest');
      await until(() => session.phase == VoicePhase.listening, 'next turn');
      expect(speech.said, [first, rest]);
      expect(exa.asked, hasLength(1));
    });

    test('is followed by nothing when it was the whole reply', () async {
      late _Exa exa;
      exa = await start((_, _) async {
        exa.early(first);
        return first;
      });
      phone.say('Tell me about the moons of Mars');
      await until(() => speech.said.isNotEmpty, 'the opening');
      await until(() => session.phase == VoicePhase.listening, 'next turn');
      expect(speech.said, [first]);
    });

    test('gives way to the whole reply when that came out different',
        () async {
      late _Exa exa;
      exa = await start((_, _) async {
        exa.early(first);
        await wait(300);
        return 'Mars has a pair of moons.';
      });
      phone.say('Tell me about the moons of Mars');
      await until(() => speech.said.length == 2, 'the reply');
      expect(speech.said.last,
          'Let me put that better. Mars has a pair of moons.');
    });

    test('can be talked over, and the rest is dropped', () async {
      late _Exa exa;
      var turns = 0;
      exa = await start((_, _) async {
        if (++turns > 1) return 'Jupiter has many.';
        exa.early(first);
        await wait(1200);
        return '$first $rest';
      });
      phone.say('Tell me about the moons of Mars');
      await until(() => speech.said.isNotEmpty, 'the opening');
      await wait(100);
      phone.say('what about Jupiter instead');
      await until(() => speech.said.contains('Jupiter has many.'), 'answer');
      expect(speech.said, isNot(contains(rest)));
      expect(exa.asked.last, contains('Jupiter instead'));
    });

    test('ends before an approval is asked for, which still counts', () async {
      late _Exa exa;
      exa = await start((_, confirm) async {
        exa.early(first);
        final yes = await confirm!('send_email', const {});
        return yes ? 'Sent.' : 'Not sent.';
      });
      phone.say('Tell me about Mars and email it to Flo');
      await until(() => speech.said.length == 2, 'the question');
      expect(speech.said, [first, 'Should I send an email? Say yes or no.']);
      await until(() => session.phase == VoicePhase.listening, 'listening');
      phone.say('no');
      await until(() => speech.said.length == 3, 'the answer');
      expect(speech.said.last, endsWith('Not sent.'));
    });

    test('is left out while the user is talking', () async {
      late _Exa exa;
      exa = await start((_, _) async {
        await wait(600);
        exa.early(first);
        await wait(3000);
        return '$first $rest';
      });
      phone.say('Tell me about the moons of Mars');
      await until(() => exa.asked.isNotEmpty, 'the turn');
      await wait(200);
      phone.say('and also the', isFinal: false);
      await wait(900);
      expect(speech.said, isEmpty);
    });
  });

  test('a whole question is answered without waiting for the final',
      () async {
    final exa = await start((_, _) async {
      await wait(1500);
      return 'Flo wrote at noon.';
    });
    phone.say('Did anyone message me today', isFinal: false);
    await until(() => exa.asked.isNotEmpty, 'the turn');
    // The recogniser's own final lands while Exa is working.
    phone.say('Did anyone message me today?');
    await until(() => speech.said.contains('Flo wrote at noon.'), 'answer');
    expect(exa.asked, ['Did anyone message me today']);
  });

  test('"remind me to" waits, with no speech profile', () async {
    final exa = await start((_, _) async => 'Okay then.');
    phone.say('Remind me to');
    await wait(1200);
    expect(exa.asked, isEmpty);
    phone.say('call Flo tomorrow');
    await until(() => exa.asked.isNotEmpty, 'the turn');
    expect(exa.asked, ['Remind me to call Flo tomorrow']);
  });
}
