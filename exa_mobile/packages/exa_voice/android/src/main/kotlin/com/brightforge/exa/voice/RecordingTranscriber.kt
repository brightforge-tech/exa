package com.brightforge.exa.voice

import android.content.Context
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.util.Log
import com.k2fsa.sherpa.onnx.WaveReader
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import kotlin.math.floor
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * On-device transcription of saved recordings with the bundled speech model.
 *
 * The model is the same streaming recogniser live Exa sessions use
 * ([VoiceAudio]); this path shares it instead of loading another ~0.8 GB
 * copy. Audio is decoded to 16 kHz mono floats (WAV through sherpa's
 * WaveReader, compressed voice notes through Android's MediaCodec), split at
 * quiet points into chunks of a few minutes at most, and run
 * one chunk at a time. Nothing here logs transcript words.
 */
object RecordingTranscriber {
    private const val TAG = "ExaRecordAsr"

    /** Matches FileService.maxMediaAudioBytes on the Dart side. */
    private const val MAX_BYTES = 8 * 1024 * 1024L
    private const val MAX_CHUNK_SECONDS = 180
    private const val SEARCH_TAIL_SECONDS = 4

    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "exa-recording-asr")
    }

    fun hasModel(context: Context): Boolean = VoiceAudio.hasModel(context)

    fun transcribe(
        context: Context,
        path: String,
        callback: (Map<String, Any?>) -> Unit,
    ) {
        val app = context.applicationContext
        executor.execute {
            val outcome = try {
                transcribeLocked(app, path)
            } catch (e: Throwable) {
                Log.w(TAG, "Recording transcription failed (${e.javaClass.simpleName})")
                failed("The on-device speech model could not finish this recording.")
            }
            callback(outcome)
        }
    }

    private fun transcribeLocked(context: Context, path: String): Map<String, Any?> {
        val file = File(path)
        if (!file.exists() || !file.isFile) {
            return unsupported("The audio file is no longer on this phone.")
        }
        val size = file.length()
        if (size <= 0L) return unsupported("The audio file is empty.")
        if (size > MAX_BYTES) {
            return unsupported("This audio file is too large for on-device transcription.")
        }
        val samples = readAudio(file)
            ?: return unsupported("This audio format could not be read on this device.")
        if (samples.isEmpty()) {
            return unsupported("The audio file contains no sound.")
        }
        val chunks = splitChunks(samples)
        if (!VoiceAudio.beginRecordingTranscription(context)) {
            return failed("The on-device speech model could not be loaded.")
        }
        try {
            val parts = ArrayList<String>()
            for (chunk in chunks) {
                val text = try {
                    VoiceAudio.transcribeChunk(chunk)
                } catch (e: Throwable) {
                    Log.w(TAG, "Recording chunk failed (${e.javaClass.simpleName})")
                    return failed("The on-device speech model failed while transcribing.")
                }
                if (!text.isNullOrBlank()) parts.add(text.trim())
            }
            if (parts.isEmpty()) {
                return empty("No speech was found in this recording.")
            }
            return done(parts.joinToString(" "))
        } finally {
            VoiceAudio.endRecordingTranscription()
        }
    }

    // ------------------------------------------------------------ audio input

    private fun readAudio(file: File): FloatArray? {
        val header = ByteArray(12)
        val read = try {
            file.inputStream().use { it.read(header) }
        } catch (e: Throwable) {
            return null
        }
        val isWav = read == 12 &&
            String(header, 0, 4, Charsets.US_ASCII) == "RIFF" &&
            String(header, 8, 4, Charsets.US_ASCII) == "WAVE"
        if (isWav) {
            val wave = try {
                WaveReader.readWave(file.absolutePath)
            } catch (e: Throwable) {
                Log.w(TAG, "WAV read failed (${e.javaClass.simpleName})")
                return null
            }
            val rate = wave.sampleRate
            if (rate <= 0 || wave.samples.isEmpty()) return null
            return if (rate == VoiceAudio.SAMPLE_RATE) {
                wave.samples
            } else {
                resampleLinear(wave.samples, rate, VoiceAudio.SAMPLE_RATE)
            }
        }
        return decodeCompressed(file.absolutePath)
    }

    private fun resampleLinear(
        samples: FloatArray,
        fromRate: Int,
        toRate: Int,
    ): FloatArray {
        if (fromRate == toRate || samples.isEmpty()) return samples
        val ratio = fromRate.toDouble() / toRate
        val count = (samples.size.toDouble() * toRate / fromRate).roundToInt()
            .coerceAtLeast(0)
        if (count == 0) return FloatArray(0)
        val out = FloatArray(count)
        val last = samples.size - 1
        for (i in 0 until count) {
            val pos = i * ratio
            val idx = floor(pos).toInt().coerceIn(0, last)
            val next = min(idx + 1, last)
            val frac = (pos - floor(pos)).toFloat()
            out[i] = samples[idx] + (samples[next] - samples[idx]) * frac
        }
        return out
    }

    private fun decodeCompressed(path: String): FloatArray? {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(path)
            var track = -1
            var format: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val candidate = extractor.getTrackFormat(i)
                val mime = candidate.stringOr(MediaFormat.KEY_MIME)
                if (mime != null && mime.startsWith("audio/")) {
                    track = i
                    format = candidate
                    break
                }
            }
            if (track < 0 || format == null) return null
            val mime = format.stringOr(MediaFormat.KEY_MIME) ?: return null
            val inputRate = format.intOr(MediaFormat.KEY_SAMPLE_RATE, 44_100)
            val inputChannels = format.intOr(MediaFormat.KEY_CHANNEL_COUNT, 1).coerceAtLeast(1)
            extractor.selectTrack(track)

            val decoder = MediaCodec.createDecoderByType(mime)
            codec = decoder
            decoder.configure(format, null, null, 0)
            decoder.start()

            val sink = PcmResampler(VoiceAudio.SAMPLE_RATE)
            sink.setFormat(inputRate, inputChannels, AudioFormat.ENCODING_PCM_16BIT)

            var inputDone = false
            var outputDone = false
            val info = MediaCodec.BufferInfo()
            while (!outputDone) {
                if (!inputDone) {
                    val inputIndex = decoder.dequeueInputBuffer(10_000)
                    if (inputIndex >= 0) {
                        val input = decoder.getInputBuffer(inputIndex)
                        if (input == null) {
                            decoder.queueInputBuffer(
                                inputIndex, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            inputDone = true
                        } else {
                            input.clear()
                            val size = extractor.readSampleData(input, 0)
                            if (size < 0) {
                                decoder.queueInputBuffer(
                                    inputIndex,
                                    0,
                                    0,
                                    0,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                                )
                                inputDone = true
                            } else {
                                decoder.queueInputBuffer(
                                    inputIndex,
                                    0,
                                    size,
                                    extractor.sampleTime,
                                    0,
                                )
                                extractor.advance()
                            }
                        }
                    }
                }

                val outputIndex = decoder.dequeueOutputBuffer(info, 10_000)
                when {
                    outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val outFormat = decoder.outputFormat
                        val rate = outFormat.intOr(MediaFormat.KEY_SAMPLE_RATE, inputRate)
                        val channels = outFormat.intOr(
                            MediaFormat.KEY_CHANNEL_COUNT,
                            inputChannels,
                        )
                        val encoding = outFormat.intOr(
                            MediaFormat.KEY_PCM_ENCODING,
                            AudioFormat.ENCODING_PCM_16BIT,
                        )
                        if (!sink.setFormat(rate, channels, encoding)) {
                            return null
                        }
                    }
                    outputIndex >= 0 -> {
                        val out = decoder.getOutputBuffer(outputIndex)
                        val eos = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                        if (out != null && info.size > 0) {
                            if (!sink.append(out, info.offset, info.size)) {
                                decoder.releaseOutputBuffer(outputIndex, false)
                                return null
                            }
                        }
                        decoder.releaseOutputBuffer(outputIndex, false)
                        if (eos) outputDone = true
                    }
                    else -> Unit // INFO_TRY_AGAIN_LATER / INFO_OUTPUT_BUFFERS_CHANGED
                }
            }
            val samples = sink.finish()
            return if (samples.isEmpty()) null else samples
        } catch (e: Throwable) {
            Log.w(TAG, "Compressed audio decode failed (${e.javaClass.simpleName})")
            return null
        } finally {
            try {
                codec?.stop()
            } catch (_: Throwable) {
            }
            try {
                codec?.release()
            } catch (_: Throwable) {
            }
            extractor.release()
        }
    }

    private fun MediaFormat.intOr(key: String, fallback: Int): Int =
        if (containsKey(key)) getInteger(key) else fallback

    private fun MediaFormat.stringOr(key: String): String? =
        if (containsKey(key)) getString(key) else null

    /**
     * Decodes MediaCodec PCM buffers into 16 kHz mono floats using streaming
     * linear interpolation, so long recordings do not need a second full-rate
     * copy of the audio in memory.
     */
    private class PcmResampler(private val dstRate: Int) {
        private var srcRate = dstRate
        private var channels = 1
        private var encoding = AudioFormat.ENCODING_PCM_16BIT
        private var ratio = 1.0
        private val out = FloatArrayBuilder()
        private var sourceBase = 0L
        private var prev = 0f
        private var hasPrev = false
        private var lastSample = 0f
        private var nextOut = 0L

        fun setFormat(rate: Int, channelCount: Int, pcmEncoding: Int): Boolean {
            if (rate <= 0 || channelCount <= 0) return false
            if (sourceBase > 0L && (rate != srcRate || channelCount != channels)) {
                return false
            }
            srcRate = rate
            channels = channelCount
            encoding = pcmEncoding
            ratio = srcRate.toDouble() / dstRate
            return true
        }

        fun append(buffer: ByteBuffer, offset: Int, size: Int): Boolean {
            val bytesPerSample = when (encoding) {
                AudioFormat.ENCODING_PCM_FLOAT -> 4
                AudioFormat.ENCODING_PCM_8BIT -> 1
                AudioFormat.ENCODING_PCM_16BIT,
                AudioFormat.ENCODING_DEFAULT,
                -> 2
                else -> return false
            }
            val frameBytes = bytesPerSample * channels
            val frames = size / frameBytes
            if (frames <= 0) return true
            val view = buffer.duplicate()
            view.position(offset)
            view.limit(offset + frames * frameBytes)
            view.order(ByteOrder.LITTLE_ENDIAN)
            val mono = FloatArray(frames)
            for (i in 0 until frames) {
                var sum = 0f
                for (c in 0 until channels) {
                    val value = when (encoding) {
                        AudioFormat.ENCODING_PCM_FLOAT -> view.float
                        AudioFormat.ENCODING_PCM_8BIT ->
                            ((view.get().toInt() and 0xff) - 128) / 128f
                        else -> view.short.toFloat() / 32768f
                    }
                    sum += value
                }
                mono[i] = sum / channels
            }

            lastSample = mono[frames - 1]
            if (srcRate == dstRate) {
                for (value in mono) out.add(value)
            } else {
                val chunkStart = sourceBase
                val chunkEnd = sourceBase + frames - 1
                while (true) {
                    val pos = nextOut * ratio
                    val floorIndex = floor(pos).toLong()
                    val frac = (pos - floor(pos)).toFloat()
                    if (floorIndex > chunkEnd) break
                    if (floorIndex < chunkStart - 1) break
                    val s0 = if (floorIndex == chunkStart - 1) {
                        if (!hasPrev) break
                        prev
                    } else {
                        mono[(floorIndex - chunkStart).toInt()]
                    }
                    if (frac == 0f) {
                        out.add(s0)
                    } else {
                        val nextIndex = floorIndex + 1
                        if (nextIndex > chunkEnd) break
                        val s1 = if (nextIndex == chunkStart - 1) {
                            prev
                        } else {
                            mono[(nextIndex - chunkStart).toInt()]
                        }
                        out.add(s0 + (s1 - s0) * frac)
                    }
                    nextOut++
                }
            }
            prev = mono[frames - 1]
            lastSample = prev
            hasPrev = true
            sourceBase += frames
            return true
        }

        fun finish(): FloatArray {
            if (srcRate == dstRate) return out.toArray()
            val lastIndex = sourceBase - 1
            if (lastIndex >= 0) {
                while (true) {
                    val pos = nextOut * ratio
                    val floorIndex = floor(pos).toLong()
                    if (floorIndex > lastIndex) break
                    if (floorIndex < lastIndex) break
                    // The only outputs left are fractional positions on the
                    // final sample; clamp them to that sample's value.
                    out.add(lastSample)
                    nextOut++
                }
            }
            return out.toArray()
        }
    }

    private class FloatArrayBuilder {
        private var data = FloatArray(1024)
        private var size = 0

        fun add(value: Float) {
            if (size == data.size) data = data.copyOf(size * 2)
            data[size++] = value
        }

        fun toArray(): FloatArray =
            if (size == data.size) data else data.copyOf(size)
    }

    // -------------------------------------------------------------- chunking

    private fun splitChunks(samples: FloatArray): List<FloatArray> {
        val rate = VoiceAudio.SAMPLE_RATE
        val max = rate * MAX_CHUNK_SECONDS
        if (samples.size <= max) return listOf(samples)
        val chunks = ArrayList<FloatArray>()
        val tail = rate * SEARCH_TAIL_SECONDS
        val frame = rate / 100 // 10 ms energy frame
        var start = 0
        while (samples.size - start > max) {
            val limit = start + max
            val searchStart = limit - tail
            var cut = limit
            var quietest = Float.MAX_VALUE
            var pos = searchStart
            while (pos + frame <= limit) {
                var energy = 0f
                for (i in pos until pos + frame) {
                    val value = samples[i]
                    energy += value * value
                }
                val rms = sqrt(energy / frame)
                if (rms < quietest) {
                    quietest = rms
                    cut = pos + frame
                }
                pos += frame
            }
            if (cut <= start) cut = limit
            chunks.add(samples.copyOfRange(start, cut))
            start = cut
        }
        if (start < samples.size) chunks.add(samples.copyOfRange(start, samples.size))
        return chunks
    }

    // ---------------------------------------------------------------- results

    private fun done(text: String): Map<String, Any?> =
        mapOf("status" to "done", "text" to text)

    private fun empty(detail: String): Map<String, Any?> =
        mapOf("status" to "empty", "detail" to detail)

    private fun failed(detail: String): Map<String, Any?> =
        mapOf("status" to "failed", "detail" to detail)

    private fun unsupported(detail: String): Map<String, Any?> =
        mapOf("status" to "unsupported", "detail" to detail)
}
