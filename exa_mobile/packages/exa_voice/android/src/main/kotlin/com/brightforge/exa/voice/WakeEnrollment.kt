package com.brightforge.exa.voice

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.k2fsa.sherpa.onnx.FeatureConfig
import com.k2fsa.sherpa.onnx.KeywordSpotter
import com.k2fsa.sherpa.onnx.KeywordSpotterConfig
import com.k2fsa.sherpa.onnx.OnlineModelConfig
import com.k2fsa.sherpa.onnx.OnlineRecognizer
import com.k2fsa.sherpa.onnx.OnlineRecognizerConfig
import com.k2fsa.sherpa.onnx.OnlineTransducerModelConfig
import kotlin.math.abs

/**
 * Learns how the user says the wake phrase.
 *
 * The spotter matches fixed sequences of word pieces, written for how the
 * phrase is spelled. An accent that says "Exa" as "Eksah" or "Egzah" is
 * heard by the model as other pieces, and nothing matches. Here the user
 * says the phrase once, through the same microphone path the wake listener
 * uses, and the wake model itself transcribes it: the pieces it heard are
 * the keyword line that will match that voice. The app adds them to the
 * phrase's own lines (WakePhrase.learned in Dart).
 *
 * One take per call; the wake listener is paused for it, so saying the
 * phrase here does not open a session.
 */
object WakeEnrollment {
    private const val TAG = "ExaWakeEnroll"
    private const val SAMPLE_RATE = VoiceAudio.SAMPLE_RATE
    private const val MODEL_DIR = "kws"
    private const val SUFFIX = "-epoch-12-avg-2-chunk-16-left-64.int8.onnx"
    private const val MAX_MS = 4000
    private const val TRAILING_SILENCE_MS = 700

    /** Most pieces a learned line keeps: the phrase, not what follows it. */
    private const val MAX_PIECES = 7

    @Volatile private var busy = false
    private val main = Handler(Looper.getMainLooper())

    /**
     * Records one take and reports, on the main thread: `tokens` (the
     * learned line, empty when nothing usable was heard), `peak` (0..1, for
     * "speak up"), `matched` (the keyword the current [keywords] fired on,
     * empty if none) and `error`.
     */
    fun listen(
        context: Context,
        keywords: String,
        threshold: Float,
        done: (Map<String, Any?>) -> Unit,
    ) {
        if (busy || VoiceAudio.activeSession != 0) {
            done(mapOf("error" to "The microphone is busy. Try again in a moment."))
            return
        }
        busy = true
        val app = context.applicationContext
        val wasListening = WakeWordService.isListening
        if (wasListening) WakeWordService.send(app, WakeWordService.ACTION_PAUSE)
        Thread({
            val reply = try {
                // The listener lets go of the microphone on its own thread.
                val until = System.currentTimeMillis() + 1500
                while (VoiceAudio.isCapturing && System.currentTimeMillis() < until) {
                    Thread.sleep(50)
                }
                val audio = record(app)
                if (audio == null) {
                    mapOf("error" to "Could not open the microphone.")
                } else {
                    analyse(app, audio, keywords, threshold)
                }
            } catch (e: Throwable) {
                Log.w(TAG, "Enrollment failed", e)
                mapOf("error" to (e.message ?: "Something went wrong."))
            } finally {
                busy = false
                if (wasListening) WakeWordService.send(app, WakeWordService.ACTION_RESUME)
            }
            main.post { done(reply) }
        }, "exa-wake-enroll").start()
    }

