package com.brightforge.exa.voice

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.AudioManager
import android.media.ToneGenerator
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import com.k2fsa.sherpa.onnx.FeatureConfig
import com.k2fsa.sherpa.onnx.KeywordSpotter
import com.k2fsa.sherpa.onnx.KeywordSpotterConfig
import com.k2fsa.sherpa.onnx.OnlineModelConfig
import com.k2fsa.sherpa.onnx.OnlineStream
import com.k2fsa.sherpa.onnx.OnlineTransducerModelConfig

/**
 * Listens for "Hey Exa" and opens the voice session when it hears it.
 *
 * Detection runs entirely on the phone with sherpa-onnx's keyword spotter:
 * 100 ms of audio at a time goes through a 3 MB model in memory, and is
 * never stored or sent. The microphone stays open while this service runs,
 * which is why it is a foreground service with its own ongoing
 * notification - Android requires it, and the user should always be able to
 * see that Exa is listening.
 *
 * The keywords are word pieces of the model's vocabulary, prepared by the
 * app from the user's phrase (see wake_phrase.dart): the phrase in a few
 * pronunciations, plus decoys - "Hey Alexa", "extra" - that sound close.
 * Only a `WAKE_` keyword opens the session; a decoy match is the spotter
 * hearing something else, and is ignored.
 *
 * The microphone itself belongs to [VoiceAudio]. When the phrase is heard
 * the recording carries on into the conversation, from a moment before the
 * detection, so "Hey Exa, what's next?" is one breath. When the session
 * ends the audio comes back here. Paused (Android's own recogniser needs
 * the mic on phones without the bundled model), the service resumes by
 * itself after [RESUME_FALLBACK_MS] so a session that never reports back
 * cannot leave Exa deaf.
 */
class WakeWordService : Service() {

