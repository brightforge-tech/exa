import 'dart:async';

import 'package:exa_voice/exa_voice.dart';
import 'package:flutter/material.dart';
import 'package:speech_to_text/speech_to_text.dart';

import '../../agent/orchestrator/agent_orchestrator.dart';
import '../../agent/models/tool_execution_record.dart';
import '../../agent/orchestrator/local_schedule.dart';
import '../../agent/security/capability_policy.dart';
import '../../agent/services/early_sentence.dart';
import '../../agent/services/tool_labels.dart';
import '../../agent/services/tool_start.dart';
import '../../data/repositories/agent_activity_repository.dart';
import '../../data/repositories/chat_repository.dart';
import '../../services/ai_client/ai_client.dart';
import '../../services/voice/barge_in_playback.dart';
import '../../services/voice/native_listening.dart';
import '../../services/voice/speech_output.dart';
import '../../services/voice/speech_profile.dart';
import '../../services/voice/spoken_progress.dart';
import '../../services/voice/turn_end.dart';
import '../../services/voice/utterance_listener.dart';
import '../../services/voice/voice_preferences.dart';
import '../../services/voice/voice_servers.dart';
import '../../shared/theme/exa_theme.dart';
import '../../shared/widgets/exa_orb.dart';

enum VoicePhase { starting, speaking, listening, thinking, ended }

/// One line of the session's transcript.
class VoiceLine {
  const VoiceLine(this.fromUser, this.text);
  final bool fromUser;
  final String text;
}

/// Phrases that end the session rather than go to Exa.
/// Joins what was said while Exa worked onto the request it was working on.
const whileWorking = '(Said while you were working on that - a correction, '
    'an addition or a new request in its place:) ';

final voiceSessionEnd = RegExp(
  r"^(?:(?:no|nope|ok(?:ay)?|alright|all right|right|well|thanks?|"
  r"thank you|the|and|so|oh|um+|uh+)[,.!]?\s+)*"
  r"(?:stop|stop listening|good ?bye|bye(?: bye)?|good ?night|exit|quit|"
  r"close|end|we'?re done|i'?m done|that'?s it|that'?s all|that is all|"
  r"end (?:the )?conversation|see (?:you|ya)(?: later)?|talk (?:to you )?later|"
  r"later|thanks?,? that'?s all|thank you,? that'?s all|never ?mind|"
  r"no thanks?|nothing(?: else)?)"
  r"(?:[,.!]?\s+(?:exa|for now|then|thanks?|thank you))*[.!]?$",
  caseSensitive: false,
);

/// Function words and hesitations: a turn of nothing else is a breath or a
/// stray syllable, not a request, and is not sent.
final _fragment = RegExp(
  r"^(?:(?:the|a|an|and|but|so|or|of|to|um+|uh+|er+|erm|ah+|eh|oh|hm+|mm+)"
  r"[,.!?]?\s*)+$",
  caseSensitive: false,
);

bool isFragment(String heard) => _fragment.hasMatch(heard.trim());

enum WhileThinking { ignore, cancel, amend, replace }

/// What the user said while Exa was working on their request: listening
/// noises and "wait" change nothing, "never mind" drops it, "stop" or
/// "goodbye" ends the session, and anything else - a correction ("no,
/// Flo"), an addition ("and tell Caleb too") or a new request - is folded
/// into the original for the AI to read as one.
WhileThinking speechWhileThinking(String said) {
  final words = said
      .toLowerCase()
      .replaceAll(RegExp(r"[^a-z0-9' ]+"), ' ')
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');
  if (words.isEmpty) return WhileThinking.ignore;
  const ignore = {
    'yes', 'yeah', 'yep', 'ok', 'okay', 'sure', 'right', 'mm', 'mhm', 'mm hm',
    'uh huh', 'hmm', 'uh', 'um', 'thanks', 'thank you', 'cool', 'great',
    'wait', 'hold on', 'hang on', 'one second', 'hey exa', 'exa',
  };
  if (ignore.contains(words)) return WhileThinking.ignore;
  if (RegExp(r"^(cancel|cancel that|cancel it|never ?mind|forget it|"
          r"forget that|don't|do not|scratch that)$")
      .hasMatch(words)) {
    return WhileThinking.cancel;
  }
  // "Stop" or "goodbye" ends the session, in the loop that hears it next.
  if (voiceSessionEnd.hasMatch(said.trim())) return WhileThinking.replace;
  // A correction, an addition or a change of mind: the AI reads it with
  // the original request and works out which.
  return WhileThinking.amend;
}

/// Short things said over a progress line that must get through although
/// they are too short to be told from an echo by their words alone.
bool isWorkingCommand(String said) =>
    speechWhileThinking(said) == WhileThinking.cancel ||
    voiceSessionEnd.hasMatch(said.trim());