    /** Up to [MAX_MS]; stops early once the phrase has been followed by a pause. */
    @SuppressLint("MissingPermission")
    private fun record(context: Context): FloatArray? {
        SpeakerAudio.startCapture(context)
        var record: AudioRecord? = null
        try {
            record = openRecord(MediaRecorder.AudioSource.VOICE_COMMUNICATION)
                ?: openRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION)
            if (record == null) return null
            // Learn the phrase through the microphone that will listen for it.
            SpeakerAudio.awaitRoute(context)
            Microphones.preferredInput(context)?.let { record.setPreferredDevice(it) }
            val total = SAMPLE_RATE * MAX_MS / 1000
            val out = FloatArray(total)
            val block = ShortArray(SAMPLE_RATE / 10)
            var filled = 0
            var loudest = 0f
            var quietSince = -1
            record.startRecording()
            while (filled < total) {
                val n = record.read(block, 0, minOf(block.size, total - filled))
                if (n <= 0) continue
                var peak = 0f
                for (i in 0 until n) {
                    val v = block[i] / 32768f
                    out[filled + i] = v
                    peak = maxOf(peak, abs(v))
                }
                filled += n
                loudest = maxOf(loudest, peak)
                // Speech heard, then a pause: the take is over.
                if (loudest > 0.02f && peak < loudest * 0.1f) {
                    if (quietSince < 0) quietSince = filled
                    if ((filled - quietSince) * 1000 / SAMPLE_RATE >= TRAILING_SILENCE_MS) break
                } else {
                    quietSince = -1
                }
            }
            return out.copyOf(filled)
        } finally {
            record?.let {
                try { it.stop() } catch (_: Exception) {}
                it.release()
            }
            SpeakerAudio.stopCapture()
        }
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
                maxOf(minBuffer, SAMPLE_RATE / 5),
            )
        } catch (e: Exception) {
            return null
        }
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            record.release()
            return null
        }
        return record
    }

    private fun model() = OnlineModelConfig(
        transducer = OnlineTransducerModelConfig(
            encoder = "$MODEL_DIR/encoder$SUFFIX",
            decoder = "$MODEL_DIR/decoder$SUFFIX",
            joiner = "$MODEL_DIR/joiner$SUFFIX",
        ),
        tokens = "$MODEL_DIR/tokens.txt",
        modelType = "zipformer2",
        numThreads = 1,
    )

    private fun analyse(
        context: Context,
        audio: FloatArray,
        keywords: String,
        threshold: Float,
    ): Map<String, Any?> {
        val peak = audio.maxOfOrNull { abs(it) } ?: 0f
        if (peak < 0.01f) return mapOf("tokens" to "", "peak" to peak.toDouble(), "matched" to "")
        // Where the speech ends, so pieces the model adds after it (it tends
        // to guess at a next word) are left out.
        val frame = SAMPLE_RATE / 100
        var lastLoud = 0
        for (f in 0 until audio.size / frame) {
            var m = 0f
            for (i in f * frame until (f + 1) * frame) m = maxOf(m, abs(audio[i]))
            if (m > peak * 0.1f) lastLoud = f
        }
        val lead = 0.25f
        val speechEnd = lead + (lastLoud + 1) / 100f + 0.15f
        val padded = FloatArray((SAMPLE_RATE * lead).toInt()) + audio + FloatArray(SAMPLE_RATE)

        val recognizer = OnlineRecognizer(
            context.assets,
            OnlineRecognizerConfig(
                featConfig = FeatureConfig(sampleRate = SAMPLE_RATE, featureDim = 80),
                modelConfig = model(),
                decodingMethod = "modified_beam_search",
                maxActivePaths = 4,
            ),
        )
        val tokens = try {
            val s = recognizer.createStream()
            s.acceptWaveform(padded, SAMPLE_RATE)
            s.inputFinished()
            while (recognizer.isReady(s)) recognizer.decode(s)
            val r = recognizer.getResult(s)
            s.release()
            r.tokens.indices
                .filter { it >= r.timestamps.size || r.timestamps[it] <= speechEnd }
                .map { r.tokens[it].replace(' ', '▁').trim() }
                .filter { it.isNotEmpty() }
                .take(MAX_PIECES)
        } finally {
            recognizer.release()
        }
        val line = if (tokens.size >= 3 && tokens[0].startsWith("▁")) tokens.joinToString(" ") else ""

        // Would the listener, as set up now, have woken for this take?
        val spotter = KeywordSpotter(
            context.assets,
            KeywordSpotterConfig(
                featConfig = FeatureConfig(sampleRate = SAMPLE_RATE, featureDim = 80),
                modelConfig = model(),
                maxActivePaths = 4,
                keywordsFile = "$MODEL_DIR/keywords.txt",
                keywordsScore = 1.0f,
                keywordsThreshold = threshold,
                numTrailingBlanks = 1,
            ),
        )
        val matched = try {
            val s = spotter.createStream(keywords)
            s.acceptWaveform(padded, SAMPLE_RATE)
            var hit = ""
            while (spotter.isReady(s) && hit.isEmpty()) {
                spotter.decode(s)
                hit = spotter.getResult(s).keyword
            }
            s.release()
            hit
        } finally {
            spotter.release()
        }
        Log.i(TAG, "Heard \"$line\" (peak ${"%.2f".format(peak)}), current keywords: ${matched.ifEmpty { "no match" }}")
        return mapOf("tokens" to line, "peak" to peak.toDouble(), "matched" to matched)
    }
}
