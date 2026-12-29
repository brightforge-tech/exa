package com.brightforge.exa.voice

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AudioEffect
import android.media.audiofx.NoiseSuppressor
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.k2fsa.sherpa.onnx.EndpointConfig
import com.k2fsa.sherpa.onnx.EndpointRule
import com.k2fsa.sherpa.onnx.FeatureConfig
import com.k2fsa.sherpa.onnx.OnlineModelConfig
import com.k2fsa.sherpa.onnx.OnlineRecognizer
import com.k2fsa.sherpa.onnx.OnlineRecognizerConfig
import com.k2fsa.sherpa.onnx.OnlineStream
import com.k2fsa.sherpa.onnx.OnlineTransducerModelConfig

/**
 * The one owner of Exa's microphone.
 *
 * In standby the audio goes to the "Hey Exa" spotter ([Standby], set by
 * [WakeWordService]). When the phrase is heard the recording does not
 * stop: the same audio, from [PRE_ROLL] before the detection, goes to the
 * streaming recogniser, so whatever follows "Hey Exa" is transcribed while
 * the voice session is still starting. The session keeps the microphone
 * open while Exa speaks, which is what lets the user interrupt.
 *
 * Audio is only ever held in memory: a ring of the last [PRE_ROLL] samples
 * and, while the recogniser loads, a queue capped at [MAX_QUEUED]. Both are
 * dropped when the session ends.
 *
 * Every capture path uses the microphone the user chose ([Microphones]). By
 * default that is the speakerphone communication route ([SpeakerAudio]): VOICE_COMMUNICATION with the loudspeaker selected, so the
 * platform audio policy can choose the phone's far-field/back microphone
 * instead of the close-talk mic. While Exa speaks in a session the phone
 * also enters call-style communication mode ([enterCallAudio]), the setup in
 * which its echo canceller is given what the speaker plays. The mode switch
 * happens when Exa first speaks, never at the wake word, so the reopen cannot
 * cut a request short; the session stays in call audio until it ends. An
 * actual phone or app call keeps control of the route while it is active.
 *
 * A session is a lease: [begin] takes it, [renew] extends it, and it lapses
 * after [LEASE_MS] without a renewal, so a session that crashed cannot keep
 * the microphone.
 *
 * One model does all the transcribing: a streaming recogniser (Nemotron) gives
 * the live words, decides where a sentence ends, and its text at that point is
 * the sentence's final. Saved recordings ([RecordingTranscriber]) share the
 * same instance. It is loaded when a session or a recording job starts and let
 * go [IDLE_RELEASE_MS] after the last one ends: ~0.8 GB of memory the standby
 * spotter has no use for.
 */
object VoiceAudio {
    private const val TAG = "ExaAudio"
    const val SAMPLE_RATE = 16_000
    private const val CHUNK = SAMPLE_RATE / 10

    /**
     * Audio before the wake detection that is transcribed too. The spotter
     * fires 250-400 ms into the next word; starting the recogniser there
     * lost it ("Mind me to call..."). From 1.5 s back, the transcript opens
     * with a clean "Hey Exa," that the app strips.
     */
    private const val PRE_ROLL = SAMPLE_RATE * 3 / 2
    private const val MAX_QUEUED = SAMPLE_RATE * 30
    private const val MAX_EVENTS = 200
    const val LEASE_MS = 60_000L
    private const val IDLE_RELEASE_MS = 60_000L
    private const val ASR_DIR = "asr"
    /**
     * Quiet after speech that ends a sentence. The model answers in 560 ms
     * steps, so at 0.8 s a pause inside a sentence could end it while the next
     * word was already being heard, and that word was lost ("late, please").
     */
    private const val SENTENCE_PAUSE = 1.2f
    const val LOCAL_PLACES = "asr_trinidad_tobago_places"
    private const val PLACE_WORDS = "trinidad-tobago.txt"

    /** The wake word detector. Returns true when it heard the phrase. */
    interface Standby {
        fun accept(samples: FloatArray): Boolean
        fun reset()
    }

    private val main = Handler(Looper.getMainLooper())
    private lateinit var app: Context

    // ------------------------------------------------------------ capture
    private var worker: Thread? = null
    @Volatile private var capturing = false
    @Volatile private var standby: Standby? = null
    private var onWake: ((Int) -> Unit)? = null
    /** Opt-in conversation/call recorder, fed the same blocks as [standby]. */
    @Volatile private var recorder: ConversationRecorder? = null