/// The session's reading of a [FastRouter.speechQuestion] answer.
WhileThinking? whileThinkingFrom(String? choice) => switch (choice) {
      'addition' => WhileThinking.amend,
      'new_request' => WhileThinking.replace,
      'cancel' => WhileThinking.cancel,
      'acknowledgement' || 'not_for_assistant' => WhileThinking.ignore,
      _ => null,
    };

enum AnnouncementReply { decline, accept, turn }

/// The answer to "Want to talk about it?" after an announcement: a short
/// no ends it, a short yes opens the floor, and anything else is already
/// what the user wants to say. When the announcement itself asked a
/// question ([asked]), yes and no answer that question instead.
AnnouncementReply announcementReply(String heard, {required bool asked}) {
  // "Not now", "maybe later", "stop": the same words that dismiss it while
  // it is being read out.
  final dismissed = BargeInPlayback.classify(heard, '',
          isFinal: true, allowSchedule: false, announcement: true)?.kind ==
      InterruptKind.stop;
  if (dismissed) return AnnouncementReply.decline;
  final words = heard.trim().split(RegExp(r'\s+'));
  final answer = words.length <= 3 ? spokenYesNo(heard) : null;
  // A plain no ends it even after a question ("Is there anything you want
  // me to change?" - "No."): sent on as a turn it cost ten seconds and a
  // reply. A yes, or anything more, answers the question Exa asked.
  if (asked) {
    return answer == false ? AnnouncementReply.decline : AnnouncementReply.turn;
  }
  return switch (answer) {
    false => AnnouncementReply.decline,
    true => AnnouncementReply.accept,
    null => AnnouncementReply.turn,
  };
}

/// A spoken yes or no, for confirmations asked out loud.
bool? spokenYesNo(String text) {
  final t = text.toLowerCase().trim();
  if (RegExp(r"^(yes|yeah|yep|sure|ok(ay)?|go ahead|do it|please do|correct|"
          r"that'?s right)(?:,? please)?[.!]?$")
      .hasMatch(t)) {
    return true;
  }
  if (RegExp(r"^(no|nope|don'?t|do not|cancel|stop|never ?mind)\b")
      .hasMatch(t)) {
    return false;
  }
  return null;
}

/// A recogniser for before the session has chosen one: hears nothing.
class _Idle implements RecognizerPort {
  @override
  bool get isListening => false;
  @override
  Future<void> start(void Function(String, bool) onWords) async {}
  @override
  Future<void> stop() async {}
}

/// Runs the conversation: speak, listen, think, speak again - until the
/// user says goodbye, goes quiet, or taps end.
class VoiceSessionController extends ChangeNotifier {
  VoiceSessionController({
    required this.orchestrator,
    required this.chat,
    this.voice = const ExaVoice(),
    SpeechOutput? speech,
  }) {
    // Locked or not: the user opted in to the voice servers, and an
    // announcement over the lock screen is where Exa's voice matters most.
    this.speech = speech ??
        SpeechOutput(servers: () async => _ended ? null : _servers);
  }

  final AgentOrchestrator orchestrator;
  final ChatRepository chat;
  final ExaVoice voice;
  late final SpeechOutput speech;
  VoiceServers? _servers;
  SpeechProfile _profile = const SpeechProfile();
  VoiceTurn? _turn;
  final SpeechToText _stt = SpeechToText();

  /// The on-device recogniser on the microphone "Hey Exa" opened, when the
  /// model is installed; otherwise Android's recogniser through [_stt].
  NativeListening? _native;
  UtteranceListener _utterances = UtteranceListener(_Idle());
  final _schedule = ScheduleSession();
  ActivityHandle? _activity;
  Timer? _renewMic;
  BargeInPlayback? _playback;

  /// What Exa says it is doing while it works on the current request.
  SpokenProgress? _progress;
  bool _progressAloud = true;

  /// The opening of a reply said while the rest was being written, and when
  /// it ended: its echo may reach the recogniser a little later.
  String? _opening;
  DateTime? _openingEnded;

  /// A turn whose reply the user talked over before it was all written. It
  /// is left to finish, so the chat keeps the whole answer.
  Future<void>? _finishing;

  /// What Exa said so recently that the microphone may still be hearing it.
  String? _audible() {
    final line = _progress?.audible;
    final ended = _openingEnded;
    final opening = ended != null &&
            DateTime.now().difference(ended) < const Duration(seconds: 2)
        ? _opening
        : null;
    return line == null && opening == null
        ? null
        : [?opening, ?line].join(' ');
  }

  /// "Checking your schedule." for the screen; null when there is nothing
  /// more to say than "Thinking...".
  String? get working => _progress?.status;
  bool get canCorrect => _schedule.canCorrect;
  bool get canCutIn => _playback != null;

  VoicePhase phase = VoicePhase.starting;
  bool locked = false;
  String partial = '';
  final List<VoiceLine> lines = [];
  String? problem;

