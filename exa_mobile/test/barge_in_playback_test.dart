import 'dart:async';

import 'package:clock/clock.dart';
import 'package:exa_mobile/agent/orchestrator/local_schedule.dart';
import 'package:exa_mobile/features/voice/voice_session.dart';
import 'package:exa_mobile/services/voice/barge_in_playback.dart';
import 'package:exa_mobile/services/voice/speech_output.dart';
import 'package:exa_mobile/services/voice/utterance_listener.dart';
import 'package:flutter_test/flutter_test.dart';

class _Mic implements RecognizerPort {
  late void Function(String, bool) hear;
  @override
  bool isListening = false;

  @override
  Future<void> start(void Function(String, bool) onWords) async {
    hear = onWords;
    isListening = true;
  }

  @override
  Future<void> stop() async => isListening = false;
}

class _Speaker implements SpeechOutput {
  final finished = Completer<bool>();
  int stops = 0;

  @override
  bool get isSpeaking => !finished.isCompleted;
  @override
  void dispose() {}
  @override
  Future<bool> speak(String text) => finished.future;
  @override
  Future<void> stop() async {
    stops++;
    if (isSpeaking) finished.complete(false);
  }
}

void main() {
  const reply = 'At 3:00 PM today on your saved schedule, Supplier review.';
  late _Mic mic;
  late _Speaker speaker;
  late BargeInPlayback playback;

  setUp(() {
    mic = _Mic();
    speaker = _Speaker();
    playback = BargeInPlayback(mic, speaker);
  });

  test('cutting in stops playback before the recognizer finishes', () async {
    final result = playback.play(reply);
    mic.hear('Actually tomorrow', false);
    expect(speaker.stops, 1);
    mic.hear('Actually, tomorrow.', true);
    expect(await result, const Interruption(
        InterruptKind.correction, 'What is next on my schedule tomorrow?'));
    expect(mic.isListening, isFalse);
    mic.hear('stop', true);
    expect(speaker.stops, 1);
  });

  test('echo, approvals and listening noises do not interrupt', () async {
    final result = playback.play(reply);
    for (final phrase in [
      reply,
      'today',
      'at three pm today on your saved',
      'yes',
      'yeah',
      'mm-hm',
      'okay',
    ]) {
      mic.hear(phrase, true);
    }
    expect(speaker.stops, 0);
    speaker.finished.complete(true);
    expect(await result, isNull);
    expect(mic.isListening, isFalse);
  });

  test('a sentence still being said when Exa finishes is the next turn',
      () async {
    final result = playback.play('Yes, I am listening.');
    mic.hear('Thank you', false);
    expect(speaker.stops, 0, reason: 'thanks over Exa does not cut it off');
    speaker.finished.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(mic.isListening, isTrue, reason: 'still listening to the user');
    mic.hear('Thank you, you have been really helpful today', true);
    expect(await result, const Interruption(InterruptKind.request,
        'Thank you, you have been really helpful today'));
  });

  test('words that trail off after Exa finishes still become the turn',
      () async {
    final result = playback.play('Yes, I am listening.');
    mic.hear('Thank you', false);
    speaker.finished.complete(true);
    expect(await result,
        const Interruption(InterruptKind.request, 'Thank you'));
  });

  test('anything else said over Exa becomes the next turn', () async {
    final result = playback.play('Good morning.', allowSchedule: false);
    mic.hear('send', false);
    expect(speaker.stops, 0, reason: 'one word mid-answer may be noise');
    mic.hear('send the invoice', false);
    expect(speaker.stops, 1);
    mic.hear('send the invoice to Jo', true);
    expect(await result,
        const Interruption(InterruptKind.request, 'send the invoice to Jo'));
  });

  testWidgets('an interrupting request waits for the speaker to pause', (
    tester,
  ) async {
    Interruption? result;
    final played = playback
        .play('Good morning.', allowSchedule: false)
        .then((cut) => result = cut);
    await tester.pump();
    mic.hear('what about the', false);
    await tester.pump(const Duration(milliseconds: 500));
    expect(result, isNull);
    mic.hear('what about the weekend', false);
    await tester.pump(const Duration(milliseconds: 2600));
    expect(result,
        const Interruption(InterruptKind.request, 'what about the weekend'));
    await played;
  });

  test('a later revision turns a correction into a request', () async {
    final result = playback.play(reply);
    mic.hear('tomorrow', false);
    mic.hear('tomorrow send the email', true);
    expect(await result,
        const Interruption(InterruptKind.request, 'tomorrow send the email'));
  });

  test('tap or session end discards even an in-flight correction', () async {
    final result = playback.play(reply);
    mic.hear('tomorrow', false);
    playback.cancel();
    mic.hear('tomorrow', true);
    expect(await result, isNull);
  });

  test('wait pauses; echo of a reply that says wait does not', () async {
    final result =
        playback.play('Wait for the bus at nine.', allowSchedule: false);
    mic.hear('wait', true);
    expect(speaker.stops, 0);
    mic.hear('Hold on!', true);
    expect(await result, const Interruption(InterruptKind.pause));
    expect(speaker.stops, 1);
    expect(mic.isListening, isFalse);
  });

  test('stop is local, never forwarded to an agent', () async {
    final result = playback.play(reply);
    mic.hear('Stop listening!', true);
    expect(await result, const Interruption(InterruptKind.stop));
    expect(speaker.stops, 1);
  });

  test('no dismisses an announcement but not an answer', () {
    const news = 'I added a task: renew the car insurance.';
    expect(BargeInPlayback.classify('Not now.', news, isFinal: true,
            announcement: true),
        const Interruption(InterruptKind.stop));
    expect(BargeInPlayback.classify('no', news, isFinal: true,
            announcement: true),
        const Interruption(InterruptKind.stop));
    expect(BargeInPlayback.classify('no', news, isFinal: true), isNull);
    expect(BargeInPlayback.classify('when is it due', news, isFinal: true,
            announcement: true)?.kind,
        InterruptKind.request);
  });

  test('a short misheard echo does not interrupt', () async {
    final result = playback.play(reply);
    mic.hear("you're supplier", false);
    mic.hear('at three p m to day', false);
    mic.hear('on you saved schedule supply review', true);
    expect(speaker.stops, 0);
    speaker.finished.complete(true);
    expect(await result, isNull);
    expect(BargeInPlayback.newWords('move it to Friday', reply), 2);
  });

  test('a misheard echo still counts as echo', () {
    expect(BargeInPlayback.isEcho(
        'at three pm to day on your saved schedule', reply), isTrue);
    expect(BargeInPlayback.isEcho('what is on friday', reply), isFalse);
  });

  test('a qualified yes cannot approve an action', () {
    expect(spokenYesNo('yes, but send it to Jo'), isNull);
    expect(spokenYesNo('yes please'), isTrue);
  });

  test('follow-ups are scoped, short-lived, and consumed by topic changes', () {
    final session = ScheduleSession();
    expect(session.consume('tomorrow'), isNull);
    session.answered();
    expect(session.preview('Actually tomorrow')?.tomorrow, isTrue);
    expect(ScheduleSession().preview('tomorrow'), isNull);
    expect(session.consume('check my email'), isNull);
    expect(session.preview('tomorrow'), isNull);
    session.answered();
    withClock(Clock.fixed(DateTime.now().add(const Duration(minutes: 3))), () {
      expect(session.preview('tomorrow'), isNull);
    });
  });

  testWidgets('stable previews neither end a turn nor survive cancellation', (tester) async {
    final listener = UtteranceListener(mic);
    final previews = <String>[];
    final turn = listener.listen(onStablePartial: previews.add);
    mic.hear('How', false);
    await tester.pump(const Duration(milliseconds: 100));
    mic.hear('How are you', false);
    await tester.pump(const Duration(milliseconds: 151));
    expect(previews, ['How are you']);
    expect(mic.isListening, isTrue);
    mic.hear('How are you doing', false);
    listener.cancel();
    await tester.pump(const Duration(milliseconds: 200));
    expect(await turn, isNull);
    expect(previews, ['How are you']);
  });

  testWidgets('the short silence applies only after a complete final read', (
    tester,
  ) async {
    final listener = UtteranceListener(mic);
    String? result;
    final turn = listener
        .listen(fastFinal: (words) => ScheduleSession().preview(words) != null)
        .then((heard) => result = heard);
    mic.hear('what is next on my schedule', false);
    await tester.pump(const Duration(milliseconds: 400));
    expect(result, isNull);
    mic.hear('what is next on my schedule tomorrow', true);
    await tester.pump(const Duration(milliseconds: 201));
    expect(result, 'what is next on my schedule tomorrow');
    await turn;
  });

  testWidgets('a turn that interrupted Exa carries on if they keep talking', (
    tester,
  ) async {
    final listener = UtteranceListener(mic);
    String? result;
    final turn = listener
        .listen(
            initial: 'send the invoice',
            finalSilence: const Duration(milliseconds: 500))
        .then((heard) => result = heard);
    await tester.pump(const Duration(milliseconds: 300));
    mic.hear('to Jo', false);
    await tester.pump(const Duration(milliseconds: 300));
    mic.hear('to Jo', true);
    await tester.pump(const Duration(milliseconds: 501));
    expect(result, 'send the invoice to Jo');
    await turn;
  });

  testWidgets('an interrupting turn ends quickly when they stop', (
    tester,
  ) async {
    final listener = UtteranceListener(mic);
    String? result;
    final turn = listener
        .listen(
            initial: 'what about Friday',
            finalSilence: const Duration(milliseconds: 500))
        .then((heard) => result = heard);
    await tester.pump(const Duration(milliseconds: 501));
    expect(result, 'what about Friday');
    await turn;
  });
}
