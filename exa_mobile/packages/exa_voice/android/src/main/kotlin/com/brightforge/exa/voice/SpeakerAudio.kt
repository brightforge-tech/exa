package com.brightforge.exa.voice

import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log

/**
 * Keeps Exa's microphones on the phone's speakerphone audio path.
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

    private val lock = Any()
    private val main = Handler(Looper.getMainLooper())
    private var app: Context? = null
    private var captureUsers = 0
    private var speechUsers = 0
    /** True while Exa's own PCM voice session is speaking in call mode. */
    private var ownCall = false
    /** Whether our communication-device/speakerphone request is applied. */
    private var applied = false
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
                val speaker = try {
                    audio.availableCommunicationDevices.firstOrNull {
                        it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                    }
                } catch (_: Exception) {
                    null
                } ?: return
                val current = try {
                    audio.communicationDevice
                } catch (_: Exception) {
                    null
                }
                if (applied && current?.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER) return
                applied = try {
                    audio.setCommunicationDevice(speaker)
                } catch (e: Exception) {
                    Log.w(TAG, "Could not select the loudspeaker", e)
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