  bool _sttReady = false;
  bool _ended = false;
  StreamSubscription<VoiceLaunch>? _launches;

  /// Empty listening windows in a row before the session ends by itself.
  static const _maxSilences = 2;

  Future<void> start() async {
    _launches = voice.launches.listen(_onLaunch);
    final launch = await voice.consumeLaunch() ??
        const VoiceLaunch(mode: VoiceLaunch.listen);
    await _begin(launch);
  }

  bool _running = false;

  /// True from the goodbye on: the conversation is closing.
  bool _closing = false;

  /// A launch ("Hey Exa", the side button) that came in while closing.
  VoiceLaunch? _relaunch;

  void _onLaunch(VoiceLaunch launch) {
    if (_closing || _ended) {
      // "Hey Exa" said over the goodbye reaches this screen, which is about
      // to close and would take the new conversation with it (seen on the
      // phone: heard, then nothing). Cut the goodbye short; [end] starts
      // the new conversation here instead of closing.
      _relaunch = launch;
      unawaited(speech.stop());
      return;
    }
    unawaited(_begin(launch));
  }

  Future<void> _begin(VoiceLaunch launch) async {
    // A second launch while talking (another follow-up, the side button
    // again) does not start a second conversation over the first; its
    // notification stays for later.
    if (_running || _ended) return;
    _running = true;
    // A voice session owns the mic even between turns. Renew the wake
    // service's five-minute fallback and keep idle analysis out of the gaps.
    final activity = await AgentActivityRepository(orchestrator.registry.database)
        .begin(ActivitySurface.interactive, detail: 'voice');
    if (_ended) {
      await activity.end();
      return;
    }
    _activity = activity;
    locked = await voice.isLocked();
    _servers = await VoicePreferences.read();
    _profile = await SpeechProfile.read();
    try {
      _progressAloud = await orchestrator.settings.spokenProgressEnabled();
    } catch (_) {
      // Unreadable settings must not keep the session from starting.
    }
    if (_ended) return;
    unawaited(_servers?.warmUp());
    // After "Hey Exa" this joins the transcription already running, which
    // holds whatever the user said while this screen was starting.
    final native = await NativeListening.open(voice);
    if (_ended) {
      await native?.close();
      return;
    }
    if (native != null) {
      _native = native;
      _utterances = UtteranceListener(ProgressEchoFilter(
        native,
        audible: _audible,
        isCommand: isWorkingCommand,
      ));
      _playback = BargeInPlayback(native, speech);
      unawaited(native.failed.then((_) => _recognizerFailed()));
    } else {
      // Android's recogniser needs the microphone the wake word holds.
      // Renew the wake service's five-minute fallback while talking.
      _renewMic = Timer.periodic(const Duration(minutes: 3),
          (_) => unawaited(voice.pauseWakeWord()));
      _sttReady = _sttReady ||
          await _stt.initialize(onError: (_) {}, onStatus: (_) {});
      if (_ended) return;
      if (!_sttReady) {
        _releaseSession();
        await voice.resumeWakeWord();
        if (_ended) return;
        problem = 'Exa cannot use the microphone. Allow it in the app '
            'settings, then try again.';
        _set(VoicePhase.ended);
        return;
      }
      _utterances = UtteranceListener(SpeechToTextPort(_stt));
      if (await voice.hasLocalRecognizer()) {
        _playback = BargeInPlayback(
            SpeechToTextPort(_stt, onDevice: true), speech);
      }
    }
    if (_ended) return;
    final opening = launch.speak?.trim() ?? '';
    Interruption? first;
    if (launch.isFollowUp && opening.isNotEmpty) {
      // In the chat history too, so the next turn - here or later in the
      // app - knows what the user is answering.
      try {
        await chat.append('assistant', opening,
            meta: {'source': 'voice_follow_up'});
      } catch (_) {}
      final (talk, next) = await _announce(opening);
      if (!talk) {
        await end();
        return;
      }
      first = next;
    } else if (!launch.isFollowUp &&
        !ScheduleSession.enabled &&
        _native == null) {
      // With the phone's recogniser the wake tone is the cue: a greeting
      // would talk over a request already under way.
      await _say(locked ? 'Yes?' : 'Hi, what can I do?');
    }
    await _conversationLoop(first);
  }