    // ------------------------------------------------------------ session
    @Volatile private var session = 0
    private var nextSession = 0
    @Volatile private var preRollPending = false
    private val expire = Runnable { end(session) }

    // --------------------------------------------------------- recogniser
    private val asrLock = Any()
    @Volatile private var recognizer: OnlineRecognizer? = null
    @Volatile private var loading = false
    private val releaseIdle = Runnable { releaseRecognizer() }

    /** True while a saved recording is using the shared recogniser. */
    @Volatile private var recordingJob = false

    // ------------------------------------------------------------- events
    private var sink: ((Map<String, Any>) -> Unit)? = null
    private val queued = ArrayDeque<Map<String, Any>>()

    // ---------------------------------------------------------- call audio
    @Volatile var callAudio = false
        private set

    /** The microphone Android is really recording from, for the settings screen. */
    @Volatile var routedInput: AudioDeviceInfo? = null
        private set

    val isStandbyListening: Boolean get() = capturing && session == 0 && standby != null
    val activeSession: Int get() = session
    /** The microphone is open (standby or a session). */
    val isCapturing: Boolean get() = capturing
    /** A conversation/call recorder is configured and the capture loop is live. */
    val isRecordingActive: Boolean get() = capturing && session == 0 && recorder != null

    /** A conversation or call is being written to a file right now. */
    val isRecordingSegment: Boolean get() = recorder?.isRecordingSegment == true

    private var modelPresent: Boolean? = null

    fun hasModel(context: Context): Boolean = modelPresent ?: try {
        Class.forName("com.k2fsa.sherpa.onnx.OnlineRecognizer")
        context.assets.list(ASR_DIR)?.contains("encoder.int8.onnx") == true
    } catch (e: Throwable) {
        false
    }.also { modelPresent = it }

    /**
     * Sets or clears the wake word detector. Clearing it while no session
     * holds the microphone stops recording, so another recogniser can use it.
     */
    @Synchronized
    fun setStandby(context: Context, detector: Standby?, wake: ((Int) -> Unit)?): Boolean {
        app = context.applicationContext
        detector?.reset()
        standby = detector
        onWake = wake
        return if (detector != null || recorder != null) {
            ensureCapture()
        } else {
            true.also { stopIfIdle() }
        }
    }

    /**
     * Enables or disables opt-in conversation/call recording on the shared
     * capture loop. Enabling keeps [ConversationRecorder] configured even if
     * the microphone cannot open yet (permission missing); disabling finalizes
     * any active segment and stops capture when no wake detector remains.
     */
    @Synchronized
    fun setRecording(context: Context, enabled: Boolean): Boolean {
        app = context.applicationContext
        if (enabled) {
            if (recorder == null) {
                recorder = try {
                    ConversationRecorder(app)
                } catch (e: Throwable) {
                    Log.w(TAG, "Could not load the speech detector", e)
                    return false
                }
            }
            return ensureCapture()
        }
        val old = recorder
        recorder = null
        old?.finishAll()
        stopIfIdle()
        return true
    }

    /**
     * Takes the microphone for a conversation, or joins the one already
     * running (the wake word starts one before the app can ask). Returns
     * the session id, or 0 when there is no model or no microphone.
     */
    fun begin(context: Context): Int {
        app = context.applicationContext
        if (!hasModel(app)) return 0
        if (session != 0) {
            renew(session)
            return session
        }
        val id = startSession(preRoll = false)
        if (!ensureCapture()) {
            end(id)
            return 0
        }
        return id
    }

    fun renew(id: Int) {
        if (id == 0 || id != session) return
        main.removeCallbacks(expire)
        main.postDelayed(expire, LEASE_MS)
    }

    /** Ends [id]: back to the spotter if it is on, otherwise the mic closes. */
    fun end(id: Int) {
        if (id == 0 || id != session) return
        session = 0
        main.removeCallbacks(expire)
        leaveCallAudio()
        queued.clear()
        main.removeCallbacks(releaseIdle)
        main.postDelayed(releaseIdle, IDLE_RELEASE_MS)
        stopIfIdle()
    }

    fun attach(listener: (Map<String, Any>) -> Unit) {
        sink = listener
        while (queued.isNotEmpty()) {
            val event = queued.removeFirst()
            if (event["session"] == session) listener(event)
        }
    }

    fun detach(listener: (Map<String, Any>) -> Unit) {
        if (sink === listener) sink = null
    }

