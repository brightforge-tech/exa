package com.brightforge.exa.voice

import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build

/**
 * Which microphone feeds Exa: "Hey Exa", conversations, dictation,
 * conversation recording and wake-phrase training all read this one choice.
 *
 * A choice is stored as a kind, plus the device's name for anything that can
 * be unplugged ("bluetooth|Galaxy Buds"). Device ids and addresses change on
 * every connection, so they are looked up each time. While a chosen device is
 * away Exa uses the speakerphone mic, and goes back when it returns.
 */
object Microphones {
    const val KEY_CHOICE = "microphone_choice"

    /** The policy's speakerphone path: hears across a room. The default. */
    const val SPEAKER = "speaker"
    /** The mic at the bottom of the phone, used in handheld calls. */
    const val PHONE = "phone"
    private const val BLUETOOTH = "bluetooth"
    private const val WIRED = "wired"
    private const val USB = "usb"

    private fun manager(context: Context): AudioManager? =
        context.getSystemService(AudioManager::class.java)

    fun choice(context: Context): String =
        WakeWordService.prefs(context).getString(KEY_CHOICE, null) ?: SPEAKER

    fun choose(context: Context, id: String) {
        WakeWordService.prefs(context).edit().putString(KEY_CHOICE, id).commit()
    }

    private fun kind(device: AudioDeviceInfo): String? = when (device.type) {
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO, AudioDeviceInfo.TYPE_BLE_HEADSET -> BLUETOOTH
        AudioDeviceInfo.TYPE_WIRED_HEADSET -> WIRED
        AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_USB_DEVICE -> USB
        else -> null
    }

    private fun idOf(device: AudioDeviceInfo): String? =
        kind(device)?.let { if (it == WIRED) it else "$it|${device.productName}" }

    private fun inputs(context: Context): List<AudioDeviceInfo> = try {
        manager(context)?.getDevices(AudioManager.GET_DEVICES_INPUTS)?.toList().orEmpty()
    } catch (_: Exception) {
        emptyList()
    }

    private fun communication(context: Context): List<AudioDeviceInfo> = try {
        if (Build.VERSION.SDK_INT >= 31) {
            manager(context)?.availableCommunicationDevices.orEmpty()
        } else {
            emptyList()
        }
    } catch (_: Exception) {
        emptyList()
    }

    /** Connected headsets and watches. Bluetooth needs Android 12's routing. */
    private fun external(context: Context): List<AudioDeviceInfo> {
        val call = communication(context).filter { kind(it) == BLUETOOTH }
        val plugged = inputs(context).filter { kind(it) == WIRED || kind(it) == USB }
        return (call + plugged).distinctBy { idOf(it) }
    }

    /**
     * The device to request for call-style audio (API 31+), which carries both
     * directions: a Bluetooth mic only opens together with its earpiece. Null
     * when the choice needs no request, or for a mic with no speaker the
     * loudspeaker.
     */
    fun communicationDevice(context: Context, speaking: Boolean): AudioDeviceInfo? {
        val devices = communication(context)
        val speaker = devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
        val id = choice(context)
        // The phone mic needs no route of its own, but Exa's voice must still
        // come from the loudspeaker rather than the earpiece.
        if (id == PHONE) return if (speaking) speaker else null
        if (id == SPEAKER) return speaker
        return devices.firstOrNull { idOf(it) == id } ?: speaker
    }

    /** The input to pin a recording to; null lets the audio policy choose. */
    fun preferredInput(context: Context): AudioDeviceInfo? {
        val id = choice(context)
        if (id == SPEAKER) return null
        val inputs = inputs(context)
        if (id == PHONE) {
            val builtIn = inputs.filter { it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC }
            return builtIn.firstOrNull { address(it) == "bottom" } ?: builtIn.firstOrNull()
        }
        return inputs.firstOrNull { idOf(it) == id }
    }

    private fun address(device: AudioDeviceInfo): String =
        if (Build.VERSION.SDK_INT >= 28) device.address else ""

    private fun label(id: String): String {
        val name = id.substringAfter('|', "")
        return when (id.substringBefore('|')) {
            PHONE -> "Phone mic"
            SPEAKER -> "Speaker mic"
            WIRED -> "Wired headset"
            USB -> name.ifBlank { "USB microphone" }
            else -> name.ifBlank { "Bluetooth headset" }
        }
    }

    private fun describe(device: AudioDeviceInfo): String =
        if (device.type == AudioDeviceInfo.TYPE_BUILTIN_MIC) {
            when (address(device)) {
                "bottom" -> "the phone's bottom mic"
                "back" -> "the phone's back mic"
                else -> "the phone's mic"
            }
        } else {
            label(idOf(device) ?: BLUETOOTH)
        }

    /** What the settings screen shows. */
    fun describeAll(context: Context): Map<String, Any?> {
        val chosen = choice(context)
        val connected = listOf(SPEAKER, PHONE) + external(context).mapNotNull { idOf(it) }
        // A chosen headset stays listed while it is away.
        val ids = if (chosen in connected) connected else connected + chosen
        return mapOf(
            "choice" to chosen,
            "active" to VoiceAudio.routedInput?.let { describe(it) },
            "options" to ids.map {
                mapOf(
                    "id" to it,
                    "kind" to it.substringBefore('|'),
                    "label" to label(it),
                    "connected" to (it in connected),
                )
            },
        )
    }
}