  /// Says an announcement or a question Exa raised on its own, then takes
  /// the user's answer straight away: talking over it, "no" or "not now"
  /// to dismiss it, "yes" to start, or simply what they want to say.
  /// Returns whether to carry on talking, and the user's first turn if
  /// they already gave it.
  Future<(bool, Interruption?)> _announce(String opening) async {
    final asks = opening.trimRight().endsWith('?');
    var cut = await _speak(opening, announcement: true);
    if (_ended || cut?.kind == InterruptKind.stop) return (false, null);
    if (cut != null && cut.kind != InterruptKind.pause) return (true, cut);
    if (!asks && cut == null) {
      // A question invites the answer by itself; news needs the offer.
      cut = await _speak('Want to talk about it?', announcement: true);
      if (_ended || cut?.kind == InterruptKind.stop) return (false, null);
      if (cut != null && cut.kind != InterruptKind.pause) return (true, cut);
    }
    final heard = await _listen(fastSchedule: true, announcement: true);
    // Silence after an announcement is an answer too: it stays in the
    // notification for later.
    if (_ended || heard == null || heard.trim().isEmpty) return (false, null);
    final reply = announcementReply(heard, asked: asks);
    if (reply == AnnouncementReply.turn) {
      return (true, Interruption(InterruptKind.correction, _profile.interpret(heard)));
    }
    lines.add(VoiceLine(true, heard));
    notifyListeners();
    if (reply == AnnouncementReply.decline) {
      await _say('Okay.');
      return (false, null);
    }
    await _say('Go ahead.');
    return (true, null);
  }

  Future<void> _recognizerFailed() async {
    if (_ended) return;
    problem = 'Speech recognition could not start. Try again, or turn the '
        'phone off and on if it keeps happening.';
    await _native?.close();
    _ended = true;
    _releaseSession();
    _utterances.cancel();
    _playback?.cancel();
    await speech.stop();
    _set(VoicePhase.ended);
  }

  /// The user's next turn: what they said over Exa, or a fresh one.
  Future<String?> _nextTurn(Interruption? cut) async => switch (cut?.kind) {
        InterruptKind.stop => 'stop',
        InterruptKind.correction => cut!.text,
        InterruptKind.request =>
          await _listen(fastSchedule: true, initial: cut!.text),
        _ => await _listen(fastSchedule: true),
      };

  Future<void> _conversationLoop([Interruption? first]) async {
    var silences = 0;
    var next = first;
    while (!_ended) {
      final servers = _servers;
      // Social replies only - greetings and thanks, no personal data - so
      // the lock screen does not change who answers them.
      _turn = servers == null ? null : VoiceTurn((text) async {
        if (_ended) return null;
        return servers.reply(text);
      });
      // The request's first question goes to the fast model: open that
      // connection while they are still speaking.
      unawaited(orchestrator.fastRouter?.warmUp());
      var heard = await _nextTurn(next);
      next = null;
      if (_ended) return;
      if (heard == null || heard.trim().isEmpty || isFragment(heard)) {
        silences++;
        if (silences >= _maxSilences) {
          await end();
          return;
        }
        continue;
      }
      if (NativeListening.isWakeOnly(heard)) {
        // "Hey Exa" and a pause: they are about to ask. A greeting now
        // would talk over the request, so keep listening; only a silence
        // after the call gets a "Yes?".
        _timing('wake only, still listening');
        final rest = await _listen(
            fastSchedule: true, noSpeechFor: const Duration(seconds: 4));
        if (_ended) return;
        if (rest == null ||
            rest.trim().isEmpty ||
            NativeListening.isWakeOnly(rest)) {
          next = await _speak('Yes?');
          continue;
        }
        heard = rest;
      }
      silences = 0;
      // A correction folded into the request shows as what they said.
      final joined = heard.lastIndexOf(whileWorking);
      lines.add(VoiceLine(true,
          joined < 0 ? heard : heard.substring(joined + whileWorking.length)));
      notifyListeners();
      if (voiceSessionEnd.hasMatch(heard.trim())) {
        await _goodbye('Okay. Talk soon.');
        return;
      }
      locked = await voice.isLocked();
      if (_ended) return;
      final thought = await _think(heard);
      if (_ended) return;
      if (thought.next != null) {
        // They spoke while Exa was working: that is the turn now.
        next = thought.next;
        continue;
      }
      final reply = thought.reply;
      // Null when the opening sentence was the whole of it.
      if (reply == null) continue;
      next = await _speak(reply,
          allowSchedule: canCorrect, justSaid: _audible());
    }
  }

  /// A turn that takes longer than this is given up on out loud; its answer
  /// still lands in the chat when the model finishes. On a local server
  /// that is busy with a background digest, a turn can wait minutes.
  static const giveUp = Duration(minutes: 2);

  /// Runs [text] and, with the phone's recogniser, keeps listening while
  /// it works. Speech that arrives meanwhile supersedes the request: its
  /// What a replaced turn had already changed before it was stopped, as a
  /// note for the turn that replaces it - so a task it created is not
  /// created twice. Reads are left out. Empty when it changed nothing.
  Future<String> _alreadyDone(
      Future<void> done, AgentTurnResult? Function() result) async {
    try {
      await done.timeout(const Duration(seconds: 3));
    } catch (_) {
      return '';
    }
    final changes = [
      for (final r in result()?.executionRecords ?? const <ToolExecutionRecord>[])
        if (!r.isControlPlane &&
            r.status == ToolExecutionStatus.success &&
            CapabilityGate.capabilityOf(r.toolName) != ToolCapability.read)
          _describeChange(r),
    ];
    return changes.isEmpty
        ? ''
        : '\n\n(Already done before that, do not repeat: '
            '${changes.join('; ')}.)';
  }