    /** Called from the main thread ([begin]) or the capture thread (a wake). */
    @Synchronized
    private fun startSession(preRoll: Boolean): Int {
        val id = ++nextSession
        // The queue belongs to the main thread; events for the new session
        // are posted after this, so they are not cleared.
        main.post { queued.clear() }
        preRollPending = preRoll
        session = id
        main.removeCallbacks(releaseIdle)
        renew(id)
        loadRecognizer()
        return id
    }

    private fun emit(id: Int, segment: Int, text: String, final: Boolean) =
        post(mapOf("session" to id, "segment" to segment, "text" to text, "final" to final))

    private fun post(event: Map<String, Any>) {
        val id = event["session"]
        main.post {
            if (id != session) return@post
            val listener = sink
            if (listener != null) {
                listener(event)
            } else {
                if (queued.size >= MAX_EVENTS) queued.removeFirst()
                queued.addLast(event)
            }
        }
    }

    /**
     * Switches the session to call-style audio before Exa speaks: called by
     * the PCM player as it opens its track. Does nothing outside a session.
     */
    @Synchronized
    fun enterCallAudio(context: Context) {
        if (session == 0 || callAudio) return
        val audio = context.getSystemService(AudioManager::class.java) ?: return
        try {
            // Mark it as Exa's own call audio before changing mode so the
            // capture loop does not mistake it for an incoming phone call.
            SpeakerAudio.setOwnCall(context, true)
            audio.mode = AudioManager.MODE_IN_COMMUNICATION
            // Android refuses the switch without a word (only a system log)
            // when MODIFY_AUDIO_SETTINGS is missing.
            if (audio.mode != AudioManager.MODE_IN_COMMUNICATION) {
                Log.w(TAG, "Call audio refused: mode is still ${audio.mode}")
            } else {
                Log.i(TAG, "Call audio on")
            }
            SpeakerAudio.refresh(context)
            callAudio = true
        } catch (e: Exception) {
            Log.w(TAG, "Could not switch to call audio", e)
            runCatching { audio.mode = AudioManager.MODE_NORMAL }
            SpeakerAudio.setOwnCall(context, false)
        }
    }

    @Synchronized
    private fun leaveCallAudio() {
        if (!callAudio) return
        callAudio = false
        val audio = if (::app.isInitialized) app.getSystemService(AudioManager::class.java) else null
        try {
            audio?.mode = AudioManager.MODE_NORMAL
        } catch (e: Exception) {
            Log.w(TAG, "Could not leave call audio", e)
        }
        if (::app.isInitialized) {
            SpeakerAudio.setOwnCall(app, false)
            SpeakerAudio.refresh(app)
        }
    }

    // ------------------------------------------------------------ capture

    private fun stopIfIdle() {
        if (session == 0 && standby == null && recorder == null) capturing = false
    }

    @SuppressLint("MissingPermission")
    private fun ensureCapture(): Boolean {
        if (capturing && worker?.isAlive == true) return true
        if (app.checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        worker?.join(1500)
        SpeakerAudio.startCapture(app)
        val source = wantedSource()
        val record = openRecord(source)
        if (record == null) {
            SpeakerAudio.stopCapture()
            return false
        }
        capturing = true
        worker = Thread({ loop(record, source) }, "exa-audio").apply { start() }
        return true
    }

    private fun wantedSource(): Int =
        // A real phone/app call owns its route; keep the old recognition
        // source there. Every Exa-owned capture uses the speakerphone route.
        if (SpeakerAudio.isExternalCallActive(app)) {
            MediaRecorder.AudioSource.VOICE_RECOGNITION
        } else {
            MediaRecorder.AudioSource.VOICE_COMMUNICATION
        }

    @SuppressLint("MissingPermission")
    private fun openRecord(source: Int): AudioRecord? {
        val minBuffer = AudioRecord.getMinBufferSize(
            SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
        )
        val record = try {
            AudioRecord(
                source,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                maxOf(minBuffer, CHUNK * 2 * 4),
            )
        } catch (e: Exception) {
            Log.w(TAG, "Could not open the microphone", e)
            return null
        }
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            record.release()
            return null
        }
        return record
    }

