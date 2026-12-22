package com.brightforge.exa.voice

import android.content.Context
import android.media.AudioManager
import android.util.Log
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.util.UUID
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Always-on conversation/call recorder fed by [VoiceAudio]'s capture loop.
 *
 * It never opens its own microphone: VoiceAudio remains the single owner and
 * passes the same 100 ms float blocks the wake spotter sees. In conversation
 * mode it starts when [SpeechDetector] hears a voice, prepends the pre-roll
 * ring (the last 1.5 s) so the opening words are not clipped, and stops after
 * [SILENCE_HANGOVER_CHUNKS] without one. In call mode, when Android reports
 * MODE_IN_CALL or MODE_IN_COMMUNICATION for an app/telephony call, it records
 * continuously until the call ends. VoiceAudio suspends it while Exa's own
 * voice session owns the microphone.
 *
 * A segment with less than [MIN_VOICED_SAMPLES] of speech is thrown away,
 * calls included: Android hands apps silence during many cellular calls, and
 * a recording of nothing is worse than none.
 *
 * Each segment is written as 16 kHz mono PCM16 WAV to a `.part` file, trimmed
 * to the last speech plus a short tail for conversations, capped at four
 * minutes (~7.7 MB) so it stays under the 8 MB transcription ceiling, then
 * atomically renamed to `<uuid>.wav` and announced through [RecordingSpool].
 */
class ConversationRecorder(private val context: Context) {
    companion object {
        private const val TAG = "ExaRecorder"
        private const val SAMPLE_RATE = VoiceAudio.SAMPLE_RATE
        private const val BYTES_PER_SECOND = SAMPLE_RATE * 2
        /** Less speech than this is a cough or one word, not a conversation. */
        private const val MIN_VOICED_SAMPLES = SAMPLE_RATE * 3L / 2
        /** The end of a conversation cut at the size cap may be shorter. */
        private const val MIN_VOICED_CONTINUED = SAMPLE_RATE * 3L / 10
        private const val TAIL_PAD_SAMPLES = (SAMPLE_RATE * 0.6f).toInt()
        /** 10 s: people pause to think, and a conversation split at every
         *  pause gives the task finder fragments without their context. */
        private const val SILENCE_HANGOVER_CHUNKS = 100
        private const val MAX_SEGMENT_SAMPLES = SAMPLE_RATE * 240L
    }

    private val audioManager = context.getSystemService(AudioManager::class.java)

    /** Throws when the model cannot load; VoiceAudio reports it. */
    private val speech = SpeechDetector(context)

    @Volatile
    private var closed = false

    @Volatile
    private var recording = false

    /** A segment is being written right now. */
    val isRecordingSegment: Boolean get() = recording

    private var recordingCall = false
    private var recordingSource = "conversation"
    private var currentId: String? = null
    private var partFile: File? = null
    private var targetFile: File? = null
    private var out: BufferedOutputStream? = null
    private var totalSamples = 0L
    private var lastSpeechEnd = 0L
    private var startedAtMs = 0L

    private var voicedSamples = 0L
    private var peak = 0f
    /** This segment carries on from one cut at the size cap. */
    private var continued = false
    private var silentStreak = 0
    private var callInactiveStreak = 0

    /** Called by VoiceAudio when it starts its own Exa voice session. */
    @Synchronized
    fun suspend() {
        if (closed) return
        try {
            if (recording) finishActiveLocked()
        } catch (e: Throwable) {
            Log.w(TAG, "Could not finish recording before session", e)
            abandonActiveLocked()
        }
        silentStreak = 0
        callInactiveStreak = 0
    }

    /** Called when VoiceAudio returns from an Exa voice session to standby. */
    @Synchronized
    fun resumeAfterSession() {
        if (closed) return
        speech.reset()
        silentStreak = 0
        callInactiveStreak = 0
    }

    /** True while a phone/app call is active and recording is in call mode. */
    @Synchronized
    fun isInCall(): Boolean = isCallMode()

    /** Permanently stops this recorder; further accepts are ignored. */
    @Synchronized
    fun finishAll() {
        if (closed) return
        closed = true
        try {
            if (recording) finishActiveLocked()
        } catch (e: Throwable) {
            Log.w(TAG, "Could not finish recording", e)
            abandonActiveLocked()
        }
        speech.release()
    }