  static String _describeChange(ToolExecutionRecord r) {
    final data = r.rawResult is Map ? r.rawResult as Map : const {};
    final name = data['title'] ?? data['name'] ?? r.arguments['title'] ??
        r.arguments['name'];
    final what = ToolLabels.describe(r.toolName);
    return name is String && name.isNotEmpty ? '$what "$name"' : what;
  }

  /// reply is not spoken, its approvals are refused, and the new words are
  /// the next turn - folded into the original when they correct it.
  /// Returns the reply to speak, or the turn that replaced it.
  ///
  /// The opening sentence of a reply is spoken from in here while the rest
  /// is written, when the orchestrator vouches for it. What is returned is
  /// then only what is left to say: null when that is nothing.
  Future<({String? reply, Interruption? next})> _think(String text) async {
    _set(VoicePhase.thinking);
    _opening = null;
    _openingEnded = null;
    final finishing = _finishing;
    if (finishing != null) {
      _finishing = null;
      await finishing.timeout(const Duration(seconds: 5), onTimeout: () {});
      if (_ended) return (reply: null, next: null);
    }
    _timing('thinking');
    var active = true;
    var confirming = false;
    // Cancelled when newer words replace this turn: its request stops on
    // the AI server at once, so the newer turn does not wait behind it.
    final cancel = AiCancelToken();
    String? opening;
    String? said;
    Completer<void>? sayingOpening;
    final progress = _progress = SpokenProgress(
      aloud: _progressAloud,
      speak: (line) {
        _timing('progress', line);
        return speech.speak(line);
      },
      stopSpeaking: speech.stop,
      userTalking: () => _ended || partial.isNotEmpty,
      onChanged: () {
        if (!_ended) notifyListeners();
      },
    );
    final run = AiCancelToken.run(cancel, () => ToolStart.run(
        progress.toolStarted, () => orchestrator.run(
      text,
      scheduleSession: _schedule,
      voiceReply: _turn?.reply,
      // Only with a microphone that hears an interruption meanwhile.
      onFirstSentence: _native == null || _playback == null
          ? null
          : (sentence) {
              // Never over the user, and never into a question of ours.
              if (!active || _ended || confirming || partial.isNotEmpty) {
                return;
              }
              _timing('first sentence', '${sentence.length} chars');
              opening = sentence;
              sayingOpening = Completer<void>();
              _utterances.cancel();
            },
      onConfirm: (tool, input) async {
        if (!active || _ended) return false;
        // Let the sentence under way end before asking anything.
        await sayingOpening?.future;
        if (!active || _ended) return false;
        // The question needs the microphone the listener below is using.
        confirming = true;
        _utterances.cancel();
        try {
          await progress.pause();
          return await _confirmAloud(tool, () => active && !_ended);
        } finally {
          progress.resume();
          confirming = false;
          if (active && !_ended) _set(VoicePhase.thinking);
        }
      },
      // On the lock screen anyone could be holding the phone: reads and
      // local changes only, everything else waits for an unlock.
      policy: locked ? CapabilityPolicy.lockScreen : null,
      userMeta: const {'source': 'voice'},
    )));
    var finished = false;
    AgentTurnResult? result;
    Object? failure;
    final done = run
        .timeout(giveUp)
        .then<void>((r) => result = r, onError: (Object e) => failure = e)
        // The answer waits for the end of a line under way, still listening.
        .then((_) => progress.finish())
        .whenComplete(() => finished = true);
    try {
      if (_native != null) {
        while ((!finished || opening != null) && !_ended) {
          final sentence = opening;
          if (sentence != null) {
            opening = null;
            _opening = said = sentence;
            Interruption? cut;
            try {
              await progress.pause();
              // A progress line just before it may still be echoing.
              cut = await _speak(sentence, justSaid: _progress?.audible);
            } finally {
              _openingEnded = DateTime.now();
              progress.resume();
            }
            if (_ended) {
              cancel.cancel();
              return (reply: null, next: null);
            }
            if (cut != null) {
              active = false;
              sayingOpening?.complete();
              if (cut.kind == InterruptKind.stop) {
                cancel.cancel();
              } else {
                _finishing = done;
              }
              return (reply: null, next: cut);
            }
            sayingOpening?.complete();
            _set(VoicePhase.thinking);
            continue;
          }
          if (confirming) {
            await Future.any(
                [done, Future<void>.delayed(const Duration(milliseconds: 200))]);
            continue;
          }
          final listening = _utterances.listen(
            needsMoreTime: _needsMoreTime,
            finalSilence: const Duration(milliseconds: 500),
            onWords: (words) {
              partial = words;
              progress.yieldFloor();
              notifyListeners();
            },
          );
          // Done while they are silent: stop listening and answer. Done
          // while they are mid-sentence: hear them out first.
          unawaited(done.then((_) {
            if (partial.isEmpty) _utterances.cancel();
          }));
          final heard = await listening;
          partial = '';
          if (_ended) {
            cancel.cancel();
            return (reply: null, next: null);
          }
          if (heard == null || confirming) continue;
          final words = _profile.interpret(NativeListening.stripWake(heard));
          var meant = speechWhileThinking(words);
          String? fastSaid;
          if (meant == WhileThinking.amend) {
            // The word lists only settle the clear cases; the fast model
            // tells an addition from a new request, a cancel or an aside.
            fastSaid = await orchestrator.fastRouter
                ?.speechWhileWorking(request: text, said: words);
            meant = whileThinkingFrom(fastSaid) ?? meant;
          }
          _timing('heard while thinking', '"$words" -> ${meant.name}'
              '${fastSaid == null ? '' : ' (fast: $fastSaid)'}');
          switch (meant) {
            case WhileThinking.ignore:
              continue;
            case WhileThinking.cancel:
              active = false;
              cancel.cancel();
              await progress.stop();
              lines.add(VoiceLine(true, words));
              return (reply: 'Okay.', next: null);
            case WhileThinking.amend:
              active = false;
              cancel.cancel();
              await progress.stop();
              final doneSoFar = await _alreadyDone(done, () => result);
              return (
                reply: null,
                next: Interruption(InterruptKind.correction,
                    '$text\n\n$whileWorking$words$doneSoFar'),
              );
            case WhileThinking.replace:
              active = false;
              cancel.cancel();
              await progress.stop();
              final doneSoFar = await _alreadyDone(done, () => result);
              return (
                reply: null,
                next: Interruption(InterruptKind.correction, '$words$doneSoFar'),
              );
          }
        }
      }
      await done;
      final d = result?.diagnostics;
      _timing(
          'answer ready',
          failure != null
              ? 'failed: $failure'
              : d == null
                  ? '(no diagnostics: fast path)'
                  : 'routing ${d.routingDuration.inMilliseconds}ms, '
                      'tools ${d.toolLoopDuration.inMilliseconds}ms '
                      '${result!.toolsUsed}, '
                      'writing ${d.synthesisDuration.inMilliseconds}ms '
                      '(synthesis ${d.synthesisPerformed}, '
                      'repair ${d.repairPerformed}, '
                      'verified ${d.verificationPerformed}), '
                      '${d.fastHints.isEmpty ? '' : 'fast ${d.fastHints.join('+')}, '}'
                      '${d.draftKeptOver == null ? '' : 'draft kept over ${d.draftKeptOver}, '}'
                      // Why the writer ran, when it did: what the router
                      // asked for, what code wrote, and the draft's fault.
                      'outputs ${[for (final o in d.requiredOutputs) o.name]}, '
                      '${d.deterministicRender == null ? '' : 'rendered ${d.deterministicRender}, '}'
                      '${d.draftRewrittenBecause == null ? '' : 'draft rewritten: ${d.draftRewrittenBecause}, '}'
                      '${(result!.report?.hasWarnings ?? false) || (result!.report?.hasFailures ?? false) ? 'warnings or failures, ' : ''}'
                      'reply ${result!.assistantText.length} chars');
      if (failure is TimeoutException) {
        active = false;
        _utterances.cancel();
        await speech.stop();
        return (
          reply: 'Sorry, that is taking too long - the AI server may be busy '
              'with something else. I will put the answer in the chat when it '
              'is ready.',
          next: null,
        );
      }
      if (failure != null || result == null) {
        return (reply: 'Sorry, that did not work. Please try again.', next: null);
      }
      final reply = result!.assistantText.trim();
      final spoken = said;
      if (spoken != null && reply.isNotEmpty) {
        final rest = EarlySentence.remainder(reply, spoken);
        // Rewritten after all: what they read is what they must hear.
        if (rest == null) {
          return (reply: 'Let me put that better. $reply', next: null);
        }
        return (reply: rest.isEmpty ? null : rest, next: null);
      }
      return (reply: reply.isEmpty ? 'Done.' : reply, next: null);
    } finally {
      active = false;
      final saying = sayingOpening;
      if (saying != null && !saying.isCompleted) saying.complete();
      await progress.stop();
    }
  }