    /** The capture loop, on its own thread. */
    private fun loop(first: AudioRecord, firstSource: Int) {
        var record = first
        var source = firstSource
        val buffer = ShortArray(CHUNK)
        val ring = FloatArray(PRE_ROLL)
        var ringEnd = 0
        var ringFilled = 0
        val pending = ArrayDeque<FloatArray>()
        var pendingSamples = 0
        var stream: OnlineStream? = null
        var streamSession = 0
        var segment = 0
        var lastText = ""
        var callWakeMuted = false
        // Recogniser time and audio of the sentence so far, for the log.
        var workNanos = 0L
        var workSamples = 0
        val effects = mutableListOf<AudioEffect>()
        var effectsOn = false

        fun ringTail(): FloatArray {
            val out = FloatArray(ringFilled)
            val start = (ringEnd - ringFilled + PRE_ROLL) % PRE_ROLL
            for (i in 0 until ringFilled) out[i] = ring[(start + i) % PRE_ROLL]
            return out
        }

        fun setEffects(on: Boolean) {
            if (on == effectsOn) return
            effectsOn = on
            if (on) {
                // The session listens while Exa speaks: take out what the
                // phone can of its own voice and the room.
                try {
                    if (AcousticEchoCanceler.isAvailable()) {
                        AcousticEchoCanceler.create(record.audioSessionId)?.let { effects += it }
                    }
                    if (NoiseSuppressor.isAvailable()) {
                        NoiseSuppressor.create(record.audioSessionId)?.let { effects += it }
                    }
                    effects.forEach { it.setEnabled(true) }
                    Log.i(
                        TAG,
                        "Session effects: echo canceller available=" +
                            "${AcousticEchoCanceler.isAvailable()}, attached=" +
                            "${effects.map { it.javaClass.simpleName }}",
                    )
                } catch (e: Exception) {
                    Log.w(TAG, "Audio effects unavailable", e)
                }
            } else {
                effects.forEach { runCatching { it.release() } }
                effects.clear()
            }
        }

        fun closeStream() {
            stream?.release()
            stream = null
            streamSession = 0
            pending.clear()
            pendingSamples = 0
            lastText = ""
            workNanos = 0
            workSamples = 0
        }

        /** Feeds one block to the recogniser of session [id]. */
        fun recognize(id: Int, samples: FloatArray) {
            synchronized(asrLock) {
                val asr = recognizer
                if (asr == null) {
                    pending.addLast(samples)
                    pendingSamples += samples.size
                    while (pendingSamples > MAX_QUEUED) pendingSamples -= pending.removeFirst().size
                    return
                }
                val s = stream ?: asr.createStream().also {
                    stream = it
                    streamSession = id
                }
                workSamples += pendingSamples + samples.size
                while (pending.isNotEmpty()) {
                    s.acceptWaveform(pending.removeFirst(), SAMPLE_RATE)
                }
                pendingSamples = 0
                s.acceptWaveform(samples, SAMPLE_RATE)
                val started = System.nanoTime()
                while (asr.isReady(s)) asr.decode(s)
                workNanos += System.nanoTime() - started
                val text = asr.getResult(s).text.trim()
                if (asr.isEndpoint(s)) {
                    if (text.isNotEmpty()) {
                        emit(id, segment, text, true)
                        segment++
                        // Timing only: never the words.
                        Log.i(
                            TAG,
                            "Sentence took ${workNanos / 1_000_000} ms " +
                                "for ${workSamples * 1000L / SAMPLE_RATE} ms of audio",
                        )
                    }
                    workNanos = 0
                    workSamples = 0
                    asr.reset(s)
                    lastText = ""
                } else if (text != lastText) {
                    lastText = text
                    if (text.isNotEmpty()) emit(id, segment, text, false)
                }
            }
        }

        var pinnedId = 0
        var blocks = 0

        /** Follows the chosen microphone as it changes, connects or drops. */
        fun followChoice() {
            // A real call keeps its own microphone.
            val wanted = if (source == MediaRecorder.AudioSource.VOICE_COMMUNICATION) {
                Microphones.preferredInput(app)
            } else {
                null
            }
            val id = wanted?.id ?: 0
            // A refused device is tried again on the next look.
            if (id != pinnedId && record.setPreferredDevice(wanted)) pinnedId = id
            val routed = record.routedDevice
            if (routed != null && routed.id != routedInput?.id) {
                Log.i(TAG, "Recording from input type ${routed.type}")
            }
            routedInput = routed
        }

        /** Reopens the microphone when call audio starts or ends. */
        fun switchSource(wanted: Int) {
            setEffects(false)
            runCatching { record.stop() }
            record.release()
            val next = openRecord(wanted) ?: openRecord(source)
            if (next == null) {
                capturing = false
                return
            }
            if (next.audioSource == wanted) source = wanted
            record = next
            pinnedId = 0
            followChoice()
            record.startRecording()
            Log.i(TAG, "Microphone source ${if (source == MediaRecorder.AudioSource.VOICE_COMMUNICATION) "speakerphone" else "recognition"}")
        }

        try {
            followChoice()
            record.startRecording()
            while (capturing) {
                SpeakerAudio.refresh(app)
                val wanted = wantedSource()
                if (wanted != source) {
                    switchSource(wanted)
                    if (!capturing) break
                }
                val n = record.read(buffer, 0, buffer.size)
                if (n < 0) {
                    // The input went away under us (a headset switched off).
                    Log.w(TAG, "Microphone read failed ($n), reopening")
                    Thread.sleep(200)
                    switchSource(source)
                    continue
                }
                if (++blocks % 10 == 0) followChoice()
                if (n == 0) continue
                val samples = FloatArray(n) { buffer[it] / 32768f }
                val id = session
                if (id != 0) {
                    // Exa's own session owns the mic: finalize any conversation
                    // or call segment first so Exa is never recorded back.
                    recorder?.suspend()
                    if (streamSession != id && (stream != null || pending.isNotEmpty())) {
                        closeStream()
                    }
                    streamSession = id
                    setEffects(true)
                    if (preRollPending) {
                        preRollPending = false
                        recognize(id, ringTail())
                    }
                    recognize(id, samples)
                } else {
                    if (streamSession != 0) {
                        closeStream()
                        setEffects(false)
                        standby?.reset()
                        // Never hand Exa's own session tail to the conversation
                        // recorder as pre-roll.
                        ringFilled = 0
                        ringEnd = 0
                        recorder?.resumeAfterSession()
                    }
                    val rec = recorder
                    val detector = standby
                    if (detector == null && rec == null) {
                        capturing = false
                    } else {
                        val inCall = rec?.isInCall() == true
                        var woke = false
                        if (detector != null) {
                            if (inCall) {
                                // Don't wake Exa from a call's audio; keep the
                                // spotter clean until the call ends.
                                if (!callWakeMuted) {
                                    detector.reset()
                                    callWakeMuted = true
                                }
                            } else {
                                callWakeMuted = false
                                woke = detector.accept(samples)
                            }
                        }
                        if (woke) {
                            // Wake phrase takes the mic into an Exa session:
                            // close the conversation first.
                            rec?.suspend()
                            if (!hasModel(app)) {
                                capturing = false
                                val wake = onWake
                                main.post { wake?.invoke(0) }
                            } else {
                                val wokeId = startSession(preRoll = false)
                                streamSession = wokeId
                                setEffects(true)
                                val head = ringTail()
                                val joined = FloatArray(head.size + n)
                                head.copyInto(joined)
                                samples.copyInto(joined, head.size)
                                recognize(wokeId, joined)
                                val wake = onWake
                                main.post { wake?.invoke(wokeId) }
                                ringFilled = 0
                                continue
                            }
                        } else {
                            rec?.accept(samples) { ringTail() }
                        }
                    }
                }
                for (v in samples) {
                    ring[ringEnd] = v
                    ringEnd = (ringEnd + 1) % PRE_ROLL
                }
                ringFilled = minOf(PRE_ROLL, ringFilled + n)
            }
        } catch (e: Throwable) {
            Log.w(TAG, "Capture stopped", e)
        } finally {
            capturing = false
            routedInput = null
            recorder?.suspend()
            runCatching { record.stop() }
            record.release()
            setEffects(false)
            synchronized(asrLock) { closeStream() }
            leaveCallAudio()
            SpeakerAudio.stopCapture()
        }
    }

