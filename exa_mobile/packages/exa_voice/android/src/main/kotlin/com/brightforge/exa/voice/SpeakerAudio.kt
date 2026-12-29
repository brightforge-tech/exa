package com.brightforge.exa.voice

import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log

/**
 * Keeps Exa on the audio route of the chosen microphone ([Microphones]): the
 * phone's speakerphone path unless the user picked another one.
 *
 * Android picks the physical microphone inside its audio policy, not from
 * [MediaRecorder.AudioSource] alone: requesting the communication device
 * (the loudspeaker) and recording with VOICE_COMMUNICATION makes the policy
 * pair the speaker with the phone's far-field/back microphone where the
 * device exposes one. Capture-only features stay out of communication mode
 * themselves, so call detection in [ConversationRecorder] still sees the
 * phone's real mode; only Exa's own spoken voice session enters call mode.
 *
 * An actual phone or app call owns the route. While one is active this
 * withdraws Exa's request (and leaves the legacy speakerphone flag alone on
 * older Android) until the call ends. [VoiceAudio]'s capture loop refreshes
 * continuously; system-recogniser features get a small poller while their
 * route is held so a call that starts and ends still restores the speaker.
 */
object SpeakerAudio {
    private const val TAG = "ExaSpeakerAudio"
    private const val POLL_MS = 500L
    /** A Bluetooth link takes a second or two; don't ask again meanwhile. */
    private const val RETRY_MS = 5_000L

    private val lock = Any()
    private val main = Handler(Looper.getMainLooper())
    private var app: Context? = null
    private var captureUsers = 0
    private var speechUsers = 0
    /** True while Exa's own PCM voice session is speaking in call mode. */
    private var ownCall = false
    /** Whether our communication-device/speakerphone request is applied. */
    private var applied = false
    /** The device last requested, and when, on API 31+. */
    private var requestedId = 0
    private var requestedAt = 0L
    /** Pre-request flag, restored while a real call owns the legacy route. */
    private var legacyPrevious = false
    private var legacyHeldForCall = false
    private var polling = false

    private val poll = Runnable {
        synchronized(lock) {
            applyLocked()
            updatePollLocked()
        }
    }

    /** The shared capture loop is opening or holding the microphone. */
    fun startCapture(context: Context) {
        synchronized(lock) {
            remember(context)
            captureUsers++
            applyLocked()
            updatePollLocked()
        }
    }

    fun stopCapture() {
        synchronized(lock) {
            captureUsers = maxOf(0, captureUsers - 1)
            applyLocked()
            updatePollLocked()
        }
    }

    /** A system-recogniser feature (speech_to_text / dictation) is listening. */
    fun acquireSpeechRoute(context: Context) {
        synchronized(lock) {
            remember(context)
            speechUsers++
            applyLocked()
            updatePollLocked()
        }
    }

    fun releaseSpeechRoute() {
        synchronized(lock) {
            speechUsers = maxOf(0, speechUsers - 1)
            applyLocked()
            updatePollLocked()
        }
    }

    /**
     * Exa's own voice session enters or leaves call audio. Setting this before
     * [AudioManager.setMode] keeps the session from looking like an incoming
     * call to [isExternalCallActive].
     */
    fun setOwnCall(context: Context, active: Boolean) {
        synchronized(lock) {
            if (active) remember(context)
            ownCall = active
            applyLocked()
            updatePollLocked()
        }
    }

    /** Re-reads the phone's audio mode and updates the speaker route. */
    fun refresh(context: Context) {
        synchronized(lock) {
            remember(context)
            applyLocked()
            updatePollLocked()
        }
    }

    /** Waits briefly for a chosen Bluetooth mic to connect. Not on the main thread. */
    fun awaitRoute(context: Context) {
        if (Build.VERSION.SDK_INT < 31) return
        val audio = context.getSystemService(AudioManager::class.java) ?: return
        val target = Microphones.communicationDevice(context, false) ?: return
        val until = SystemClock.elapsedRealtime() + 2_000
        while (SystemClock.elapsedRealtime() < until) {
            if (runCatching { audio.communicationDevice?.id }.getOrNull() == target.id) return
            Thread.sleep(50)
        }
    }