  /// Asks for approval out loud, and takes a spoken yes or no.
  Future<bool> _confirmAloud(String tool, bool Function() active) async {
    if (!active()) return false;
    final action = ToolLabels.describe(tool);
    for (var attempt = 0; attempt < 2; attempt++) {
      final played = await _say(attempt == 0
          ? 'Should I $action? Say yes or no.'
          : 'Sorry, yes or no?');
      if (!played || !active()) return false;
      final heard = await _listen();
      if (!active()) return false;
      final answer = heard == null ? null : spokenYesNo(heard);
      if (heard != null && heard.isNotEmpty) {
        lines.add(VoiceLine(true, heard));
      }
      if (answer != null) {
        _set(VoicePhase.thinking);
        return answer && !await voice.isLocked() && active();
      }
    }
    _set(VoicePhase.thinking);
    return false;
  }

  /// Speaks without taking interruptions, for prompts such as approvals:
  /// whatever was said over it is dropped, so it cannot answer early.
  /// Says [text] and ends the session - with the microphone handed back
  /// to "Hey Exa" first, so the wake word is heard again while the goodbye
  /// is still playing rather than seconds after it.
  Future<void> _goodbye(String text) async {
    _closing = true;
    final native = _native;
    _native = null;
    _utterances.cancel();
    await native?.close();
    await _say(text);
    await end();
  }

