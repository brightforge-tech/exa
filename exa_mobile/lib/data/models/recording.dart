/// One saved audio recording: a conversation or call captured by Exa's
/// opt-in microphone listener, or a voice note copied out of a captured chat.
///
/// The audio is a local WAV/chat sidecar file (`audio_path`). Transcription is
/// automatic when recording is enabled and a recognizer is available; the
/// manual Transcribe action remains as a retry path. When a transcript is
/// present, task extraction runs automatically and proposes approvals the user
/// can approve or dismiss - it never adds tasks on its own.
class Recording {
  const Recording({
    required this.id,
    required this.source,
    this.title,
    this.contact,
    required this.audioPath,
    this.mimeType,
    required this.durationMs,
    required this.sizeBytes,
    required this.startedAt,
    required this.endedAt,
    this.transcriptText,
    this.transcriptStatus = statusNone,
    this.transcriptError,
    this.transcriptId,
    this.taskStatus = taskNone,
    this.taskError,
    this.originRef,
    this.notifiedAt,
    this.seenAt,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;

  /// [sourceConversation], [sourceCall], or [sourceVoiceNote].
  final String source;
  final String? title;
  final String? contact;

  /// Absolute path of the audio file kept by Exa.
  final String audioPath;
  final String? mimeType;
  final int durationMs;
  final int sizeBytes;
  final DateTime startedAt;
  final DateTime endedAt;

  final String? transcriptText;

  /// One of the [status*] constants below.
  final String transcriptStatus;

  /// Display-safe explanation for a non-done transcription state.
  final String? transcriptError;

  /// Optional link to the editable `transcripts` document created from this
  /// recording.
  final String? transcriptId;

  /// Automatic task extraction state: one of the [task*] constants below.
  final String taskStatus;

  /// Display-safe explanation when automatic task extraction failed.
  final String? taskError;

  /// Idempotency key for imported voice notes (`voice_note:<media id>`);
  /// unique when non-null.
  final String? originRef;

  /// When the user was alerted about this recording. Native recordings are
  /// already notified when captured; voice-note alerts are sent by Dart.
  final DateTime? notifiedAt;

  /// When the user opened the recording. Null means unseen.
  final DateTime? seenAt;

  final DateTime createdAt;
  final DateTime updatedAt;

  static const sourceConversation = 'conversation';
  static const sourceCall = 'call';
  static const sourceVoiceNote = 'voice_note';

  static const sources = [sourceConversation, sourceCall, sourceVoiceNote];

  static const statusNone = 'none';
  static const statusDone = 'done';
  static const statusEmpty = 'empty';
  static const statusFailed = 'failed';
  static const statusUnsupported = 'unsupported';

  static const statuses = [
    statusNone,
    statusDone,
    statusEmpty,
    statusFailed,
    statusUnsupported,
  ];

  static const taskNone = 'none';
  static const taskDone = 'done';
  static const taskEmpty = 'empty';
  static const taskFailed = 'failed';

  static const taskStatuses = [taskNone, taskDone, taskEmpty, taskFailed];

  bool get isVoiceNote => source == sourceVoiceNote;
  bool get isCall => source == sourceCall;
  bool get isConversation => source == sourceConversation;

  bool get isUnseen => seenAt == null;

  /// Whether usable transcribed words are present.
  bool get hasTranscript =>
      transcriptStatus == statusDone &&
      transcriptText != null &&
      transcriptText!.trim().isNotEmpty;

  String get sourceLabel => switch (source) {
    sourceCall => 'Call',
    sourceVoiceNote => 'Voice note',
    _ => 'Conversation',
  };

  /// The title to show everywhere: the stored title, or a sensible default
  /// derived from the source and contact for older/imported rows.
  String get displayTitle {
    final stored = title?.trim();
    if (stored != null && stored.isNotEmpty) return stored;
    return defaultTitle(source: source, contact: contact, startedAt: startedAt);
  }

  static String defaultTitle({
    required String source,
    String? contact,
    DateTime? startedAt,
  }) {
    final who = contact?.trim();
    switch (source) {
      case sourceCall:
        return who == null || who.isEmpty ? 'Call' : 'Call with $who';
      case sourceVoiceNote:
        return who == null || who.isEmpty
            ? 'Voice note'
            : 'Voice note from $who';
      default:
        return 'Conversation';
    }
  }

  Map<String, Object?> toRow() => {
    'id': id,
    'source': source,
    'title': title,
    'contact': contact,
    'audio_path': audioPath,
    'mime_type': mimeType,
    'duration_ms': durationMs,
    'size_bytes': sizeBytes,
    'started_at': startedAt.toIso8601String(),
    'ended_at': endedAt.toIso8601String(),
    'transcript_text': transcriptText,
    'transcript_status': transcriptStatus,
    'transcript_error': transcriptError,
    'transcript_id': transcriptId,
    'task_status': taskStatus,
    'task_error': taskError,
    'origin_ref': originRef,
    'notified_at': notifiedAt?.toIso8601String(),
    'seen_at': seenAt?.toIso8601String(),
    'created_at': createdAt.toIso8601String(),
    'updated_at': updatedAt.toIso8601String(),
  };

  factory Recording.fromRow(Map<String, Object?> row) {
    DateTime requiredDate(String key) =>
        DateTime.tryParse(row[key] as String? ?? '') ?? DateTime.now();
    DateTime? optionalDate(String key) {
      final raw = row[key] as String?;
      if (raw == null || raw.isEmpty) return null;
      return DateTime.tryParse(raw);
    }

    return Recording(
      id: row['id'] as String,
      source: row['source'] as String? ?? sourceConversation,
      title: row['title'] as String?,
      contact: row['contact'] as String?,
      audioPath: row['audio_path'] as String,
      mimeType: row['mime_type'] as String?,
      durationMs: (row['duration_ms'] as num?)?.toInt() ?? 0,
      sizeBytes: (row['size_bytes'] as num?)?.toInt() ?? 0,
      startedAt: requiredDate('started_at'),
      endedAt: requiredDate('ended_at'),
      transcriptText: row['transcript_text'] as String?,
      transcriptStatus: row['transcript_status'] as String? ?? statusNone,
      transcriptError: row['transcript_error'] as String?,
      transcriptId: row['transcript_id'] as String?,
      taskStatus: row['task_status'] as String? ?? taskNone,
      taskError: row['task_error'] as String?,
      originRef: row['origin_ref'] as String?,
      notifiedAt: optionalDate('notified_at'),
      seenAt: optionalDate('seen_at'),
      createdAt: requiredDate('created_at'),
      updatedAt: requiredDate('updated_at'),
    );
  }
}
