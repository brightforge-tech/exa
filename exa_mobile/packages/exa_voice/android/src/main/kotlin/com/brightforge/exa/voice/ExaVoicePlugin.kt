package com.brightforge.exa.voice

import android.app.Activity
import android.app.role.RoleManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.speech.SpeechRecognizer
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * `com.brightforge.exa/voice`: the assistant role, the "Hey Exa" listener,
 * follow-up notifications, and the voice session's own launch details.
 *
 * A plugin rather than a channel on an activity for the same reason as
 * exa_phone: follow-ups are mostly raised by scheduled jobs, which run in
 * background engines that never see an activity's channels.
 */
class ExaVoicePlugin :
    FlutterPlugin,
    ActivityAware,
    PluginRegistry.NewIntentListener,
    MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "com.brightforge.exa/voice"
        const val ASR_CHANNEL = "com.brightforge.exa/asr"
    }

    private var channel: MethodChannel? = null
    private var transcripts: EventChannel? = null
    private var transcriptSink: ((Map<String, Any>) -> Unit)? = null
    private var pcm: ExaPcmPlayer? = null
    private lateinit var context: Context
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null

    /** The launch the voice session has not read yet. */
    private var pendingLaunch: Map<String, Any?>? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        pcm = ExaPcmPlayer(binding.binaryMessenger, context)
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        // What the on-device recogniser hears, for the engine that listens.
        transcripts = EventChannel(binding.binaryMessenger, ASR_CHANNEL).also {
            it.setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    val sink: (Map<String, Any>) -> Unit = { events.success(it) }
                    transcriptSink = sink
                    VoiceAudio.attach(sink)
                }

                override fun onCancel(arguments: Any?) {
                    transcriptSink?.let { VoiceAudio.detach(it) }
                    transcriptSink = null
                }
            })
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        pcm?.close()
        pcm = null
        transcriptSink?.let { VoiceAudio.detach(it) }
        transcriptSink = null
        transcripts?.setStreamHandler(null)
        transcripts = null
        channel?.setMethodCallHandler(null)
        channel = null
    }

    // ------------------------------------------------------------ activity

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addOnNewIntentListener(this)
        captureLaunch(binding.activity.intent)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        activityBinding?.removeOnNewIntentListener(this)
        activityBinding = null
        activity = null
    }

    override fun onNewIntent(intent: Intent): Boolean {
        if (captureLaunch(intent)) {
            // Pushed as well as stored: a session already on screen has to
            // switch to the new follow-up without waiting to be asked.
            channel?.invokeMethod("launch", pendingLaunch)
        }
        return false
    }

    private fun captureLaunch(intent: Intent?): Boolean {
        if (intent == null) return false
        val isAssist = intent.action == Intent.ACTION_ASSIST ||
            intent.action == Intent.ACTION_VOICE_COMMAND
        val mode = intent.getStringExtra(VoiceLauncher.EXTRA_MODE)
            ?: if (isAssist) VoiceLauncher.MODE_LISTEN else return false
        pendingLaunch = mapOf(
            "mode" to mode,
            "prompt" to intent.getStringExtra(VoiceLauncher.EXTRA_PROMPT),
            "speak" to intent.getStringExtra(VoiceLauncher.EXTRA_SPEAK),
            "follow_up_id" to intent.getStringExtra(VoiceLauncher.EXTRA_FOLLOW_UP_ID),
        )
        return true
    }

    // ------------------------------------------------------------- methods

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "status" -> result.success(status())
                "consumeLaunch" -> {
                    result.success(pendingLaunch)
                    pendingLaunch = null
                }
                "isLocked" -> result.success(VoiceLauncher.isLocked(context))
                "hasLocalRecognizer" -> result.success(
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                        SpeechRecognizer.isOnDeviceRecognitionAvailable(context)
                )
                "hasNativeAsr" -> result.success(VoiceAudio.hasModel(context))
                "hasParakeet" -> result.success(RecordingTranscriber.hasModel(context))
                "transcribeRecording" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrBlank()) {
                        result.error("voice_error", "Missing audio path", null)
                    } else {
                        val main = Handler(Looper.getMainLooper())
                        RecordingTranscriber.transcribe(context, path) { outcome ->
                            main.post { result.success(outcome) }
                        }
                    }
                }
                "localPlaceNames" -> {
                    val prefs = WakeWordService.prefs(context)
                    call.argument<Boolean>("enabled")?.let {
                        prefs.edit().putBoolean(VoiceAudio.LOCAL_PLACES, it).apply()
                    }
                    result.success(prefs.getBoolean(VoiceAudio.LOCAL_PLACES, false))
                }
                "microphones" -> result.success(Microphones.describeAll(context))
                "setMicrophone" -> {
                    call.argument<String>("id")?.let {
                        Microphones.choose(context, it)
                        // An open microphone follows within a second.
                        SpeakerAudio.refresh(context)
                    }
                    result.success(Microphones.describeAll(context))
                }
                "beginSpeakerAudio" -> {
                    SpeakerAudio.acquireSpeechRoute(context)
                    result.success(true)
                }
                "endSpeakerAudio" -> {
                    SpeakerAudio.releaseSpeechRoute()
                    result.success(null)
                }
                "beginListening" -> result.success(VoiceAudio.begin(context))
                "beginPractice" -> result.success(
                    if (VoiceAudio.activeSession == 0) VoiceAudio.begin(context) else 0
                )
                "renewListening" -> {
                    VoiceAudio.renew(call.argument<Int>("session") ?: 0)
                    result.success(null)
                }
                "endListening" -> {
                    VoiceAudio.end(call.argument<Int>("session") ?: 0)
                    result.success(null)
                }
                "finishSession" -> {
                    activity?.finishAndRemoveTask()
                    result.success(null)
                }
                "openSession" -> result.success(
                    VoiceLauncher.open(
                        context,
                        call.argument<String>("mode") ?: VoiceLauncher.MODE_LISTEN,
                        call.argument<String>("prompt"),
                        call.argument<String>("speak"),
                        call.argument<String>("follow_up_id"),
                    ),
                )
                "postFollowUp" -> {
                    val delivered = VoiceLauncher.postFollowUp(
                        context,
                        id = call.argument<Int>("notification_id") ?: 7500,
                        title = call.argument<String>("title") ?: "Exa",
                        body = call.argument<String>("body") ?: "",
                        prompt = call.argument<String>("prompt") ?: "",
                        speak = call.argument<String>("speak"),
                        followUpId = call.argument<String>("follow_up_id"),
                        ring = call.argument<Boolean>("ring") ?: false,
                    )
                    result.success(delivered)
                }
                "cancelFollowUp" -> {
                    VoiceLauncher.cancel(context, call.argument<Int>("notification_id") ?: 0)
                    result.success(null)
                }
                "configureWakeWord" -> {
                    val edit = WakeWordService.prefs(context).edit()
                    call.argument<String>("phrase")?.let {
                        edit.putString(WakeWordService.KEY_PHRASE, it.trim())
                    }
                    call.argument<String>("keywords")?.let {
                        edit.putString(WakeWordService.KEY_KEYWORDS, it)
                    }
                    call.argument<Double>("threshold")?.let {
                        edit.putFloat(WakeWordService.KEY_THRESHOLD, it.toFloat())
                    }
                    // commit, not apply: the service reads these the moment
                    // the reload below reaches it.
                    edit.commit()
                    WakeWordService.send(context, WakeWordService.ACTION_RELOAD)
                    result.success(status())
                }
                "setWakeWordEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    val p = WakeWordService.prefs(context)
                    p.edit()
                        .putBoolean(WakeWordService.KEY_ENABLED, enabled)
                        .apply()
                    val recording = p.getBoolean(WakeWordService.KEY_RECORD_ENABLED, false)
                    val desired = enabled || recording
                    WakeWordService.send(
                        context,
                        when {
                            desired && WakeWordService.isRunning -> WakeWordService.ACTION_RELOAD
                            desired -> WakeWordService.ACTION_START
                            else -> WakeWordService.ACTION_STOP
                        },
                    )
                    result.success(status())
                }
                "setRecordingEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    val p = WakeWordService.prefs(context)
                    // commit, not apply: the service reads these the moment
                    // the start/reload below reaches it.
                    p.edit()
                        .putBoolean(WakeWordService.KEY_RECORD_ENABLED, enabled)
                        .putBoolean(WakeWordService.KEY_RECORD_SET, true)
                        .commit()
                    val wake = p.getBoolean(WakeWordService.KEY_ENABLED, false)
                    val desired = wake || enabled
                    WakeWordService.send(
                        context,
                        when {
                            desired && WakeWordService.isRunning -> WakeWordService.ACTION_RELOAD
                            desired -> WakeWordService.ACTION_START
                            else -> WakeWordService.ACTION_STOP
                        },
                    )
                    result.success(status())
                }
                "recordingSpoolPath" -> result.success(RecordingSpool.path(context))
                "ensureWakeWord" -> {
                    // Called when the app comes to the front: the one moment
                    // Android lets a microphone service start, so a listener
                    // lost to a reboot comes back here.
                    val p = WakeWordService.prefs(context)
                    val wake = p.getBoolean(WakeWordService.KEY_ENABLED, false)
                    val record = p.getBoolean(WakeWordService.KEY_RECORD_ENABLED, false)
                    if ((wake || record) && !WakeWordService.isRunning) {
                        WakeWordService.send(context, WakeWordService.ACTION_START)
                    }
                    result.success(null)
                }
                "learnWakeWord" -> {
                    val prefs = WakeWordService.prefs(context)
                    WakeEnrollment.listen(
                        context,
                        call.argument<String>("keywords")
                            ?: prefs.getString(WakeWordService.KEY_KEYWORDS, null)
                                ?.takeIf { it.isNotBlank() }
                            ?: WakeWordService.DEFAULT_KEYWORDS,
                        prefs.getFloat(
                            WakeWordService.KEY_THRESHOLD,
                            WakeWordService.DEFAULT_THRESHOLD,
                        ),
                    ) { result.success(it) }
                }
                "pauseWakeWord" -> {
                    WakeWordService.send(context, WakeWordService.ACTION_PAUSE)
                    result.success(null)
                }
                "resumeWakeWord" -> {
                    WakeWordService.send(context, WakeWordService.ACTION_RESUME)
                    result.success(null)
                }
                "openAssistantSettings" -> {
                    openSettings(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS)
                    result.success(null)
                }
                "openFullScreenSettings" -> {
                    if (Build.VERSION.SDK_INT >= 34) {
                        openSettings(
                            Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT,
                            Uri.parse("package:${context.packageName}"),
                        )
                    }
                    result.success(null)
                }
                "openOverlaySettings" -> {
                    openSettings(
                        Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                        Uri.parse("package:${context.packageName}"),
                    )
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("voice_error", e.message, null)
        }
    }

    private fun status(): Map<String, Any?> {
        val prefs = WakeWordService.prefs(context)
        return mapOf(
            "is_assistant" to isAssistant(),
            "wake_enabled" to prefs.getBoolean(WakeWordService.KEY_ENABLED, false),
            "wake_configured" to WakeWordService.isConfigured(context),
            "wake_running" to WakeWordService.isRunning,
            "wake_listening" to WakeWordService.isListening,
            "wake_error" to prefs.getString(WakeWordService.KEY_LAST_ERROR, null),
            "wake_phrase" to (prefs.getString(WakeWordService.KEY_PHRASE, null)
                ?: WakeWordService.DEFAULT_PHRASE),
            "wake_keywords" to prefs.getString(WakeWordService.KEY_KEYWORDS, null),
            "wake_detections" to prefs.getInt(WakeWordService.KEY_DETECTIONS, 0),
            "wake_last_detection" to prefs.getLong(WakeWordService.KEY_LAST_DETECTION, 0L),
            "wake_threshold" to prefs.getFloat(
                WakeWordService.KEY_THRESHOLD,
                WakeWordService.DEFAULT_THRESHOLD,
            ).toDouble(),
            "recording_enabled" to prefs.getBoolean(
                WakeWordService.KEY_RECORD_ENABLED,
                false,
            ),
            "recording_active" to VoiceAudio.isRecordingActive,
            "recording_set" to prefs.getBoolean(
                WakeWordService.KEY_RECORD_SET,
                false,
            ),
            "can_full_screen" to VoiceLauncher.canUseFullScreen(context),
            "can_open_from_background" to VoiceLauncher.canStartFromBackground(context),
            "locked" to VoiceLauncher.isLocked(context),
        )
    }

    private fun isAssistant(): Boolean {
        val roles = context.getSystemService(RoleManager::class.java) ?: return false
        return try {
            roles.isRoleAvailable(RoleManager.ROLE_ASSISTANT) &&
                roles.isRoleHeld(RoleManager.ROLE_ASSISTANT)
        } catch (e: Exception) {
            false
        }
    }

    private fun openSettings(action: String, data: Uri? = null) {
        val intent = Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (data != null) intent.data = data
        try {
            (activity ?: context).startActivity(intent)
        } catch (e: Exception) {
            context.startActivity(
                Intent(Settings.ACTION_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        }
    }
}