  Future<bool> _say(String text) async {
    if (_ended || text.trim().isEmpty) return false;
    lines.add(VoiceLine(false, text));
    _set(VoicePhase.speaking);
    final played = await speech.speak(text);
    _native?.discard();
    // Whatever was said before this has died away: a one-word answer to a
    // question must not be taken for its echo.
    _openingEnded = null;
    return played;
  }

  /// Speaks with the microphone open and returns what the user said over
  /// it, if anything.
  Future<Interruption?> _speak(String text,
      {bool allowSchedule = false,
      bool announcement = false,
      String? justSaid}) async {
    final playback = _playback;
    if (playback == null) {
      await _say(text);
      return null;
    }
    if (_ended || text.trim().isEmpty) return null;
    lines.add(VoiceLine(false, text));
    _set(VoicePhase.speaking);
    _timing('speaking', '${text.length} chars');
    final cut = await playback.play(text,
        allowSchedule: allowSchedule,
        announcement: announcement,
        justSaid: justSaid);
    // Played out: the last words still in the recogniser are Exa's own.
    if (cut == null) _native?.discard();
    return cut;
  }

  /// One utterance, or null when nothing was said. The turn ends after a
  /// real silence, not at the recogniser's first pause - see
  /// [UtteranceListener].
  /// `--dart-define=EXA_VOICE_DEBUG=true` logs when each step of a turn
  /// happened, counted from the last change in what was heard - roughly
  /// when the user stopped talking. Phonon's first audio is logged by the
  /// player (ExaPcmPlayer) on the same clock.
  static const _debug = bool.fromEnvironment('EXA_VOICE_DEBUG');
  DateTime? _lastWords;

  void _timing(String step, [String detail = '']) {
    if (!_debug) return;
    final since = _lastWords == null
        ? '?'
        : '${DateTime.now().difference(_lastWords!).inMilliseconds}';
    debugPrint('exa-timing +${since}ms $step $detail');
  }

  /// "Remind me to..." is given time, whoever is speaking.
  bool _needsMoreTime(String words) =>
      _profile.needsMoreTime(words) || TurnEnd.trailsOff(words);

  Future<String?> _listen({
    bool fastSchedule = false,
    bool announcement = false,
    String? initial,
    Duration? noSpeechFor,
  }) async {
    if (_ended) return null;
    DateTime? firstWords;
    partial = initial ?? '';
    _set(VoicePhase.listening);
    final heard = await _utterances.listen(
      needsMoreTime: !fastSchedule
          ? null
          : announcement
              ? _profile.needsMoreTime
              : _needsMoreTime,
      // A whole question need not wait out the recogniser's own pause. Not
      // for approvals or announcements, where a short answer decides, nor
      // when carrying on from words said over Exa.
      soundsComplete:
          fastSchedule && !announcement && _native != null && initial == null
              ? (text) =>
                  !_needsMoreTime(text) &&
                  (_schedule.preview(text) != null || TurnEnd.complete(text))
              : null,
      initial: initial,
      noSpeechFor: noSpeechFor,
      onStablePartial: fastSchedule ? _turn?.prepare : null,
      // The phone's recogniser has already waited out 0.8 s of silence
      // before it finalises, so finish almost at once: anything said after
      // that is still heard while Exa works on the request. Android's
      // recogniser finalises at any breath.
      finalSilence: _native != null
          ? const Duration(milliseconds: 150)
          : fastSchedule && _servers != null
              ? const Duration(milliseconds: 750)
              : null,
      fastFinal: fastSchedule
          ? (text) => _schedule.preview(text) != null ||
              (_turn?.prepare(text) ?? false)
          : null,
      onWords: (text) {
        partial = text;
        _lastWords = DateTime.now();
        firstWords ??= _lastWords;
        notifyListeners();
      },
    );
    partial = '';
    _timing('heard', heard ?? '(nothing)');
    if (heard == null) return null;
    final mine = _playback == null
        ? heard
        : _playback!.userTurn(heard,
            interrupted: initial != null, firstWords: firstWords);
    if (mine == null) {
      // Only Exa's own reply, heard back: not a turn. Keep listening.
      _timing('dropped own reply');
      return _listen(
        fastSchedule: fastSchedule,
        announcement: announcement,
        noSpeechFor: noSpeechFor,
      );
    }
    final said = NativeListening.stripWake(mine);
    // Spoken approvals and announcement replies must be classified verbatim.
    return fastSchedule && !announcement ? _profile.interpret(said) : said;
  }

