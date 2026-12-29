import 'dart:async';

import 'package:flutter/services.dart';

/// How a voice session was opened.
class VoiceLaunch {
  const VoiceLaunch({
    required this.mode,
    this.prompt,
    this.speak,
    this.followUpId,
  });

  /// [listen]: the user called Exa (side button, "Hey Exa").
  /// [followUp]: Exa has something to say first ([speak]) and something to
  /// talk through ([prompt]).
  final String mode;
  final String? prompt;
  final String? speak;
  final String? followUpId;

  static const listen = 'listen';
  static const followUp = 'follow_up';

  bool get isFollowUp => mode == followUp;

  static VoiceLaunch? fromMap(Object? raw) {
    if (raw is! Map) return null;
    return VoiceLaunch(
      mode: raw['mode'] as String? ?? listen,
      prompt: raw['prompt'] as String?,
      speak: raw['speak'] as String?,
      followUpId: raw['follow_up_id'] as String?,
    );
  }
}

/// One update from the on-device recogniser: the words of [segment] so
/// far, or its [isFinal] text once the speaker paused. [error] means the
/// recogniser could not start for this session.
class AsrEvent {
  const AsrEvent({
    required this.session,
    this.segment = 0,
    this.text = '',
    this.isFinal = false,
    this.error = false,
  });

  final int session;
  final int segment;
  final String text;
  final bool isFinal;
  final bool error;

  static AsrEvent? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final session = raw['session'];
    if (session is! int) return null;
    return AsrEvent(
      session: session,
      segment: raw['segment'] as int? ?? 0,
      text: raw['text'] as String? ?? '',
      isFinal: raw['final'] == true,
      error: raw['error'] == true,
    );
  }
}

/// Where the assistant role and the wake word stand.
class VoiceStatus {
  const VoiceStatus(this._raw);

  final Map<Object?, Object?> _raw;

  bool _flag(String key) => _raw[key] == true;

  /// False for [unavailable] (off Android or a failed platform call).
  bool get isAvailable => _raw.isNotEmpty;

  bool get isAssistant => _flag('is_assistant');
  bool get wakeEnabled => _flag('wake_enabled');
  bool get wakeConfigured => _flag('wake_configured');
  bool get wakeRunning => _flag('wake_running');
  bool get wakeListening => _flag('wake_listening');
  bool get canFullScreen => _flag('can_full_screen');
  bool get canOpenFromBackground => _flag('can_open_from_background');
  bool get locked => _flag('locked');
  String? get wakeError => _raw['wake_error'] as String?;
  String get wakePhrase => _raw['wake_phrase'] as String? ?? 'Hey Exa';

  /// The spotter keywords stored for [wakePhrase]; null when the service
  /// still uses its built-in "Hey Exa".
  String? get wakeKeywords => _raw['wake_keywords'] as String?;

  /// How often the wake phrase has been heard, and when last.
  int get wakeDetections => (_raw['wake_detections'] as num?)?.toInt() ?? 0;
  DateTime? get wakeLastDetection {
    final ms = (_raw['wake_last_detection'] as num?)?.toInt() ?? 0;
    return ms <= 0 ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// The spotter's threshold: lower hears more readily.
  double get wakeThreshold =>
      (_raw['wake_threshold'] as num?)?.toDouble() ?? 0.15;

  /// Whether opt-in local conversation/call recording is enabled.
  bool get recordingEnabled => _flag('recording_enabled');

  /// Whether the microphone capture loop currently holds an active recorder.
  bool get recordingActive => _flag('recording_active');

  /// Whether the user has ever configured recording natively (used to tell
  /// an intentional native "Stop recording" from a fresh install).
  bool get recordingSet => _flag('recording_set');

  static const unavailable = VoiceStatus({});
}

/// A microphone Exa can listen through. [kind] is speaker, phone, bluetooth,
/// wired or usb; one that is not [connected] is remembered for its return.
class Microphone {
  const Microphone({
    required this.id,
    required this.kind,
    required this.label,
    required this.connected,
  });

  final String id;
  final String kind;
  final String label;
  final bool connected;
}

/// The microphones on offer, the user's [choice], and the one Android is
/// really recording from ([active], null while the microphone is closed).
class Microphones {
  const Microphones({required this.choice, required this.options, this.active});

  final String choice;
  final List<Microphone> options;
  final String? active;

