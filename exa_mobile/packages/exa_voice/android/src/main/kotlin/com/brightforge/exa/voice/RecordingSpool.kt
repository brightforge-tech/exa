package com.brightforge.exa.voice

import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.util.Log
import org.json.JSONObject
import java.io.File
import java.time.Instant

/**
 * Handover file for finalized conversation/call recordings.
 *
 * Saving is silent: the user hears about a recording once, from Dart, when it
 * turned out to hold something for them to do.
 *
 * The foreground service can outlive the Flutter engine, so each finalized
 * WAV is announced by appending one JSON line to [FILE_NAME] under filesDir.
 * Dart's RecordingSpoolReader drains the file in the foreground app and in
 * the WorkManager isolate, validating the WAV path and header before creating
 * a database row. The file is a bounded append log: past [MAX_BYTES] the
 * oldest half is dropped and its WAV files deleted, so a phone left untouched
 * cannot accumulate an unbounded backlog.
 */
object RecordingSpool {
    private const val TAG = "ExaRecordingSpool"
    const val FILE_NAME = "exa_recordings_spool.jsonl"
    const val RECORDINGS_DIR = "recordings"
    private const val JOB_SERVICE = "com.brightforge.exa.jobs.ExaJobService"
    private const val PROCESS_DELAY_MS = 15_000L
    private const val MAX_BYTES = 512 * 1024L

    fun path(context: Context): String =
        File(context.filesDir, FILE_NAME).absolutePath

    fun recordingsDir(context: Context): File =
        File(context.filesDir, RECORDINGS_DIR).also { it.mkdirs() }

    /**
     * Appends one finalized recording line and has it processed. Best
     * effort: a failure here is logged, never thrown into the audio thread.
     */
    @Synchronized
    fun append(
        context: Context,
        id: String,
        source: String,
        audioPath: String,
        mimeType: String,
        durationMs: Long,
        sizeBytes: Long,
        startedAtMs: Long,
        endedAtMs: Long,
    ) {
        try {
            val line = JSONObject().apply {
                put("id", id)
                put("source", source)
                put("audio_path", audioPath)
                put("mime_type", mimeType)
                put("duration_ms", durationMs)
                put("size_bytes", sizeBytes)
                put("started_at", Instant.ofEpochMilli(startedAtMs).toString())
                put("ended_at", Instant.ofEpochMilli(endedAtMs).toString())
            }.toString()
            val file = File(path(context))
            file.appendText("$line\n")
            trim(context, file)
        } catch (e: Throwable) {
            Log.w(TAG, "Could not spool recording $id", e)
        }
        scheduleProcessing(context)
    }

    private val main = Handler(Looper.getMainLooper())
    private var processing: Runnable? = null

    /**
     * Has the app transcribe what was just saved, without waiting for Exa to
     * be opened or a scheduled job to come round. Held back while another
     * segment is being written, so a conversation in pieces is one run and
     * one load of the transcription model. If Android refuses the start, the
     * line stays in the spool for the next background pass.
     */
    private fun scheduleProcessing(context: Context) {
        val app = context.applicationContext
        main.post {
            processing?.let { main.removeCallbacks(it) }
            val run = object : Runnable {
                override fun run() {
                    if (VoiceAudio.isRecordingSegment || VoiceAudio.activeSession != 0) {
                        main.postDelayed(this, PROCESS_DELAY_MS)
                        return
                    }
                    processing = null
                    try {
                        app.startForegroundService(
                            Intent().setClassName(app.packageName, JOB_SERVICE),
                        )
                    } catch (e: Exception) {
                        Log.w(TAG, "Could not start processing; the next pass will", e)
                    }
                }
            }
            processing = run
            main.postDelayed(run, PROCESS_DELAY_MS)
        }
    }

    private fun trim(context: Context, file: File) {
        if (!file.exists() || file.length() <= MAX_BYTES) return
        val lines = file.readLines().filter { it.isNotBlank() }.toMutableList()
        if (lines.size < 4) return
        val dropCount = lines.size / 2
        val dropped = lines.subList(0, dropCount)
        for (line in dropped) {
            try {
                val path = JSONObject(line).optString("audio_path")
                deleteIfOwned(context, path)
            } catch (_: Throwable) {
                // Keep the remaining lines; an unreadable dropped line is no
                // reason to block future appends.
            }
        }
        val kept = lines.subList(dropCount, lines.size)
        file.writeText(kept.joinToString("\n") + "\n")
    }

    private fun deleteIfOwned(context: Context, path: String) {
        if (path.isEmpty()) return
        try {
            val dir = recordingsDir(context).canonicalFile
            val candidate = File(path).canonicalFile
            if (candidate.parentFile != dir) return
            if (!candidate.name.endsWith(".wav")) return
            if (candidate.exists()) candidate.delete()
        } catch (_: Throwable) {
        }
    }
}