    companion object {
        private const val TAG = "ExaWakeWord"
        const val PREFS = "exa_voice"
        const val KEY_ENABLED = "wake_enabled"
        const val KEY_PHRASE = "wake_phrase"
        const val KEY_KEYWORDS = "wake_keywords"
        const val KEY_THRESHOLD = "wake_threshold"
        const val KEY_LAST_ERROR = "wake_last_error"
        const val KEY_DETECTIONS = "wake_detections"
        const val KEY_LAST_DETECTION = "wake_last_detection"
        const val KEY_RECORD_ENABLED = "record_conversations"
        const val KEY_RECORD_SET = "record_conversations_set"

        const val ACTION_START = "com.brightforge.exa.voice.WAKE_START"
        const val ACTION_STOP = "com.brightforge.exa.voice.WAKE_STOP"
        const val ACTION_PAUSE = "com.brightforge.exa.voice.WAKE_PAUSE"
        const val ACTION_RESUME = "com.brightforge.exa.voice.WAKE_RESUME"
        const val ACTION_RELOAD = "com.brightforge.exa.voice.WAKE_RELOAD"
        const val ACTION_STOP_RECORDING = "com.brightforge.exa.voice.RECORDING_STOP"

        const val DEFAULT_PHRASE = "Hey Exa"

        /**
         * "Hey Exa" before the app has set anything: the phrase in four
         * pronunciations, and decoys for the words it is most often confused
         * with. Measured on synthetic speech: no decoy-free false alarm at
         * any threshold from 0.1 to 0.25. Mirrors WakePhrase.forPhrase in
         * Dart, which is what the settings screen writes.
         */
        const val DEFAULT_KEYWORDS =
            "▁HE Y ▁EX A @WAKE_HEY_EXA/" +
                "▁HE Y ▁E K S A @WAKE_HEY_EKSA/" +
                "▁HE Y ▁E CK S A @WAKE_HEY_ECKSA/" +
                "▁HI ▁EX A @WAKE_HI_EXA/" +
                "▁HE Y ▁A LE X A @DECOY_HEY_ALEXA/" +
                "▁A LE X A @DECOY_ALEXA/" +
                "▁EX T RA @DECOY_EXTRA/" +
                "▁EX A M @DECOY_EXAM"

        const val DEFAULT_THRESHOLD = 0.15f

        private const val CHANNEL_ID = "exa_wake_word"
        private const val NOTIFICATION_ID = 7410
        private const val RESUME_FALLBACK_MS = 5 * 60_000L
        private const val SAMPLE_RATE = VoiceAudio.SAMPLE_RATE

        private const val MODEL_DIR = "kws"

        @Volatile
        var isRunning = false
            private set

        @Volatile
        var isListening = false
            private set

        fun prefs(context: Context) =
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        /** The model ships with the app; only the native library can be missing. */
        fun isConfigured(context: Context): Boolean = nativeAvailable

        private val nativeAvailable: Boolean by lazy {
            try {
                Class.forName("com.k2fsa.sherpa.onnx.KeywordSpotter")
                true
            } catch (e: Throwable) {
                false
            }
        }

        fun send(context: Context, action: String) {
            val intent = Intent(context, WakeWordService::class.java).setAction(action)
            try {
                if (action == ACTION_START) {
                    context.startForegroundService(intent)
                } else if (isRunning) {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                // Android 14+ refuses a microphone service started from the
                // background (after a reboot, say); the settings screen and
                // the app's next launch start it again.
                Log.w(TAG, "Could not $action the wake word service", e)
                prefs(context).edit()
                    .putString(KEY_LAST_ERROR, "Could not start listening: ${e.message}")
                    .apply()
            }
        }
    }

    private var spotter: KeywordSpotter? = null
    private var detector: Spotting? = null

    @Volatile
    private var detecting = false
    private val handler = Handler(Looper.getMainLooper())
    private val resumeFallback = Runnable { startDetection() }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                // From the notification's stop action as well as from
                // Settings: either way the user means off until turned on.
                prefs(this).edit()
                    .putBoolean(KEY_ENABLED, false)
                    .putBoolean(KEY_RECORD_ENABLED, false)
                    .apply()
                stopEverything()
                return START_NOT_STICKY
            }
            ACTION_STOP_RECORDING -> {
                prefs(this).edit()
                    .putBoolean(KEY_RECORD_ENABLED, false)
                    .putBoolean(KEY_RECORD_SET, true)
                    .apply()
                val wakeWanted = prefs(this).getBoolean(KEY_ENABLED, false) &&
                    isConfigured(this)
                val wasListening = detecting
                stopDetection()
                if (wakeWanted) {
                    if (wasListening) startDetection()
                    updateNotification()
                    return START_STICKY
                }
                stopEverything()
                return START_NOT_STICKY
            }
            ACTION_PAUSE -> {
                handler.removeCallbacks(resumeFallback)
                stopDetection()
                handler.postDelayed(resumeFallback, RESUME_FALLBACK_MS)
                updateNotification()
                return START_STICKY
            }
            ACTION_RESUME -> {
                handler.removeCallbacks(resumeFallback)
                startDetection()
                updateNotification()
                return START_STICKY
            }
            ACTION_RELOAD -> {
                // Only while listening: a paused service picks the new
                // settings up when it resumes, from a rebuilt spotter.
                val wasListening = detecting
                stopDetection()
                spotter?.release()
                spotter = null
                if (wasListening) startDetection()
                return START_STICKY
            }
        }
        // ACTION_START, or the system restarting a sticky service.
        val p = prefs(this)
        val wakeWanted = p.getBoolean(KEY_ENABLED, false) && isConfigured(this)
        val recordWanted = p.getBoolean(KEY_RECORD_ENABLED, false)
        if (!wakeWanted && !recordWanted) {
            stopEverything()
            return START_NOT_STICKY
        }
        goForeground()
        isRunning = true
        startDetection()
        return START_STICKY
    }

    private fun goForeground() {
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= 30) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun loadSpotter(): KeywordSpotter {
        spotter?.let { return it }
        val p = prefs(this)
        val config = KeywordSpotterConfig(
            featConfig = FeatureConfig(sampleRate = SAMPLE_RATE, featureDim = 80),
            modelConfig = OnlineModelConfig(
                transducer = OnlineTransducerModelConfig(
                    encoder = "$MODEL_DIR/encoder-epoch-12-avg-2-chunk-16-left-64.int8.onnx",
                    decoder = "$MODEL_DIR/decoder-epoch-12-avg-2-chunk-16-left-64.int8.onnx",
                    joiner = "$MODEL_DIR/joiner-epoch-12-avg-2-chunk-16-left-64.int8.onnx",
                ),
                tokens = "$MODEL_DIR/tokens.txt",
                modelType = "zipformer2",
                numThreads = 1,
            ),
            maxActivePaths = 4,
            keywordsFile = "$MODEL_DIR/keywords.txt",
            keywordsScore = 1.0f,
            keywordsThreshold = p.getFloat(KEY_THRESHOLD, DEFAULT_THRESHOLD),
            numTrailingBlanks = 1,
        )
        return KeywordSpotter(assets, config).also { spotter = it }
    }

    private fun startDetection() {
        if (detecting) return
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            fail("Exa does not have microphone permission.")
            return
        }
        val p = prefs(this)
        val wakeWanted = p.getBoolean(KEY_ENABLED, false) && isConfigured(this)
        val recordWanted = p.getBoolean(KEY_RECORD_ENABLED, false)
        val kws = if (wakeWanted) {
            try {
                loadSpotter()
            } catch (e: Throwable) {
                Log.w(TAG, "Could not load the keyword spotter", e)
                if (!recordWanted) {
                    fail("Could not load the wake word model: ${e.message}")
                    return
                }
                p.edit()
                    .putString(KEY_LAST_ERROR, "Could not load the wake word model: ${e.message}")
                    .apply()
                null
            }
        } else {
            null
        }
        val spotting = kws?.let {
            Spotting(it, p.getString(KEY_KEYWORDS, null)
                ?.takeIf { value -> value.isNotBlank() } ?: DEFAULT_KEYWORDS)
        }
        if (spotting != null) {
            if (!VoiceAudio.setStandby(this, spotting) { session -> onWakeWord(session) }) {
                spotting.close()
                fail("Could not open the microphone. It may be busy.")
                return
            }
            if (!VoiceAudio.setRecording(this, recordWanted)) {
                // The wake phrase already has the microphone: keep that.
                Log.w(TAG, "Recording unavailable; still listening for the phrase")
            }
        } else {
            if (!recordWanted) {
                fail("Could not load the wake word model.")
                return
            }
            if (!VoiceAudio.setRecording(this, true)) {
                fail("Could not open the microphone. It may be busy.")
                return
            }
            VoiceAudio.setStandby(this, null, null)
        }
        detector = spotting
        detecting = true
        isListening = true
        Log.i(TAG, if (recordWanted) "Listening and recording" else "Listening for the wake word")
        if (wakeWanted && spotting != null) p.edit().remove(KEY_LAST_ERROR).apply()
        updateNotification()
    }

    /**
     * The spotter, run by [VoiceAudio] on its capture thread. Synchronized
     * so the service can close it while a block is being decoded.
     */
    private class Spotting(
        private val kws: KeywordSpotter,
        private val keywords: String,
    ) : VoiceAudio.Standby {
        private var stream: OnlineStream? = null
        private var closed = false

        @Synchronized
        override fun accept(samples: FloatArray): Boolean {
            if (closed) return false
            val s = stream ?: open().also { stream = it }
            s.acceptWaveform(samples, SAMPLE_RATE)
            while (kws.isReady(s)) {
                kws.decode(s)
                val keyword = kws.getResult(s).keyword
                if (keyword.isEmpty()) continue
                kws.reset(s)
                // A decoy is the spotter hearing something close, not the name.
                if (keyword.startsWith("WAKE")) return true
            }
            return false
        }

        private fun open(): OnlineStream = try {
            kws.createStream(keywords)
        } catch (e: Throwable) {
            // A phrase the model cannot spell: fall back to "Hey Exa" rather
            // than listen for nothing.
            Log.w(TAG, "Keywords rejected, using the default", e)
            kws.createStream(DEFAULT_KEYWORDS)
        }

        @Synchronized
        override fun reset() {
            stream?.release()
            stream = null
        }

        @Synchronized
        fun close() {
            closed = true
            reset()
        }
    }

    private fun stopDetection() {
        if (detecting) Log.i(TAG, "Stopped listening for the wake word")
        detecting = false
        isListening = false
        VoiceAudio.setStandby(this, null, null)
        // Also releases a configured conversation recorder so another
        // recogniser or a paused assistant can own the microphone.
        VoiceAudio.setRecording(this, false)
        detector?.close()
        detector = null
    }

    private fun fail(message: String) {
        Log.w(TAG, "Wake word unavailable: $message")
        prefs(this).edit().putString(KEY_LAST_ERROR, message).apply()
        detecting = false
        isListening = false
        updateNotification()
    }

    /**
     * Heard "Hey Exa": [VoiceAudio] is already transcribing [session]; the
     * voice session joins it when it starts. Session 0: no bundled model,
     * and the microphone has been let go for Android's recogniser.
     */
    private fun onWakeWord(session: Int) {
        Log.i(TAG, "Heard the wake word (session $session)")
        // Heard, said at once: the session takes a few seconds to appear,
        // and silence in that time reads as Exa not having heard.
        try {
            ToneGenerator(AudioManager.STREAM_MUSIC, 70).apply {
                startTone(ToneGenerator.TONE_PROP_ACK, 150)
                handler.postDelayed({ release() }, 400)
            }
        } catch (_: Exception) {
        }
        val p = prefs(this)
        p.edit()
            .putInt(KEY_DETECTIONS, p.getInt(KEY_DETECTIONS, 0) + 1)
            .putLong(KEY_LAST_DETECTION, System.currentTimeMillis())
            .apply()
        if (session == 0) {
            // No bundled recogniser: the microphone is free for Android's,
            // and this resumes on its own if the session never reports back.
            stopDetection()
            handler.removeCallbacks(resumeFallback)
            handler.postDelayed(resumeFallback, RESUME_FALLBACK_MS)
        }
        updateNotification()
        if (!VoiceLauncher.open(this, VoiceLauncher.MODE_LISTEN)) {
            // Could not open over whatever is on screen: back to listening
            // for the phrase rather than transcribing for nobody.
            if (session == 0) startDetection() else VoiceAudio.end(session)
        }
    }

    private fun stopEverything() {
        handler.removeCallbacks(resumeFallback)
        stopDetection()
        spotter?.release()
        spotter = null
        isRunning = false
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        handler.removeCallbacks(resumeFallback)
        stopDetection()
        spotter?.release()
        spotter = null
        isRunning = false
        super.onDestroy()
    }

    private fun buildNotification(): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        if (manager?.getNotificationChannel(CHANNEL_ID) == null) {
            manager?.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "Exa microphone",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description =
                        "Shown while Exa listens for its wake word or records conversations."
                    setShowBadge(false)
                },
            )
        }
        val p = prefs(this)
        val phrase = p.getString(KEY_PHRASE, null) ?: DEFAULT_PHRASE
        val wakeOn = p.getBoolean(KEY_ENABLED, false) && isConfigured(this)
        val recordOn = p.getBoolean(KEY_RECORD_ENABLED, false)
        val stop = PendingIntent.getService(
            this,
            1,
            Intent(this, WakeWordService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val talk = PendingIntent.getActivity(
            this,
            2,
            VoiceLauncher.sessionIntent(this, VoiceLauncher.MODE_LISTEN),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val recordings = PendingIntent.getActivity(
            this,
            4,
            VoiceLauncher.appIntent(this, "/recordings"),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val stopRecording = PendingIntent.getService(
            this,
            3,
            Intent(this, WakeWordService::class.java).setAction(ACTION_STOP_RECORDING),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        // In an Exa conversation session the microphone is transcribing.
        val listeningNow = isListening && VoiceAudio.activeSession == 0
        val title = when {
            !listeningNow && wakeOn -> "\"$phrase\" paused"
            !listeningNow -> "Recording paused"
            recordOn && wakeOn -> "Listening and recording"
            recordOn -> "Recording conversations"
            else -> "Listening for \"$phrase\""
        }
        val text = if (listeningNow) {
            if (recordOn) {
                "Conversations and calls are saved on this phone. Tap to review or stop."
            } else {
                "Detection runs on the phone; nothing is recorded."
            }
        } else {
            p.getString(KEY_LAST_ERROR, null) ?: "Exa has the microphone right now."
        }
        val builder = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(applicationInfo.icon)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(if (recordOn) recordings else talk)
        if (wakeOn) {
            builder.addAction(Notification.Action.Builder(null, "Talk now", talk).build())
        }
        if (recordOn) {
            builder.addAction(
                Notification.Action.Builder(null, "Stop recording", stopRecording).build(),
            )
        }
        if (wakeOn) {
            builder.addAction(
                Notification.Action.Builder(
                    null,
                    if (recordOn) "Stop everything" else "Stop listening",
                    stop,
                ).build(),
            )
        }
        return builder.build()
    }

    private fun updateNotification() {
        if (!isRunning) return
        getSystemService(NotificationManager::class.java)
            ?.notify(NOTIFICATION_ID, buildNotification())
    }
}
