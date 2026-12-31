# Always-on Exa

**Architecture proposal · December 2026 · First implementation in progress**

### Available in this branch

#### Tune recognition for Trinidadian English

Open **Settings → Voice & assistant → Speech recognition**. Both switches
start off. Save changes and start a new conversation.

- **Trinidadian English** handles common spoken requests in voice sessions
  and headset conversations. For example, “Wah next on meh schedule today?”
  reaches the existing schedule handler. “Doh send dat yet” keeps the
  negative instruction. “Just now” stays as spoken. If a segment ends in
  an unfinished phrase like “remind meh to call”, Exa waits up to 2.5 seconds
  for the rest instead of using the short final pause.
- **Trinidad and Tobago place names** uses the bundled recognizer
  with [sherpa-onnx hotwords](https://k2-fsa.github.io/sherpa/onnx/hotwords/index.html).
  The [place list](../packages/exa_voice/android/src/main/assets/trinidad-tobago.txt)
  contains 26 names split into pieces from the model's case-sensitive tokens.txt.
  This switches the native decoder to modified beam search, which can cost
  more CPU. Turn it off if speech lags or unrelated words turn into places.
  It is available only with the bundled recognizer.
- **Personal corrections** apply to whole words or phrases in the completed
  request. For example, enter `pee arco = Piarco` if that is what you hear
  repeatedly. The longest matching phrase wins. Corrections are stored in
  the app's secure storage. Delete a line and save to forget it. The rules
  bypass dictation and spoken approvals.

**Practice on this phone** uses the native microphone for up to 25 seconds.
It displays what Exa heard and a preview with your current edits. It saves
no recording, calls no agent and sends no message. For a useful comparison,
try the same commands at natural speed with place names off and on. Include
some ordinary requests without local names and check for false matches.
Save the place-name switch before each comparison.

The command rules use original examples informed by Susanne Mühleisen's
[Trinidad English Creole survey](https://apics-online.info/surveys/6) and
[description of negative commands](https://apics-online.info/valuesets/6-56).
Keston Smith's [Trinidad English Creole to English Dataset](https://data.mendeley.com/datasets/n4259kw9y7/1)
(2022, CC BY 4.0) is a reference for future text evaluation. No corpus or
additional speech model is bundled. Text rules cannot recover words that
the recognizer missed entirely.

#### Connect a voice session

In **Settings → Voice & assistant → Voice servers**, paste the two
URL and key pairs together, or enter each one. Use the HTTPS Ollama
origin for Qwen and the HTTPS base ending in `/v1` for Phonon. Check
both addresses before choosing **Save and enable**. On a private
network the phone must also be connected to that network.

**Test both servers** sends a synthetic greeting directly to Qwen and plays
it through the Android PCM player. It reports time to the Qwen response
and total time to the first Phonon bytes. It skips local greeting shortcuts
and never substitutes the phone voice. **Test quick reply** uses the normal
local greeting path and measures the time to the first Phonon audio bytes.
**Disconnect and remove keys** removes the
secure storage record. End any existing session before changing servers.
The addresses and credentials are never bundled with the app.

Start **Open the voice session** or use the headset in chat. Say “Hello
Exa”, then ask “What's next on my schedule today?” or give the main
agent a task. The existing AI provider still needs to be configured for
tasks. The phone handles wake detection and speech recognition.

#### One microphone from “Hey Exa” onwards

[VoiceAudio](../packages/exa_voice/android/src/main/kotlin/com/brightforge/exa/voice/VoiceAudio.kt)
owns the microphone. In standby its audio goes to the keyword spotter. When
the spotter hears “Hey Exa”, recording continues. The bundled streaming
recogniser (NVIDIA Nemotron Speech Streaming EN 0.6B, int8, ~660 MB in the APK) transcribes from
1.5 seconds before the detection. Say “Hey Exa, what's next on my schedule?”
in one breath. The request is transcribed while the voice screen starts.
[NativeListening](../lib/services/voice/native_listening.dart) removes the
leading “Hey Exa” and holds anything said before the session listens. The
spotter fires only after a short pause following the phrase, and 250–400 ms
into the next word. Pre-roll keeps that word.

**Settings → Voice & recording → Microphone** picks the input for all of this:
the speaker mic (default), the phone's own mic, or a connected Bluetooth, wired
or USB one. [Microphones](../packages/exa_voice/android/src/main/kotlin/com/brightforge/exa/voice/Microphones.kt)
holds the choice, and an open microphone follows it within a second. If a chosen
headset drops, Exa uses the speaker mic until it returns. A Bluetooth mic
carries Exa's voice too and keeps the headset in call mode while Exa listens.
Real calls keep their own route. Android's own recogniser follows a headset
choice, but picks its own mic when the phone mic is chosen.

Recognition runs entirely on the phone, locked or unlocked, and audio stays
in memory. The session holds the microphone as a lease. The app renews it
every 20 seconds, and it lapses after a minute without renewal. Chat's
headset mode uses the same recogniser. On a build without the model, or
with `--dart-define=EXA_NATIVE_ASR=false`, Exa hands the microphone to
Android's recogniser as before.

One model gives the live words, decides where a sentence ends and writes the
final text. It replaced a pair (Kroko live, Parakeet for the final) in
December 2026. On 16 synthetic voice commands (142 words) it got 1 word wrong
clean and 3 in noise, against 4 and 5 for the pair, mostly number style. No
Trinidadian speech has been measured. On a Galaxy S25 with two threads it
needs about 0.1 s of work per second of speech, loads in 2-3 s and uses about
0.8 GB. Audio is queued while it loads. It is released a minute after a
session ends, so standby stays light.

It works in 560 ms steps, and a sentence ends after 1.2 s of quiet: at 0.8 s
it lost the first word after some mid-sentence pauses. Finals usually have no
closing full stop. Logcat (`ExaAudio`) records load and per-sentence times,
never words.

[TurnEnd](../lib/services/voice/turn_end.dart) shortens or lengthens that wait
from the words. A whole question or lookup ("what's on my calendar tomorrow")
ends the turn 750 ms after the last new word, without waiting for the final.
One that stops where a sentence cannot ("remind me to") gets 2.5 s, whoever is
speaking. Anything that sends, writes or changes something, ends in a number,
or is not clearly complete keeps the normal wait. So do approvals,
announcements and speech carried on from an interruption. The late final is
not heard twice; words added to it reach Exa as an addition to the request.

- [VoiceTurn](../lib/services/voice/voice_servers.dart) handles exact greetings,
  thanks and microphone checks locally. Phonon still speaks those replies.
  The session primes Qwen with a synthetic prompt while the microphone starts.
  For other recognized social phrases, a partial transcript that stays the
  same for 150 ms can start inference before Android returns its final text.
  Exa waits for the final turn before speaking or writing to chat. A changed
  request discards the preliminary reply. Commands never run speculatively.
  An invalid decision, a handoff or a timeout after 1.8 seconds sends the original
  turn through Exa's normal pipeline. Only Exa handles tools and approvals.
- [SpokenProgress](../lib/services/voice/spoken_progress.dart) says what Exa
  is doing while a request takes a moment: "Checking your schedule." Lines are
  fixed sentences ([ToolProgress](../lib/agent/services/tool_progress.dart))
  chosen by the tool that starts, never the model's reasoning, and hold no
  personal data. `ToolRegistry.execute` sends the signal
  ([ToolStart](../lib/agent/services/tool_start.dart)) after its approval and
  permission checks, so every tool is covered and a refused action is never
  announced. Nothing is said in the first 1.5 s; after that, at most three
  lines per request. With no tool after 4 s Exa says "One moment."; after 8 s
  of quiet, "Still working on it." The microphone stays open, and Exa's own
  line is filtered out of what it hears. An answer waits up to 2.5 s for a
  line to end. Settings > Voice & recording > Say what it is doing turns the
  voice off and keeps the line on screen.
- [EarlySentence](../lib/agent/services/early_sentence.dart): the first
  sentence of a reply is spoken while the rest is still being written. The
  orchestrator allows it only on a turn that has looked things up or needed no
  tools, when the draft so far passes the checks a finished draft does. A
  sentence that claims something was done, promises something or announces a
  lookup is never said early. Neither is one from a turn that changed
  anything, had a failure, or whose list is written in code. The rest follows
  without repeating it. If the finished reply turns out different, Exa says
  "Let me put that better" and reads it whole. Approvals wait for the sentence
  to end. It needs the bundled recogniser.
- [Phonon](../lib/services/voice/phonon_playback.dart) receives spoken text,
  including potentially private results. Exa plays English 24 kHz PCM as
  it arrives. The session warms both HTTPS connections in parallel and
  keeps one idle connection per server for up to a minute between turns.
  Failure before playback uses Android TTS. Interruption or loss
  of audio mid-sentence stops the stream without repeating the reply.
  Phonon also speaks over the lock screen, so announcement text reaches
  your Phonon server while the phone is locked. Qwen answers social
  phrases when the phone is locked. Tool use while locked keeps the
  lock-screen policy. Music ducks while Phonon speaks.
- [BargeInPlayback](../lib/services/voice/barge_in_playback.dart) keeps the
  microphone open while Exa speaks. Talk over any answer to stop it. What
  you say becomes the next turn, and you can keep talking. “Wait” or “Hey
  Exa” pauses, and “Stop” ends the session. Exa's own voice is ignored,
  even when misheard. So are listening noises and a lone “yes”. Speech
  over Exa cannot approve a tool. Speech over an approval prompt is
  discarded, so the answer must follow the prompt. Tapping the orb also
  interrupts. With Android's recogniser instead of the bundled model, the
  same rules apply on Android 12+ with on-device recognition.
- When Exa first speaks in a conversation, the phone switches to call
  audio until the session ends. The microphone reopens as
  `VOICE_COMMUNICATION`, the phone enters communication mode, and Phonon
  plays as call audio through a headset, or the loudspeaker if none is
  connected. On the Galaxy S25, the echo canceller attached in
  voice-recognition mode, but the recogniser still heard Exa's replies
  word for word. Phonon volume follows the call volume during a
  conversation. Android TTS fallback still plays as media, so the text
  echo guard covers it. To interrupt, say at least two new words of three
  or more letters. Near-misses of Exa's own words do not count.

#### Live transcription in Transcribe

Transcribe records locally with the same bundled recogniser. When native
ASR is available, the editor opens an isolated practice session (it never
joins a voice conversation): the model gives
the live words and then the finished sentence, and the leading wake phrase is not
stripped because dictation is literal. Finished sentences append to the
document; the live partial only replaces the sentence still being spoken,
and the text stays editable between recordings. Personal corrections and
spoken-request interpretation bypass dictation.

On builds or devices without the native model, live dictation falls back to
Android's recogniser. A finalized `onPartialResults` segment
(`final_result=true`) is appended, an empty final never erases the live
sentence, partials are banked across automatic engine restarts and at
pauses, and a late final from an ended session is ignored. Stopping,
saving, summarizing or extracting tasks flushes the trailing partial into
the document.

#### Recording conversations

Opt-in, off by default. `ConversationRecorder` gets the same 100 ms blocks as
the wake-word spotter; it never opens a microphone of its own.

- **Start on a voice, not on a noise.** `SpeechDetector` (Silero VAD, 0.6 MB)
  decides. The first version used loudness: a tap became a 2-second
  recording, a fan recorded until the size cap, and somebody talking across
  the room never started it.
- **End** after 10 s without speech, or carry on in a new file at 4 minutes.
  A segment with under 1.5 s of speech is deleted. That includes calls, where
  Android often hands apps silence.
- **Process at once.** Saving starts `ExaJobService` 15 s later (held back
  while more is being recorded). Every background pass runs
  `JobRunner.processRecordings`: import, transcription, then task proposals. It
  does not depend on a chat-sync job.
- **One notification**, only when there are tasks to approve. Saving and
  transcribing are silent.

To see what the recorder decides, lengths and levels only, never words:
`adb logcat -s ExaRecorder ExaAudio ExaRecordingSpool ExaJobService`.

#### Announcements you can answer

When “say it out loud” is on, Exa reads an announcement over the lock
screen and then asks “Want to talk about it?”. It skips the question when
the announcement already asked one. Say “no”, “not now” or “maybe later”,
during or after it, to dismiss it. Say “yes” to start, or say what you
want directly, such as “When is it due?”. Silence ends the session, and
the notification stays. Quiet hours still keep Exa silent.

To test the server protocol without a microphone, supply
`EXA_QWEN_URL`, `EXA_QWEN_KEY`, `EXA_PHONON_URL` and `EXA_PHONON_KEY`
as process environment variables. Run `dart tools/test_voice_servers.dart`
from `exa_mobile`. It uses synthetic speech prompts and reports the time
from submitting text to the first audio bytes, excluding speech recognition
and Android playback. It distinguishes locally chosen replies from replies
that wait for Qwen.

#### Local schedule reads

Ask “What's next on my schedule today?” in chat, the overlay or the
dedicated voice session. Follow with “Actually, tomorrow.” The exact
English requests in [NextSchedule](../lib/agent/orchestrator/local_schedule.dart)
read local events through the normal tool registry, even without a model
key. The correction window lasts two minutes in the same conversation
and closes on a different topic. Timings in `local_schedule_ms` measure
the local lookup and rendering stage only.

The dedicated voice session starts listening without a greeting. Try
saying “Actually, tomorrow” while a schedule answer plays. Exa reads
tomorrow's events instead. Tap the orb if the recognizer misses an
interruption.

Use `--dart-define=EXA_INSTANT_SCHEDULE=false` to turn off the shortcut,
fast endpoint and spoken schedule corrections. The rest of this document
describes the target architecture. Exa now records audio continuously and
accepts spoken interruptions. A native full-duplex speech model remains
future work. Echo cancellation depends on the phone. Test interruptions
on each target device.

Keep wake detection on the phone. Once awakened, Exa listens while it
speaks, answers simple questions directly from local records and lets the
existing agent work on longer requests. The user can correct a request
without waiting for the answer to finish.

> **You** — Hey Exa, what's next on my schedule today?
>
> **Exa** — At three, your supplier review with…
>
> **You** — Actually, tomorrow.
>
> **Exa** — Tomorrow starts at nine with the design review.

The important detail is that the correction stops the speaker immediately.
The old answer cannot start playing again when a late callback arrives.
Both answers use the saved schedule. A live calendar refresh is a separate
request with its own progress and failure states.

## Starting point and planned changes

The [ModelScope demo](https://x.com/ModelScope2022/status/2130293826627760319)
features Sophon-Realtime-v2-29B. Its [paper](https://arxiv.org/abs/2612.12517)
describes concurrent speech and reasoning, with a check before speaking a
conclusion. Apply that principle at the app boundary. Exa can speak a
verified first fact while gathering the rest. Only the device can authorize
an action and report what its tools accomplished.

| Original behavior | Proposed change |
|---|---|
| [WakeWordService](../packages/exa_voice/android/src/main/kotlin/com/brightforge/exa/voice/WakeWordService.kt) already spots “Hey Exa” locally, then hands off the mic. | **Done:** the detector runs on `VoiceAudio`, which keeps recording into the recogniser, so the words after the wake phrase are kept. |
| [UtteranceListener](../lib/services/voice/utterance_listener.dart) waits 2.5 seconds after a changed or final recognition result to protect mid-sentence pauses. | Use streaming turn detection in live sessions. Keep the existing listener as a fallback for devices without duplex support. |
| [VoiceSessionController](../lib/features/voice/voice_session.dart) greets, listens, awaits a whole turn, then speaks. Its four-second holding message fills silence. Tapping interrupts playback only. | Capture and playback run concurrently. Begin listening immediately on wake. A short cue can indicate readiness without talking over a request. |
| [AgentOrchestrator](../lib/agent/orchestrator/agent_orchestrator.dart) selects an AI provider before routing. Chat can receive model deltas before verification. | Resolve a small set of exact local reads before provider selection. Emit structured progress and verified answer segments for longer turns. |
| [Chat](../lib/features/assistant/chat_controller.dart) and [overlay](../lib/features/overlay/overlay_chat_controller.dart) each reject a second send while busy. | Accept new input during work. Expose **Stop**, **Correct** and **Keep working** for active requests. |

## Runtime

```mermaid
flowchart TD
    K["Phone · local wake detector or side button"] --> A["Native audio session · capture and playback"]
    A -->|audio frames| R["Streaming speech adapter · active session only"]
    R -->|speech and transcript events| C["Session coordinator"]
    T["Chat and overlay"] --> C
    C -->|exact local read| F["Local request handler"]
    C -->|other requests| O["AgentOrchestrator"]
    F --> G["Confirmation and ToolRegistry · permissions and audit"]
    O --> G
    G <--> D[("SQLite and configured services")]
    G -->|execution records| V["Verified results and speech policy"]
    O -->|progress and checked answers| V
    V -->|current turn only| C
    C -->|approved speech or stop| A
    C -->|status and answer| T
    B["JobRunner and BrainPass"] -->|suggestions and completed work| D
    D -->|pending results on resume| C
```

### 1. Standby stays local

Keep the existing opt-in microphone foreground service, visible notification
and stop action. The detector never streams audio off the phone, polls a
remote model or records to disk.
Use one native audio owner in `exa_voice`. At wake, switch its destination
from keyword spotting to session capture. Keep a bounded in-memory buffer
of **post-wake** frames while Flutter starts. Discard on failed activation,
timeout or stop. Replace the fixed five-minute microphone handback with
a renewable session lease so long conversations and crashed sessions both
release the mic correctly.

Android [restricts starting microphone services from the background](https://developer.android.com/develop/background-work/services/fgs/restrictions-bg-start).
Start listening from the visible setup flow. If the OS stops it and restart
is unavailable, show the actual state and offer a restart on next open.
Keep the side button and tap-to-talk available. Evaluate the user-selected
[VoiceInteractionService](https://developer.android.com/reference/android/service/voice/VoiceInteractionService)
separately for devices where persistent availability is essential.

### 2. One conversation, independent input and output

Move the loop out of the voice widget into a testable `SessionCoordinator`.
Track listening, work and playback independently. Keep the audio queue
short and flush it on the phone. A slow network must never delay **Stop**.
Use echo cancellation with the playback signal as a reference. Duck audio
on likely user speech, then distinguish a correction from a cough, echo or
“mm-hm” before discarding the answer. Provide push-to-talk when the audio
route cannot reliably separate the two voices.

The coordinator owns one session per active surface. Share a Dart library
across the Flutter engines and persist turn ownership and status in SQLite.
An in-memory singleton cannot coordinate these engines. Reuse
[activity claims](../lib/data/repositories/agent_activity_repository.dart)
to signal busy time from wake through session end. Keep new idle work out
of that window. Let running background work yield between calls. Reserve
interactive inference capacity where possible, since a running digest can
otherwise monopolize a single local server.

**Between conversations**, keep scheduled sync and [BrainPass](../lib/agent/brain/brain_pass.dart)
independent of the microphone. Reuse their saved results, open questions
and pending approvals. For example, when a digest finds a conflict, a tap
on its notification should open Exa with both event IDs already available.
Recheck those events before suggesting a change. Respect quiet hours and
the user's spoken follow-up settings. A job completing during a conversation
can update the screen without seizing the speaker.

For **Keep working**, record the unfinished read, its source IDs and the
originating turn in SQLite before releasing the session. Have the existing
job runner claim it and deliver the result to that turn. Limit this handoff
to resumable reads. No live microphone, conversational approval or unlocked
device privileges transfer to a worker.

### 3. Answer from the cheapest reliable source

| Request | First useful response | Work behind it |
|---|---|---|
| “What's next on my schedule today?” | “Your next event is the supplier review at three.” | Match a complete, unambiguous request. Run `list_schedule` through the registry, select the earliest future event today and render its saved time and title. No AI key needed. |
| “What's next, and did Sam send the agenda?” | “Your next event is the supplier review at three. I'll check for the agenda.” | The agent releases the checked schedule result while mail lookup continues. Report a failed mail search separately. |
| “Send Sam the revised quote.” | “Which Sam?” if ambiguous, otherwise an approval prompt when required. | Resolve recipient and document, apply the current policy, execute and report the recorded outcome. |

Start with the single schedule read. Use the user's local day and separate
events from reminders. Handle ties and empty days explicitly. Say “On your
saved schedule…” when live freshness is unknown. Any ambiguity, attachment,
correction without a clear referent or additional intent goes to the full
orchestrator. Partial transcripts can warm resources. They cannot authorize
tools, persist a user message or trigger a write.

Use one turn ID allocated before routing. Share permission checks,
behavior constraints, tool records, entity references for follow-ups,
audit and final delivery across both paths. A local miss passes the same
turn to the orchestrator once. Keep [System One](../../tools/system_one/README.md)
optional for routing hints. It returns choices and probabilities, so it
doesn't need to sit between the user and a spoken answer.

### 4. Decide what can be spoken

Give the coordinator a typed stream carrying `sessionId`, `turnId`,
`revision` and a monotonically increasing sequence number. Keep
`AgentOrchestrator.run()` returning its final result for existing callers.
Add an optional event sink and cancellation handle for live clients.

| Event | What the user hears |
|---|---|
| `workStarted` | One brief, specific status if a real operation has started and the answer is slow. Skip it when a result is ready. |
| `factReady` | A complete clause rendered from a successful read with record IDs, scope and freshness. Skip partial facts that depend on unresolved steps. |
| `approvalRequired` | A device-rendered prompt naming the exact action, target and material details. |
| `turnFinished` | The verified answer, omitting segments already played. Write one coherent assistant message to chat. |
| `interrupted` or `failed` | Silence stale audio. Preserve any confirmed effects and tell the user about unresolved outcomes. |

Never pipe raw `onDelta` text from the tool loop into speech. It may be
revised or contradicted later. Use deterministic templates for early
facts and run the applicable behavior checks and
[ResponseGateway](../lib/agent/services/response_gateway.dart) before
playback. Withhold a failed segment, including unsupported dates that the
gateway currently only flags. Use [TurnVerifier](../lib/agent/services/turn_verifier.dart)
and the execution report for completion claims. Track the last segment
actually played so a correction refers to what the user heard.

### 5. Interrupting speech and cancelling work

On a confirmed interruption, flush playback, advance the revision and
reject older events at both the audio queue and UI. Suspend pending
actions while the new request is understood. A correction replaces the old
plan. An unrelated request can leave an earlier read running for chat.
If the intent is unclear, ask before resuming any pending change.

* **Before dispatch** — Invalidate old approvals. Bind a confirmation to
  the current revision, tool, target and canonical arguments. Accept only
  an unambiguous response after the full prompt. “Yes, but send it to Jo”
  changes the request. Recheck the lock state and capability policy at
  dispatch, including for workflow steps. On relock, pause private playback
  and require unlock before continuing it. Retain existing grant and autonomy
  rules. A voice connection grants no additional permissions.
* **At dispatch** — Use a short SQLite transaction to claim a pending
  operation only if its revision is still current. Cancellation competes
  for the same row. Keep network calls outside the transaction. Reuse the
  existing [idempotency key](../lib/agent/services/idempotency_service.dart)
  and stable turn ID on recovery. Record successful effects even if their
  originating speech has been interrupted.
* **After dispatch** — A stopped speaker cannot undo a send. If the result
  is unknown, reconcile with the provider or show “I couldn't confirm
  whether it sent.” Never blindly retry. On process death, expire pending
  spoken approvals and recover outstanding results from the ledger.

## Voice provider choice

**Ship a local baseline and compare small voice models with Sophon on a
user-controlled host.**
Keep the voice provider independent of the existing text AI setting.

Start with [AmphionLive 1.7B](https://huggingface.co/AmphionLive/AmphionLive-1.0-1.7B)
as a conversation layer. Its [serving guide](https://github.com/AmphionTeam/AmphionLive)
budgets 16 GiB of free GPU memory for a single call with the NF4 Talker.
That is a server experiment. Test a single delegation operation that
passes the user's request and revision to Exa. Exa should choose the
tools, enforce permissions, and send progress or results back to the
conversation. Measure missed handoffs and unnecessary delegations before
choosing a checkpoint. The [Sophon 4B builds](https://github.com/adventists-ai/sophon-realtime)
support interruption but lack native Live delegation.

The [Windows AmphionLive runner](../../tools/amphion_live/README.md)
can test recorded questions locally using CPU inference and Windows speech
synthesis. It has no connection to the phone or the agent. A warm test
question took about 12 seconds before playback, well above the target below.

* **Phone** — Use native streaming capture, local voice activity detection,
  an offline streaming recognizer and Android TTS with an installed offline
  voice. Validate language and device support before offering offline mode.
  The current [secondary Flutter engine](../lib/services/overlay/overlay_agent_stack.dart)
  cannot load the main app's Gemma client. Local schedule reads can still
  work there. Fall back to the existing turn-based session if necessary.
* **Optional Sophon trial** — Use the [v2 Live gateway](https://github.com/adventists-ai/sophon-realtime/blob/main/live/README.md)
  over authenticated WSS at `/v1/live/sessions` with client delegation.
  Only send active-session audio after explicit opt-in. Treat
  `session.delegation.created` as a suggested request, cross-check it
  against the user's utterance and route it through Exa. Never hand over
  credentials, unrestricted tools or the database.

The gateway can paraphrase results and emit audio before the app can
check its transcript. For the trial, isolate free conversation from
personal assistant work. In assistant mode, mute autonomous provider audio
and use local speech for checked segments and confirmations. Test native
Sophon speech separately on non-sensitive conversation. Expand its role
only if the adapter can gate speech **before** playback. On disconnect,
discard queued provider audio and offer the local path without resending
the request or switching providers behind the user's back.

## What counts as instant

These are proposed product targets for a warm session on a reference
Android phone. The [model card's best case](https://huggingface.co/adventists-ai/Sophon-Realtime-v2-29B)
of 250 ms to the first word does not establish end-to-end Exa latency.

| Measurement | p50 | p95 |
|---|---:|---:|
| User starts interrupting → speaker falls silent | 100 ms | 200 ms |
| Last spoken sound → first audible word of a local answer | 500 ms | 1 s |
| Typed submission → first visible local answer | 100 ms | 250 ms |

Measure from the actual end of recorded test speech, including the wait
for turn detection. Record first sound, first useful fact and final
completion separately. A chime or “One moment” earns no credit. Report
cold wake, warm follow-up, Bluetooth, offline and busy-server results
separately. Track clipped requests, false interruptions, idle battery use
and bytes sent during standby. Keep production timing logs free of audio
and transcript content.

## Delivery order

1. **Instrument and prove one read.** Add timing to the existing session
   and implement the saved-schedule example behind a flag in chat and
   voice. Test denied permission, no model key, midnight, ties, reminders,
   follow-up context and exactly one history entry per speaker per turn.
2. **Make the example interruptible.** Add the native audio owner,
   coordinator and event stream. Test the opening dialogue on a physical
   phone, including mid-sentence pauses, speaker echo, Bluetooth and a
   session longer than five minutes. Compare with the original listener.
3. **Connect the full agent.** Share events with the overlay. Inject a
   slow mail lookup, a correction during confirmation, a lock change,
   duplicate callbacks and process death during a send. Require zero
   duplicate effects, stale speech or superseded approvals in these tests.
4. **Compare Sophon on the same recordings.** Evaluate useful-answer
   latency, interruption quality, privacy and compute cost against the
   phone baseline. Keep the current voice path available for rollback.