    /** True for a phone/VoIP call that is not Exa's own voice session. */
    fun isExternalCallActive(context: Context): Boolean = synchronized(lock) {
        remember(context)
        isExternalCallLocked()
    }

    private fun remember(context: Context) {
        app = context.applicationContext
    }

    private fun isExternalCallLocked(): Boolean {
        val audio = app?.getSystemService(AudioManager::class.java) ?: return false
        val mode = try {
            audio.mode
        } catch (_: Exception) {
            AudioManager.MODE_NORMAL
        }
        return mode == AudioManager.MODE_IN_CALL ||
            (mode == AudioManager.MODE_IN_COMMUNICATION && !ownCall)
    }

    private fun applyLocked() {
        val audio = app?.getSystemService(AudioManager::class.java) ?: return
        val externalCall = isExternalCallLocked()
        val wanted = (captureUsers > 0 || speechUsers > 0 || ownCall) && !externalCall
        if (wanted) {
            if (Build.VERSION.SDK_INT >= 31) {
                val target = app?.let { Microphones.communicationDevice(it, ownCall) }
                if (target == null) {
                    releaseLocked(audio)
                    return
                }
                val current = try {
                    audio.communicationDevice
                } catch (_: Exception) {
                    null
                }
                val now = SystemClock.elapsedRealtime()
                if (applied && target.id == requestedId) {
                    if (current?.id == target.id) return
                    if (target.type != AudioDeviceInfo.TYPE_BUILTIN_SPEAKER &&
                        now - requestedAt < RETRY_MS
                    ) {
                        return
                    }
                }
                requestedId = target.id
                requestedAt = now
                applied = try {
                    audio.setCommunicationDevice(target)
                } catch (e: Exception) {
                    Log.w(TAG, "Could not select the audio device", e)
                    false
                }
            } else {
                try {
                    @Suppress("DEPRECATION")
                    if (!applied) {
                        legacyPrevious = audio.isSpeakerphoneOn
                    }
                    legacyHeldForCall = false
                    if (!audio.isSpeakerphoneOn) audio.isSpeakerphoneOn = true
                    applied = true
                } catch (e: Exception) {
                    Log.w(TAG, "Could not select the loudspeaker", e)
                    applied = false
                }
            }
            return
        }
        if (externalCall) {
            // API 31+ tracks requests per app, so withdrawing ours cannot
            // change the call app's routing. The legacy flag is global: put
            // the pre-request value back once and then leave the call UI to
            // choose its own speaker setting for the rest of the call.
            if (applied && Build.VERSION.SDK_INT >= 31) {
                try {
                    audio.clearCommunicationDevice()
                } catch (e: Exception) {
                    Log.w(TAG, "Could not release the loudspeaker for a call", e)
                }
                applied = false
            } else if (applied && !legacyHeldForCall) {
                try {
                    @Suppress("DEPRECATION")
                    audio.isSpeakerphoneOn = legacyPrevious
                } catch (e: Exception) {
                    Log.w(TAG, "Could not restore the call audio route", e)
                }
                legacyHeldForCall = true
            }
            return
        }
        releaseLocked(audio)
    }

    private fun releaseLocked(audio: AudioManager) {
        if (!applied) return
        try {
            if (Build.VERSION.SDK_INT >= 31) {
                audio.clearCommunicationDevice()
            } else {
                @Suppress("DEPRECATION")
                audio.isSpeakerphoneOn = legacyPrevious
            }
        } catch (e: Exception) {
            Log.w(TAG, "Could not release the loudspeaker", e)
        }
        applied = false
        legacyHeldForCall = false
    }

    private fun updatePollLocked() {
        // VoiceAudio's capture loop calls refresh every block. System
        // recognisers have no such loop, and legacy Android may need to clear
        // a speakerflag that was left on while an actual call owned audio.
        val need = speechUsers > 0 || ownCall || (applied && captureUsers == 0)
        if (need && !polling) {
            polling = true
            main.postDelayed(poll, POLL_MS)
        } else if (!need && polling) {
            polling = false
            main.removeCallbacks(poll)
        }
    }
}