    /**
     * Consumes one captured block. [preRoll] is invoked lazily only when a
     * segment starts, and returns VoiceAudio's last 1.5 s of audio.
     */
    @Synchronized
    fun accept(samples: FloatArray, preRoll: () -> FloatArray) {
        if (closed || samples.isEmpty()) return
        try {
            acceptLocked(samples, preRoll)
        } catch (e: Throwable) {
            Log.w(TAG, "Recording stopped", e)
            abandonActiveLocked()
        }
    }

    private fun acceptLocked(samples: FloatArray, preRoll: () -> FloatArray) {
        val callMode = isCallMode()
        val speaking = speech.accept(samples)
        if (callMode) {
            callInactiveStreak = 0
        }

        if (recording && recordingCall) {
            if (callMode) {
                writeBlockLocked(samples, speaking)
                if (totalSamples >= MAX_SEGMENT_SAMPLES) rotateCallLocked()
            } else {
                callInactiveStreak++
                if (callInactiveStreak >= 2) {
                    finishActiveLocked()
                }
            }
            return
        }

        if (recording) {
            // Active face-to-face conversation.
            if (callMode) {
                finishActiveLocked()
                startLocked("call", preRoll())
                writeBlockLocked(samples, speaking)
                return
            }
            writeBlockLocked(samples, speaking)
            if (speaking) silentStreak = 0 else silentStreak++
            if (totalSamples >= MAX_SEGMENT_SAMPLES) {
                // Still going: carry on in a new file, nothing lost between.
                finishActiveLocked()
                startLocked("conversation", FloatArray(0))
                continued = true
            } else if (silentStreak >= SILENCE_HANGOVER_CHUNKS) {
                finishActiveLocked()
            }
            return
        }

        // Idle.
        if (callMode) {
            startLocked("call", preRoll())
            writeBlockLocked(samples, speaking)
            return
        }

        if (!speaking) return
        val pre = try {
            preRoll()
        } catch (_: Throwable) {
            FloatArray(0)
        }
        startLocked("conversation", pre)
        writeBlockLocked(samples, speech = true)
    }

    private fun rotateCallLocked() {
        finishActiveLocked()
        // Continue the same call in the next 4-minute segment. The next block
        // starts fresh (no duplicated pre-roll across the cut).
        startLocked("call", FloatArray(0))
        continued = true
        // The next captured block is written on the following accept.
    }

    private fun writeBlockLocked(samples: FloatArray, speech: Boolean) {
        val stream = out ?: return
        val pcm = ByteArray(samples.size * 2)
        var at = 0
        for (i in samples.indices) {
            peak = max(peak, abs(samples[i]))
            val scaled = (samples[i].coerceIn(-1f, 1f) * 32767f).toInt()
            pcm[at++] = (scaled and 0xff).toByte()
            pcm[at++] = ((scaled shr 8) and 0xff).toByte()
        }
        stream.write(pcm)
        totalSamples += samples.size
        if (speech) {
            lastSpeechEnd = totalSamples
            voicedSamples += samples.size
        }
    }

    private fun startLocked(source: String, preRoll: FloatArray) {
        val id = UUID.randomUUID().toString()
        val dir = RecordingSpool.recordingsDir(context)
        val finalFile = File(dir, "$id.wav")
        val part = File(dir, "$id.wav.part")
        val stream = BufferedOutputStream(FileOutputStream(part))
        // Placeholder WAV header; patched when finalized.
        stream.write(ByteArray(44))
        currentId = id
        targetFile = finalFile
        partFile = part
        out = stream
        recording = true
        recordingCall = source == "call"
        recordingSource = source
        resetCounters()
        callInactiveStreak = 0
        startedAtMs = System.currentTimeMillis() -
            (preRoll.size * 1000L / SAMPLE_RATE)
        if (preRoll.isNotEmpty()) writeBlockLocked(preRoll, speech = false)
    }