  /// Tap on the orb to stop playback and return to listening.
  Future<void> interrupt() async {
    if (phase == VoicePhase.speaking) {
      _playback?.cancel();
      await speech.stop();
    } else {
      // While it works, a tap silences the progress line, not the request.
      _progress?.yieldFloor();
    }
  }

  void _releaseSession() {
    _renewMic?.cancel();
    unawaited(_activity?.end());
    _activity = null;
  }

  Future<void> end() async {
    if (_ended) return;
    _ended = true;
    _closing = true;
    _releaseSession();
    _playback?.cancel();
    await speech.stop();
    _utterances.cancel();
    await _native?.close();
    if (_stt.isListening) await _stt.cancel();
    _set(VoicePhase.ended);
    final again = _relaunch;
    if (again != null) {
      _relaunch = null;
      _ended = false;
      _closing = false;
      _running = false;
      await _begin(again);
      return;
    }
    await _launches?.cancel();
    await voice.finishSession();
  }

  void _set(VoicePhase next) {
    phase = next;
    notifyListeners();
  }

  @override
  void dispose() {
    _ended = true;
    _releaseSession();
    _playback?.cancel();
    _utterances.cancel();
    speech.stop();
    unawaited(_native?.close());
    _stt.cancel();
    _launches?.cancel();
    super.dispose();
  }
}

/// The voice session's whole UI: the orb, what was said, and a way out.
class VoiceSessionScreen extends StatefulWidget {
  const VoiceSessionScreen({super.key, required this.controller});

  final VoiceSessionController controller;

  @override
  State<VoiceSessionScreen> createState() => _VoiceSessionScreenState();
}

class _VoiceSessionScreenState extends State<VoiceSessionScreen> {
  VoiceSessionController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.addListener(_changed);
    c.start();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    c.removeListener(_changed);
    c.dispose();
    super.dispose();
  }

  String get _status => switch (c.phase) {
        VoicePhase.starting => 'Starting...',
        VoicePhase.speaking => !c.canCutIn
            ? 'Exa is speaking - tap to interrupt'
            : 'Talk any time to interrupt',
        VoicePhase.listening =>
          c.partial.isEmpty ? 'Listening...' : c.partial,
        VoicePhase.thinking => c.working ?? 'Thinking...',
        VoicePhase.ended => c.problem ?? 'Goodbye',
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final recent = c.lines.length > 6
        ? c.lines.sublist(c.lines.length - 6)
        : c.lines;
    return Scaffold(
      backgroundColor: ExaColors.surface,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
            children: [
              Row(
                children: [
                  Icon(c.locked ? Icons.lock_outline : Icons.lock_open,
                      size: 16, color: ExaColors.textSecondary),
                  const SizedBox(width: 6),
                  Text(
                    c.locked
                        ? 'Locked - Exa can read and add, not send or delete'
                        : 'Exa voice',
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: ExaColors.textSecondary),
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: 'End',
                    icon: const Icon(Icons.close),
                    onPressed: c.end,
                  ),
                ],
              ),
              Expanded(
                child: ListView(
                  reverse: true,
                  children: [
                    for (final line in recent.reversed)
                      Align(
                        alignment: line.fromUser
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: Container(
                          margin: const EdgeInsets.symmetric(vertical: 4),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 10),
                          constraints: BoxConstraints(
                              maxWidth:
                                  MediaQuery.of(context).size.width * 0.8),
                          decoration: BoxDecoration(
                            color: line.fromUser
                                ? ExaColors.accentContainer
                                : ExaColors.surfaceHigh,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Text(
                            line.text,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: line.fromUser
                                  ? ExaColors.onAccentContainer
                                  : ExaColors.textPrimary,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              GestureDetector(
                onTap: c.interrupt,
                child: ExaOrb(
                  size: 96,
                  thinking: c.phase == VoicePhase.thinking ||
                      c.phase == VoicePhase.speaking,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                _status,
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyLarge
                    ?.copyWith(color: ExaColors.textSecondary),
              ),
              const SizedBox(height: 8),
              Text(
                "Say \"goodbye\" when you're done.",
                style: theme.textTheme.labelSmall
                    ?.copyWith(color: ExaColors.textSecondary),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