  static Microphones? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final options = raw['options'];
    return Microphones(
      choice: raw['choice'] as String? ?? 'speaker',
      active: raw['active'] as String?,
      options: [
        if (options is List)
          for (final o in options.whereType<Map>())
            Microphone(
              id: o['id'] as String? ?? '',
              kind: o['kind'] as String? ?? '',
              label: o['label'] as String? ?? '',
              connected: o['connected'] == true,
            ),
      ],
    );
  }
}

/// Dart side of `com.brightforge.exa/voice`. Every call is best-effort:
/// off Android (tests, desktop) it reports "unavailable" instead of
/// throwing, because a follow-up that cannot be voiced must never cost the
/// job that raised it.
class ExaVoice {
  const ExaVoice();

  static const _channel = MethodChannel('com.brightforge.exa/voice');

  static final _launches = StreamController<VoiceLaunch>.broadcast();
  static bool _listening = false;

  /// System-recogniser features sharing one native speakerphone route.
  static int _speakerRoutes = 0;

  /// Launches that arrive while a session is already on screen.
  Stream<VoiceLaunch> get launches {
    if (!_listening) {
      _listening = true;
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'launch') {
          final launch = VoiceLaunch.fromMap(call.arguments);
          if (launch != null) _launches.add(launch);
        }
        return null;
      });
    }
    return _launches.stream;
  }

  Future<T?> _call<T>(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<VoiceStatus> status() async {
    final raw = await _call<Map<Object?, Object?>>('status');
    return raw == null ? VoiceStatus.unavailable : VoiceStatus(raw);
  }

  Future<VoiceLaunch?> consumeLaunch() async =>
      VoiceLaunch.fromMap(await _call<Object?>('consumeLaunch'));

  Future<bool> isLocked() async => await _call<bool>('isLocked') ?? false;

  /// Null off Android.
  Future<Microphones?> microphones() async =>
      Microphones.fromMap(await _call<Object?>('microphones'));

  /// Every Exa audio feature follows, including one already listening.
  Future<Microphones?> setMicrophone(String id) async =>
      Microphones.fromMap(await _call<Object?>('setMicrophone', {'id': id}));

  /// Keeps the phone on the chosen microphone's audio route while an app
  /// speech-recognition feature (speech_to_text) is listening. Balanced
  /// calls share one native route request; off Android this is a no-op.
  Future<void> beginSpeakerAudio() async {
    final first = _speakerRoutes == 0;
    _speakerRoutes++;
    if (first) await _call<bool>('beginSpeakerAudio');
  }

  Future<void> endSpeakerAudio() async {
    if (_speakerRoutes <= 0) return;
    _speakerRoutes--;
    if (_speakerRoutes == 0) await _call<void>('endSpeakerAudio');
  }

  Future<bool> hasLocalRecognizer() async =>
      await _call<bool>('hasLocalRecognizer') ?? false;

  /// Whether the bundled streaming recogniser can take the microphone.
  Future<bool> hasNativeAsr() async =>
      await _call<bool>('hasNativeAsr') ?? false;

  /// Whether the bundled speech model can transcribe saved recordings
  /// on this phone.
  Future<bool> hasParakeet() async => await _call<bool>('hasParakeet') ?? false;

  /// Transcribes a saved WAV or compressed voice-note file with the bundled
  /// speech model. Returns `{status, text?, detail?}`; null off Android.
  Future<Map<Object?, Object?>?> transcribeRecordingFile(String path) =>
      _call<Map<Object?, Object?>>('transcribeRecording', {'path': path});

  /// Read the switch, or change it for the next native conversation.
  Future<bool?> localPlaceNames({bool? enabled}) =>
      _call<bool>('localPlaceNames', {'enabled': enabled});

  /// Takes the microphone for a conversation, or joins the one "Hey Exa"
  /// already started. Returns the session id, or 0 when unavailable. Renew
  /// it within a minute or it is released.
  Future<int> beginListening() async => await _call<int>('beginListening') ?? 0;

  /// Practice must never join an existing conversation.
  Future<int> beginPractice() async => await _call<int>('beginPractice') ?? 0;

  Future<void> renewListening(int session) =>
      _call<void>('renewListening', {'session': session});

  Future<void> endListening(int session) =>
      _call<void>('endListening', {'session': session});

  static const _asr = EventChannel('com.brightforge.exa/asr');
  static Stream<AsrEvent>? _transcripts;

  /// What the on-device recogniser hears, for every session.
  Stream<AsrEvent> get transcripts => _transcripts ??= _asr
      .receiveBroadcastStream()
      .map(AsrEvent.fromMap)
      .where((e) => e != null)
      .cast<AsrEvent>()
      .asBroadcastStream();

  Future<void> finishSession() => _call<void>('finishSession');

  Future<bool> openSession({
    String mode = VoiceLaunch.listen,
    String? prompt,
    String? speak,
    String? followUpId,
  }) async =>
      await _call<bool>('openSession', {
        'mode': mode,
        'prompt': prompt,
        'speak': speak,
        'follow_up_id': followUpId,
      }) ??
      false;

  /// Posts a follow-up notification; [ring] also opens the voice session so
  /// Exa says it out loud. Returns how it went out: 'spoken',
  /// 'full_screen', 'notified' - or null off Android.
  Future<String?> postFollowUp({
    required int notificationId,
    required String title,
    required String body,
    required String prompt,
    String? speak,
    String? followUpId,
    bool ring = false,
  }) => _call<String>('postFollowUp', {
    'notification_id': notificationId,
    'title': title,
    'body': body,
    'prompt': prompt,
    'speak': speak,
    'follow_up_id': followUpId,
    'ring': ring,
  });

  Future<void> cancelFollowUp(int notificationId) =>
      _call<void>('cancelFollowUp', {'notification_id': notificationId});

  /// Sets the wake phrase - [keywords] is its spotter form, from
  /// `WakePhrase` - and/or the detection [threshold].
  Future<VoiceStatus> configureWakeWord({
    String? phrase,
    String? keywords,
    double? threshold,
  }) async {
    final raw = await _call<Map<Object?, Object?>>('configureWakeWord', {
      'phrase': phrase,
      'keywords': keywords,
      'threshold': threshold,
    });
    return raw == null ? VoiceStatus.unavailable : VoiceStatus(raw);
  }

  /// Records the user saying the wake phrase once and returns how the wake
  /// model heard it. [keywords] are the lines to check the take against
  /// (the stored ones when null). The wake listener pauses meanwhile.
  Future<WakeTake> learnWakeWord({String? keywords}) async {
    final raw = await _call<Map<Object?, Object?>>('learnWakeWord', {
      'keywords': keywords,
    });
    return WakeTake(raw ?? const {'error': 'Not available on this device.'});
  }

  Future<VoiceStatus> setWakeWordEnabled(bool enabled) async {
    final raw = await _call<Map<Object?, Object?>>('setWakeWordEnabled', {
      'enabled': enabled,
    });
    return raw == null ? VoiceStatus.unavailable : VoiceStatus(raw);
  }

  /// Opt-in conversation/call recording. Enabling starts the same microphone
  /// foreground service the wake phrase uses; disabling finalizes any active
  /// segment and stops the service when the wake phrase is off too.
  Future<VoiceStatus> setRecordingEnabled(bool enabled) async {
    final raw = await _call<Map<Object?, Object?>>('setRecordingEnabled', {
      'enabled': enabled,
    });
    return raw == null ? VoiceStatus.unavailable : VoiceStatus(raw);
  }

  /// Path of the native recording spool file, used by the background isolate
  /// to drain announcements without a platform channel. Null off Android.
  Future<String?> recordingSpoolPath() => _call<String>('recordingSpoolPath');

  Future<void> ensureWakeWord() => _call<void>('ensureWakeWord');
  Future<void> pauseWakeWord() => _call<void>('pauseWakeWord');
  Future<void> resumeWakeWord() => _call<void>('resumeWakeWord');
  Future<void> openAssistantSettings() => _call<void>('openAssistantSettings');
  Future<void> openFullScreenSettings() =>
      _call<void>('openFullScreenSettings');
  Future<void> openOverlaySettings() => _call<void>('openOverlaySettings');
}

/// One take of the wake phrase, as the wake model heard it.
class WakeTake {
  WakeTake(this._raw);

  final Map<Object?, Object?> _raw;

  /// The word pieces heard, as a spotter keyword line; empty when nothing
  /// usable was heard.
  String get tokens => _raw['tokens'] as String? ?? '';

  /// Loudest sample, 0 to 1.
  double get peak => (_raw['peak'] as num?)?.toDouble() ?? 0;

  /// The keyword the current setup fired on for this take, empty if none.
  String get matched => _raw['matched'] as String? ?? '';

  String? get error => _raw['error'] as String?;

  /// It would have woken Exa as things stand.
  bool get woke => matched.startsWith('WAKE');
}