    private fun finishActiveLocked() {
        if (!recording) return
        val stream = out
        val part = partFile
        val finalFile = targetFile
        val id = currentId
        val call = recordingCall
        val source = recordingSource
        val total = totalSamples
        val speechEnd = lastSpeechEnd
        val started = startedAtMs

        recording = false
        out = null
        partFile = null
        targetFile = null
        currentId = null

        try {
            stream?.flush()
            stream?.close()
        } catch (e: Throwable) {
            Log.w(TAG, "Could not close recording stream", e)
            if (part != null) part.delete()
            resetCounters()
            return
        }
        if (part == null || finalFile == null || id == null || total <= 0L) {
            part?.delete()
            resetCounters()
            return
        }

        val keepSamples = if (call) {
            total
        } else {
            val tail = if (speechEnd > 0L) speechEnd + TAIL_PAD_SAMPLES else total
            min(total, tail)
        }
        // Lengths and levels only: never the words.
        val facts = "$source ${keepSamples * 1000L / SAMPLE_RATE} ms, " +
            "${voicedSamples * 1000L / SAMPLE_RATE} ms of speech, peak $peak"
        if (voicedSamples < (if (continued) MIN_VOICED_CONTINUED else MIN_VOICED_SAMPLES)) {
            Log.i(TAG, "Dropped $facts")
            part.delete()
            resetCounters()
            return
        }
        val dataBytes = keepSamples * 2L
        try {
            RandomAccessFile(part, "rw").use { raf ->
                raf.seek(0L)
                raf.write(wavHeader(dataBytes))
                raf.setLength(44L + dataBytes)
            }
            if (!part.renameTo(finalFile)) {
                part.delete()
                resetCounters()
                return
            }
        } catch (e: Throwable) {
            Log.w(TAG, "Could not finalize recording", e)
            part.delete()
            resetCounters()
            return
        }

        val durationMs = keepSamples * 1000L / SAMPLE_RATE
        val size = 44L + dataBytes
        Log.i(TAG, "Saved $facts")
        RecordingSpool.append(
            context = context,
            id = id,
            source = source,
            audioPath = finalFile.absolutePath,
            mimeType = "audio/wav",
            durationMs = durationMs,
            sizeBytes = size,
            startedAtMs = started,
            endedAtMs = System.currentTimeMillis(),
        )
        resetCounters()
    }

    private fun resetCounters() {
        totalSamples = 0L
        lastSpeechEnd = 0L
        silentStreak = 0
        voicedSamples = 0L
        peak = 0f
        continued = false
    }

    private fun abandonActiveLocked() {
        try {
            out?.close()
        } catch (_: Throwable) {
        }
        out = null
        partFile?.delete()
        partFile = null
        targetFile = null
        currentId = null
        recording = false
        recordingCall = false
        resetCounters()
    }

    private fun isCallMode(): Boolean {
        val mode = try {
            audioManager?.mode ?: AudioManager.MODE_NORMAL
        } catch (_: Throwable) {
            AudioManager.MODE_NORMAL
        }
        return mode == AudioManager.MODE_IN_CALL ||
            mode == AudioManager.MODE_IN_COMMUNICATION
    }

    private fun wavHeader(dataBytes: Long): ByteArray {
        val header = ByteArray(44)
        fun putInt(offset: Int, value: Int) {
            header[offset] = (value and 0xff).toByte()
            header[offset + 1] = ((value shr 8) and 0xff).toByte()
            header[offset + 2] = ((value shr 16) and 0xff).toByte()
            header[offset + 3] = ((value shr 24) and 0xff).toByte()
        }
        fun putShort(offset: Int, value: Int) {
            header[offset] = (value and 0xff).toByte()
            header[offset + 1] = ((value shr 8) and 0xff).toByte()
        }
        val dataInt = dataBytes.coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
        header[0] = 'R'.code.toByte()
        header[1] = 'I'.code.toByte()
        header[2] = 'F'.code.toByte()
        header[3] = 'F'.code.toByte()
        putInt(4, 36 + dataInt)
        header[8] = 'W'.code.toByte()
        header[9] = 'A'.code.toByte()
        header[10] = 'V'.code.toByte()
        header[11] = 'E'.code.toByte()
        header[12] = 'f'.code.toByte()
        header[13] = 'm'.code.toByte()
        header[14] = 't'.code.toByte()
        header[15] = ' '.code.toByte()
        putInt(16, 16)
        putShort(20, 1)
        putShort(22, 1)
        putInt(24, SAMPLE_RATE)
        putInt(28, BYTES_PER_SECOND)
        putShort(32, 2)
        putShort(34, 16)
        header[36] = 'd'.code.toByte()
        header[37] = 'a'.code.toByte()
        header[38] = 't'.code.toByte()
        header[39] = 'a'.code.toByte()
        putInt(40, dataInt)
        return header
    }
}
