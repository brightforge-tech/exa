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
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.k2fsa.sherpa.onnx.EndpointConfig
import com.k2fsa.sherpa.onnx.EndpointRule
import com.k2fsa.sherpa.onnx.FeatureConfig
import com.k2fsa.sherpa.onnx.OfflineModelConfig
import com.k2fsa.sherpa.onnx.OfflineRecognizer
import com.k2fsa.sherpa.onnx.OfflineRecognizerConfig
import com.k2fsa.sherpa.onnx.OfflineTransducerModelConfig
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
 * While Exa speaks in a session the phone switches to call-style audio
 * ([enterCallAudio]): the microphone reopens as VOICE_COMMUNICATION and the
 * phone enters communication mode, the only setup in which its echo
 * canceller is given what the speaker plays. In voice-recognition mode the
 * canceller attaches but has no reference, and the recogniser heard Exa's
 * replies word for word. The switch happens when Exa first speaks, never
 * at the wake word, so the reopen cannot cut a request short; the session
 * stays in call audio until it ends.
 *
 * A session is a lease: [begin] takes it, [renew] extends it, and it lapses
 * after [LEASE_MS] without a renewal, so a session that crashed cannot keep
 * the microphone.
 *
 * Two passes: the streaming recogniser gives the live words and decides
 * where a sentence ends; that sentence's audio is then transcribed again by
 * the larger offline model in [FINAL_DIR] (Parakeet), on its own thread,
 * and that text is the sentence's final. Live words of the next sentence
 * wait until it is posted, so the app sees segments in order. Without the
 * final model (not loaded yet, failed, or a sentence over [FINAL_MAX]) the
 * streaming text is the final, as before. The final model is loaded when a
 * session starts and let go [FINAL_IDLE_MS] after it ends: ~1 GB of memory
 * the standby spotter has no use for.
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
    private const val IDLE_RELEASE_MS = 5 * 60_000L
    private const val ASR_DIR = "asr"
    private const val FINAL_DIR = "asr-final"
    /** Longer sentences keep the streaming text: the final pass would take
     *  too long, and the audio is not worth holding. */
    private const val FINAL_MAX = SAMPLE_RATE * 30
    private const val FINAL_IDLE_MS = 60_000L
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

    // ---------------------------------------------------------- final pass
    /** Guards [finalModel] while it decodes, loads or is released. */
    private val finalLock = Any()
    @Volatile private var finalModel: OfflineRecognizer? = null
    @Volatile private var finalLoading = false
    private var finalPresent: Boolean? = null
    private val finalWorker = java.util.concurrent.Executors.newSingleThreadExecutor {
        Thread(it, "exa-asr-final")
    }
    /** Sentences handed to the final pass and not yet posted (asrLock). */
    private var finalsPending = 0
    /** The newest live words held back meanwhile: session, segment, text (asrLock). */
    private var heldPartial: Triple<Int, Int, String>? = null
    private val releaseFinalIdle = Runnable { releaseFinal() }

    // ------------------------------------------------------------- events
    private var sink: ((Map<String, Any>) -> Unit)? = null
    private val queued = ArrayDeque<Map<String, Any>>()

    // ---------------------------------------------------------- call audio
    @Volatile var callAudio = false
        private set

    val isStandbyListening: Boolean get() = capturing && session == 0 && standby != null
    val activeSession: Int get() = session
    /** The microphone is open (standby or a session). */
    val isCapturing: Boolean get() = capturing

    private var modelPresent: Boolean? = null

    fun hasModel(context: Context): Boolean = modelPresent ?: try {
        Class.forName("com.k2fsa.sherpa.onnx.OnlineRecognizer")
        context.assets.list(ASR_DIR)?.contains("encoder.onnx") == true
    } catch (e: Throwable) {
        false
    }.also { modelPresent = it }

    /**
     * Sets or clears the wake word detector. Clearing it while no session
     * holds the microphone stops recording, so another recogniser can use it.
     */
    fun setStandby(context: Context, detector: Standby?, wake: ((Int) -> Unit)?): Boolean {
        app = context.applicationContext
        detector?.reset()
        standby = detector
        onWake = wake
        return if (detector != null) ensureCapture() else true.also { stopIfIdle() }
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
        main.removeCallbacks(releaseFinalIdle)
        main.postDelayed(releaseFinalIdle, FINAL_IDLE_MS)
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
        main.removeCallbacks(releaseFinalIdle)
        renew(id)
        loadRecognizer()
        loadFinal()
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
            audio.mode = AudioManager.MODE_IN_COMMUNICATION
            // Android refuses the switch without a word (only a system log)
            // when MODIFY_AUDIO_SETTINGS is missing.
            if (audio.mode != AudioManager.MODE_IN_COMMUNICATION) {
                Log.w(TAG, "Call audio refused: mode is still ${audio.mode}")
            } else {
                Log.i(TAG, "Call audio on")
            }
            route(audio)
            callAudio = true
        } catch (e: Exception) {
            Log.w(TAG, "Could not switch to call audio", e)
            runCatching { audio.mode = AudioManager.MODE_NORMAL }
        }
    }

    /** Communication mode plays to the earpiece by default: use a headset if
     *  one is connected, otherwise the loudspeaker. */
    private fun route(audio: AudioManager) {
        if (Build.VERSION.SDK_INT >= 31) {
            val devices = audio.availableCommunicationDevices
            val device = listOf(
                AudioDeviceInfo.TYPE_WIRED_HEADSET,
                AudioDeviceInfo.TYPE_USB_HEADSET,
                AudioDeviceInfo.TYPE_BLE_HEADSET,
                AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                AudioDeviceInfo.TYPE_BUILTIN_SPEAKER,
            ).firstNotNullOfOrNull { type -> devices.firstOrNull { it.type == type } }
            if (device != null) audio.setCommunicationDevice(device)
        } else {
            @Suppress("DEPRECATION")
            audio.isSpeakerphoneOn = !(audio.isWiredHeadsetOn || audio.isBluetoothScoOn)
        }
    }

    @Synchronized
    private fun leaveCallAudio() {
        if (!callAudio) return
        callAudio = false
        val audio = if (::app.isInitialized) app.getSystemService(AudioManager::class.java) else null
        try {
            if (Build.VERSION.SDK_INT >= 31) {
                audio?.clearCommunicationDevice()
            } else {
                @Suppress("DEPRECATION")
                audio?.isSpeakerphoneOn = false
            }
            audio?.mode = AudioManager.MODE_NORMAL
        } catch (e: Exception) {
            Log.w(TAG, "Could not leave call audio", e)
        }
    }

    // ------------------------------------------------------------ capture

    private fun stopIfIdle() {
        if (session == 0 && standby == null) capturing = false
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
        val source = wantedSource()
        val record = openRecord(source) ?: return false
        capturing = true
        worker = Thread({ loop(record, source) }, "exa-audio").apply { start() }
        return true
    }

    private fun wantedSource(): Int =
        if (session != 0 && callAudio) {
            MediaRecorder.AudioSource.VOICE_COMMUNICATION
        } else {
            MediaRecorder.AudioSource.VOICE_RECOGNITION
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
        // The audio of the sentence being heard, for the final pass.
        val heard = ArrayList<FloatArray>()
        var heardSamples = 0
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
            heard.clear()
            heardSamples = 0
        }

        /** Keeps [block] for the final pass, up to [FINAL_MAX]. */
        fun hear(block: FloatArray) {
            heardSamples += block.size
            if (heardSamples <= FINAL_MAX) heard += block else heard.clear()
        }

        /** The sentence's audio, or null when it ran past [FINAL_MAX]. */
        fun takeHeard(): FloatArray? {
            val out = if (heardSamples in 1..FINAL_MAX) {
                FloatArray(heardSamples).also { all ->
                    var at = 0
                    for (b in heard) { b.copyInto(all, at); at += b.size }
                }
            } else {
                null
            }
            heard.clear()
            heardSamples = 0
            return out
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
                while (pending.isNotEmpty()) {
                    val block = pending.removeFirst()
                    s.acceptWaveform(block, SAMPLE_RATE)
                    hear(block)
                }
                pendingSamples = 0
                s.acceptWaveform(samples, SAMPLE_RATE)
                hear(samples)
                while (asr.isReady(s)) asr.decode(s)
                val text = asr.getResult(s).text.trim()
                if (asr.isEndpoint(s)) {
                    val audio = takeHeard()
                    if (text.isNotEmpty()) {
                        finish(id, segment, text, audio)
                        segment++
                    }
                    asr.reset(s)
                    lastText = ""
                } else if (text != lastText) {
                    lastText = text
                    if (text.isNotEmpty()) {
                        if (finalsPending > 0) {
                            heldPartial = Triple(id, segment, text)
                        } else {
                            emit(id, segment, text, false)
                        }
                    }
                }
            }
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
            record.startRecording()
            Log.i(TAG, "Microphone source ${if (source == MediaRecorder.AudioSource.VOICE_COMMUNICATION) "call" else "recognition"}")
        }

        try {
            record.startRecording()
            while (capturing) {
                val wanted = wantedSource()
                if (wanted != source) {
                    switchSource(wanted)
                    if (!capturing) break
                }
                val n = record.read(buffer, 0, buffer.size)
                if (n <= 0) continue
                val samples = FloatArray(n) { buffer[it] / 32768f }
                val id = session
                if (id != 0) {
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
                    }
                    val detector = standby
                    if (detector == null) {
                        capturing = false
                    } else if (!detector.accept(samples)) {
                        // Not heard: keep listening.
                    } else if (!hasModel(app)) {
                        // Heard, but no recogniser of our own: Android's
                        // takes the microphone, so let go of it (session 0).
                        capturing = false
                        val wake = onWake
                        main.post { wake?.invoke(0) }
                    } else {
                        // Heard: the session starts here, from the ring, before
                        // this block joins it, so nothing after "Exa" is lost.
                        val woke = startSession(preRoll = false)
                        streamSession = woke
                        setEffects(true)
                        val head = ringTail()
                        val joined = FloatArray(head.size + n)
                        head.copyInto(joined)
                        samples.copyInto(joined, head.size)
                        recognize(woke, joined)
                        val wake = onWake
                        main.post { wake?.invoke(woke) }
                        ringFilled = 0
                        continue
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
            runCatching { record.stop() }
            record.release()
            setEffects(false)
            synchronized(asrLock) { closeStream() }
            leaveCallAudio()
        }
    }

    // --------------------------------------------------------- recogniser

    private fun loadRecognizer() {
        // The wake service starts recognition before Flutter can join.
        // Keep just this public vocabulary switch in the service prefs.
        val places = WakeWordService.prefs(app).getBoolean(LOCAL_PLACES, false)
        val hotwords = if (places) PLACE_WORDS else ""
        if (loading || recognizer?.config?.hotwordsFile == hotwords) return
        // Settings changed since the last session. Rebuild only between
        // sessions, before accepting audio for the next stream.
        val previous = synchronized(asrLock) {
            recognizer.also { recognizer = null }
        }
        loading = true
        Thread({
            try {
                previous?.release()
                val config = OnlineRecognizerConfig(
                    featConfig = FeatureConfig(sampleRate = SAMPLE_RATE, featureDim = 80),
                    modelConfig = OnlineModelConfig(
                        transducer = OnlineTransducerModelConfig(
                            encoder = "$ASR_DIR/encoder.onnx",
                            decoder = "$ASR_DIR/decoder.onnx",
                            joiner = "$ASR_DIR/joiner.onnx",
                        ),
                        tokens = "$ASR_DIR/tokens.txt",
                        modelType = "zipformer2",
                        numThreads = 2,
                    ),
                    // A segment ends after a short pause; whether the turn has
                    // ended is the app's call (UtteranceListener), which joins
                    // segments across longer pauses.
                    endpointConfig = EndpointConfig(
                        rule1 = EndpointRule(false, 2.4f, 0.0f),
                        rule2 = EndpointRule(true, 0.8f, 0.0f),
                        rule3 = EndpointRule(false, 0.0f, 20.0f),
                    ),
                    enableEndpoint = true,
                    decodingMethod = if (places) "modified_beam_search" else "greedy_search",
                    hotwordsFile = hotwords,
                    hotwordsScore = 1.0f,
                )
                val loaded = OnlineRecognizer(app.assets, config)
                synchronized(asrLock) { recognizer = loaded }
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
        if (session != 0) return
        synchronized(asrLock) {
            recognizer?.release()
            recognizer = null
        }
    }

    // ---------------------------------------------------------- final pass

    private fun hasFinal(): Boolean = finalPresent ?: try {
        app.assets.list(FINAL_DIR)?.contains("encoder.int8.onnx") == true
    } catch (e: Throwable) {
        false
    }.also { finalPresent = it }

    /**
     * Posts the final text of sentence [segment]: [rough] (the streaming
     * recogniser's) at once when there is no final model, otherwise after
     * the final pass over [audio]. Called with asrLock held, from the
     * capture thread.
     */
    private fun finish(id: Int, segment: Int, rough: String, audio: FloatArray?) {
        // Live words held back belonged to this sentence; its final replaces them.
        heldPartial = null
        if (audio == null || (finalModel == null && finalsPending == 0)) {
            emit(id, segment, rough, true)
            return
        }
        finalsPending++
        finalWorker.execute {
            val text = refine(audio) ?: rough
            synchronized(asrLock) {
                emit(id, segment, text, true)
                finalsPending--
                if (finalsPending == 0) {
                    heldPartial?.let { (s, seg, words) -> emit(s, seg, words, false) }
                    heldPartial = null
                }
            }
        }
    }

    /** The final model's text for [audio], or null to keep the streaming text. */
    private fun refine(audio: FloatArray): String? = synchronized(finalLock) {
        val model = finalModel ?: return null
        val started = System.nanoTime()
        try {
            val stream = model.createStream()
            try {
                stream.acceptWaveform(audio, SAMPLE_RATE)
                model.decode(stream)
                model.getResult(stream).text.trim().ifEmpty { null }
            } finally {
                stream.release()
            }
        } catch (e: Throwable) {
            Log.w(TAG, "Final pass failed", e)
            null
        } finally {
            // Timing only: never the words.
            Log.i(
                TAG,
                "Final pass ${(System.nanoTime() - started) / 1_000_000} ms " +
                    "for ${audio.size * 1000L / SAMPLE_RATE} ms of audio",
            )
        }
    }

    private fun loadFinal() {
        if (finalModel != null || finalLoading || !hasFinal()) return
        finalLoading = true
        Thread({
            val started = System.nanoTime()
            try {
                val config = OfflineRecognizerConfig(
                    featConfig = FeatureConfig(sampleRate = SAMPLE_RATE, featureDim = 80),
                    modelConfig = OfflineModelConfig(
                        transducer = OfflineTransducerModelConfig(
                            encoder = "$FINAL_DIR/encoder.int8.onnx",
                            decoder = "$FINAL_DIR/decoder.int8.onnx",
                            joiner = "$FINAL_DIR/joiner.int8.onnx",
                        ),
                        tokens = "$FINAL_DIR/tokens.txt",
                        modelType = "nemo_transducer",
                        numThreads = 4,
                    ),
                    decodingMethod = "greedy_search",
                )
                val loaded = OfflineRecognizer(app.assets, config)
                synchronized(finalLock) { finalModel = loaded }
                Log.i(TAG, "Final model loaded in ${(System.nanoTime() - started) / 1_000_000} ms")
                // The session may have ended while it loaded.
                if (session == 0) {
                    main.removeCallbacks(releaseFinalIdle)
                    main.postDelayed(releaseFinalIdle, FINAL_IDLE_MS)
                }
            } catch (e: Throwable) {
                // Streaming text stays the final for this session.
                Log.w(TAG, "Could not load the final model", e)
            } finally {
                finalLoading = false
            }
        }, "exa-asr-final-load").start()
    }

    private fun releaseFinal() {
        if (session != 0) return
        synchronized(finalLock) {
            finalModel?.release()
            finalModel = null
        }
        Log.i(TAG, "Final model released")
    }
}
