package com.brightforge.exa.voice

import android.content.Context
import com.k2fsa.sherpa.onnx.SileroVadModelConfig
import com.k2fsa.sherpa.onnx.TenVadModelConfig
import com.k2fsa.sherpa.onnx.Vad
import com.k2fsa.sherpa.onnx.VadModelConfig

/**
 * Tells a voice from a noise, with the Silero model bundled in assets/vad.
 *
 * Loudness cannot: a door or a cup is louder than somebody talking across the
 * room, so a level trigger saves the first and misses the second. The model
 * costs well under a millisecond per 100 ms block. Not thread-safe;
 * [ConversationRecorder] calls it under its own lock.
 */
internal class SpeechDetector(context: Context) {
    private val vad = Vad(
        context.assets,
        VadModelConfig(
            sileroVadModelConfig = SileroVadModelConfig(
                model = MODEL,
                threshold = 0.5f,
                minSilenceDuration = 0.25f,
                minSpeechDuration = 0.25f,
                windowSize = 512,
                maxSpeechDuration = 20f,
            ),
            tenVadModelConfig = TenVadModelConfig(),
            sampleRate = VoiceAudio.SAMPLE_RATE,
            numThreads = 1,
            provider = "cpu",
            debug = false,
        ),
    )

    /** Whether somebody is speaking as of the end of this block. */
    fun accept(samples: FloatArray): Boolean {
        vad.acceptWaveform(samples)
        val speaking = vad.isSpeechDetected()
        // Only the answer is wanted; drop the audio the model collects.
        while (!vad.empty()) vad.pop()
        return speaking
    }

    fun reset() = vad.reset()

    fun release() = vad.release()

    private companion object {
        const val MODEL = "vad/silero_vad.onnx"
    }
}