    // --------------------------------------------------------- recogniser

    @Synchronized
    private fun loadRecognizer() {
        // The wake service starts recognition before Flutter can join.
        // Keep just this public vocabulary switch in the service prefs.
        val places = WakeWordService.prefs(app).getBoolean(LOCAL_PLACES, false)
        val hotwords = if (places) PLACE_WORDS else ""
        if (loading || recognizer?.config?.hotwordsFile == hotwords) return
        // A recording is being transcribed with the loaded one: the setting
        // waits for the next session.
        if (recordingJob && recognizer != null) return
        // Settings changed since the last session. Rebuild only between
        // sessions, before accepting audio for the next stream.
        val previous = synchronized(asrLock) {
            recognizer.also { recognizer = null }
        }
        loading = true
        Thread({
            val started = System.nanoTime()
            try {
                previous?.release()
                val config = OnlineRecognizerConfig(
                    featConfig = FeatureConfig(sampleRate = SAMPLE_RATE, featureDim = 80),
                    modelConfig = OnlineModelConfig(
                        transducer = OnlineTransducerModelConfig(
                            encoder = "$ASR_DIR/encoder.int8.onnx",
                            decoder = "$ASR_DIR/decoder.int8.onnx",
                            joiner = "$ASR_DIR/joiner.int8.onnx",
                        ),
                        tokens = "$ASR_DIR/tokens.txt",
                        // Two threads: four were slower on the S25.
                        numThreads = 2,
                    ),
                    // A segment ends after a short pause; whether the turn has
                    // ended is the app's call (UtteranceListener), which joins
                    // segments across longer pauses.
                    endpointConfig = EndpointConfig(
                        rule1 = EndpointRule(false, 2.4f, 0.0f),
                        rule2 = EndpointRule(true, SENTENCE_PAUSE, 0.0f),
                        rule3 = EndpointRule(false, 0.0f, 20.0f),
                    ),
                    enableEndpoint = true,
                    decodingMethod = if (places) "modified_beam_search" else "greedy_search",
                    hotwordsFile = hotwords,
                    hotwordsScore = 1.0f,
                )
                val loaded = OnlineRecognizer(app.assets, config)
                synchronized(asrLock) { recognizer = loaded }
                Log.i(TAG, "Recogniser loaded in ${(System.nanoTime() - started) / 1_000_000} ms")
            } catch (e: Throwable) {
                Log.w(TAG, "Could not load the recogniser", e)
                // The app falls back to Android's recogniser for the session.
                val id = session
                if (id != 0) post(mapOf("session" to id, "error" to true))
            } finally {
                loading = false
            }
        }, "exa-asr-load").start()
    }

