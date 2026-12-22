import 'dart:io';

import 'package:exa_mobile/agent/orchestrator/local_schedule.dart';
import 'package:exa_mobile/features/settings/speech_profile_screen.dart';
import 'package:exa_mobile/services/voice/native_listening.dart';
import 'package:exa_mobile/services/voice/speech_profile.dart';
import 'package:exa_mobile/services/voice/utterance_listener.dart';
import 'package:exa_voice/exa_voice.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'utterance_listener_test.dart' show FakeRecognizer;

void main() {
  const profile = SpeechProfile(trinidadian: true);
  test('default keeps the transcript and original timing', () {
    const off = SpeechProfile();
    expect(off.interpret('Remind meh to'), 'Remind meh to');
    expect(off.needsMoreTime('Remind meh to'), isFalse);
    expect(profile.needsMoreTime('Remind meh to call'), isTrue);
    expect(profile.needsMoreTime('Remind meh to call Kim'), isFalse);
  });

  test('questions, negatives, and reminders preserve their meaning', () {
    expect(
      profile.interpret('Wah ah have to do today?'),
      'What tasks do I have today?',
    );
    expect(
      profile.interpret('Check if anybody message meh.'),
      'Check if anyone messaged me.',
    );
    expect(profile.interpret('Doh send dat yet'), 'Do not send that yet');
    expect(profile.interpret('Doh delete my files'), 'Do not delete my files');
    expect(
      profile.interpret('Remind mi to call Jo just now'),
      'Remind me to call Jo just now',
    );
    expect(
      profile.interpret('Tell Jo doh send dat yet'),
      'Tell Jo doh send dat yet',
    );
    expect(
      profile.interpret('Wah ah have to do and who called?'),
      'Wah ah have to do and who called?',
    );
    expect(profile.interpret('Doherty'), 'Doherty');
  });

  test('schedule clarification still needs a recent schedule request', () {
    final schedule = ScheduleSession();
    final correction = profile.interpret('Nah man, ah mean tomorrow.');
    expect(schedule.preview(correction), isNull);
    expect(
      schedule
          .preview(profile.interpret('Wah next on meh schedule today?'))
          ?.tomorrow,
      isFalse,
    );
    schedule.answered();
    expect(schedule.preview(correction)?.tomorrow, isTrue);
  });

  test('whole phrases, longest first, literal and non-recursive', () {
    final p = SpeechProfile(
      corrections: SpeechProfile.parsePairs(
        'ann = Anne\nann marie = Ann-Marie\nAnne = Annie\nA.B = AB\nshag one us = Chaguanas',
      ),
    );
    final loaded = SpeechProfile.decode(p.encode());
    expect(
      loaded.interpret('Ann Marie, Ann and Joanne in SHAG ONE US!'),
      'Ann-Marie, Anne and Joanne in Chaguanas!',
    );
    expect(loaded.interpret('A.B or AxB'), 'AB or AxB');
  });

  test('reject malformed rules and changes to controls or negatives', () {
    for (final pair in [
      'oops',
      'x =',
      'x = a\nX = b',
      'x = yes',
      'no = yes',
      'stop = go',
      'doh call = call',
      "don't send = send",
    ]) {
      expect(
        () => SpeechProfile.parsePairs(pair),
        throwsFormatException,
        reason: pair,
      );
    }
  });

  testWidgets('unfinished final holds the turn even if fast routing fires', (
    tester,
  ) async {
    final mic = FakeRecognizer();
    final listener = UtteranceListener(mic);
    String? result;
    final done = listener
        .listen(
          needsMoreTime: profile.needsMoreTime,
          finalSilence: const Duration(milliseconds: 150),
          fastFinal: (_) => true,
        )
        .then((s) => result = s);
    await tester.pump();
    mic.pause('Remind meh to call');
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 300));
    expect(result, isNull);
    mic.pause('Jo tomorrow');
    await tester.pump(const Duration(milliseconds: 200));
    await done;
    await tester.pump(const Duration(milliseconds: 300));
    expect(profile.interpret(result!), 'Remind me to call Jo tomorrow');
  });

  test('place list stays compatible with the bundled speech model tokens', () {
    final list = File(
      'packages/exa_voice/android/src/main/assets/trinidad-tobago.txt',
    ).readAsLinesSync();
    final vocab = File('android/.sherpa/assets/asr/tokens.txt');
    final phrases = list
        .map((line) => line.replaceAll(' ', '').replaceAll('▁', ' ').trim())
        .toSet();
    expect(
      phrases,
      containsAll([
        'Chaguanas',
        'Piarco',
        'Port of Spain',
        'Trinidad',
        'Tobago',
      ]),
    );
    expect(phrases, hasLength(list.length));
    if (vocab.existsSync()) {
      final tokens = vocab
          .readAsLinesSync()
          .map((line) => line.split(' ').first)
          .toSet();
      for (final line in list) {
        expect(line, startsWith('▁'));
        expect(tokens, containsAll(line.split(' ').toSet()));
      }
    }
  });

  testWidgets('practice preview can be edited, saved and cleared', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    const channel = MethodChannel('com.brightforge.exa/voice');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(const MaterialApp(home: SpeechProfileScreen()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Trinidadian English'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField).first,
      'Remind meh to call May',
    );
    await tester.pump();
    expect(find.text('Remind me to call May'), findsOneWidget);
    await tester.tap(find.text('Use this phrase in a correction'));
    await tester.pump();
    await tester.enterText(find.byType(TextField).last, 'May = Mae');
    await tester.pump();
    expect(find.text('Remind me to call Mae'), findsOneWidget);
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect((await SpeechProfile.read()).interpret('Call May'), 'Call Mae');
    await const SpeechProfile().save();
    expect((await SpeechProfile.read()).corrections, isEmpty);
  });

  testWidgets(
    'place names are opt-in and practice cannot take an active session',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      const channel = MethodChannel('com.brightforge.exa/voice');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      var enabled = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'hasNativeAsr') return true;
        if (call.method == 'localPlaceNames') {
          enabled = call.arguments['enabled'] as bool? ?? enabled;
          return enabled;
        }
        if (call.method == 'beginPractice') return 0;
        fail('Unexpected voice method ${call.method}');
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(const MaterialApp(home: SpeechProfileScreen()));
      await tester.pumpAndSettle();
      expect(enabled, isFalse);
      expect(find.text('Practice on this phone'), findsOneWidget);
      await tester.tap(find.text('Trinidad and Tobago place names'));
      await tester.pumpAndSettle();
      expect(enabled, isFalse);
      await tester.ensureVisible(find.text('Save'));
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(enabled, isTrue);
      expect(await NativeListening.practice(const ExaVoice()), isNull);
      expect(calls, [
        'hasNativeAsr',
        'localPlaceNames',
        'localPlaceNames',
        'beginPractice',
      ]);
    },
  );
}