    private fun releaseRecognizer() {
        synchronized(asrLock) {
            if (session != 0 || recordingJob) return
            recognizer?.release()
            recognizer = null
        }
    }

    // --------------------------------------------------- saved recordings

    /**
     * Loads the shared recogniser for a saved-recording transcription job and
     * keeps it alive until [endRecordingTranscription], so a recording never
     * loads a second copy. Blocks; call from a worker thread.
     */
    fun beginRecordingTranscription(context: Context): Boolean {
        app = context.applicationContext
        if (!hasModel(app)) return false
        // Set under the decoding lock so an idle release already running
        // cannot drop the model after we mark the job active.
        synchronized(asrLock) { recordingJob = true }
        main.removeCallbacks(releaseIdle)
        loadRecognizer()
        while (loading) {
            try {
                Thread.sleep(20)
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
                break
            }
        }
        val ok = recognizer != null
        if (!ok) recordingJob = false
        return ok
    }

    /** Lets the recogniser be released again [IDLE_RELEASE_MS] after the job. */
    fun endRecordingTranscription() {
        recordingJob = false
        if (session == 0) {
            main.removeCallbacks(releaseIdle)
            main.postDelayed(releaseIdle, IDLE_RELEASE_MS)
        }
    }

    /**
     * Transcribes one chunk of a saved recording on its own stream. The lock
     * is taken one step at a time, so a conversation that starts meanwhile
     * keeps its live words. Callers catch failures so a model error becomes a
     * failed transcription instead of silently reporting silence.
     */
    internal fun transcribeChunk(audio: FloatArray): String? {
        val asr = recognizer ?: throw IllegalStateException("The speech model is not loaded")
        val started = System.nanoTime()
        val stream = synchronized(asrLock) { asr.createStream() }
        try {
            stream.acceptWaveform(audio, SAMPLE_RATE)
            // The model works in fixed steps: silence pushes the last words out.
            stream.acceptWaveform(FloatArray(SAMPLE_RATE), SAMPLE_RATE)
            stream.inputFinished()
            while (synchronized(asrLock) {
                    asr.isReady(stream).also { if (it) asr.decode(stream) }
                }
            ) {
                // The lock is not fair: let the conversation have it.
                if (session != 0) Thread.sleep(20)
            }
            return synchronized(asrLock) { asr.getResult(stream).text }.trim().ifEmpty { null }
        } finally {
            stream.release()
            Log.i(
                TAG,
                "Recording pass ${(System.nanoTime() - started) / 1_000_000} ms " +
                    "for ${audio.size * 1000L / SAMPLE_RATE} ms of audio",
            )
        }
    }
}
