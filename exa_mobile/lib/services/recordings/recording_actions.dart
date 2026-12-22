import '../../data/models/recording.dart';
import '../../data/models/transcript.dart';
import '../../data/repositories/recording_repository.dart';
import '../../data/repositories/transcript_repository.dart';
import '../../features/transcribe/transcript_analysis.dart';
import '../calendar/calendar_sync_service.dart';
import '../transcription/audio_transcriber.dart';
import '../../data/repositories/task_repository.dart';

/// User-initiated actions on a saved recording: transcribe audio, open or
/// create its editable transcript, and create reviewed tasks from it.
class RecordingActions {
  RecordingActions._();

  /// Transcribes [recording] using the supplied transcriber (on-device
  /// Parakeet or a configured local endpoint) and stores the outcome on the
  /// recording row. An unavailable recognizer is recorded as a retryable
  /// failure with a clear explanation so the user can configure
  /// Settings > AI provider and try again.
  static Future<Recording> transcribe({
    required Recording recording,
    required AudioTranscriber transcriber,
    required RecordingRepository recordings,
  }) async {
    final result = await transcriber.transcribeFile(
      recording.audioPath,
      mimeType: recording.mimeType,
    );
    final String status;
    String? text;
    String? error;
    switch (result.status) {
      case TranscriptionStatus.done:
        if (result.hasText) {
          status = Recording.statusDone;
          text = result.text!.trim();
        } else {
          status = Recording.statusEmpty;
          error = result.detail ?? 'No speech was found in this recording.';
        }
      case TranscriptionStatus.empty:
        status = Recording.statusEmpty;
        error = result.detail ?? 'No speech was found in this recording.';
      case TranscriptionStatus.unsupported:
        status = Recording.statusUnsupported;
        error =
            result.detail ??
            'This audio file cannot be transcribed on this device.';
      case TranscriptionStatus.unavailable:
        status = Recording.statusFailed;
        error =
            result.detail ??
            'No local AI transcription server is set up and the on-device '
                'recognizer is unavailable. Add one in Settings > AI provider.';
      case TranscriptionStatus.failed:
        status = Recording.statusFailed;
        error =
            result.detail ??
            'The transcription service could not finish this recording.';
    }
    await recordings.recordTranscription(
      recording.id,
      text: text,
      status: status,
      error: error,
    );
    return await recordings.get(recording.id) ?? recording;
  }

  /// Opens the recording's editable transcript document, creating it from the
  /// saved transcript text the first time.
  static Future<Transcript> openTranscript({
    required Recording recording,
    required RecordingRepository recordings,
    required TranscriptRepository transcripts,
  }) async {
    final linkedId = recording.transcriptId;
    if (linkedId != null) {
      final existing = await transcripts.get(linkedId);
      if (existing != null) return existing;
    }
    final text = recording.transcriptText?.trim() ?? '';
    if (text.isEmpty) {
      throw StateError('This recording has no transcript yet.');
    }
    final created = await transcripts.create(
      title: recording.displayTitle,
      content: text,
    );
    await recordings.linkTranscript(recording.id, created.id);
    return created;
  }

  /// Creates approved task candidates through the same repository/calendar
  /// pipeline the Transcribe editor uses.
  static Future<int> createTasks({
    required Recording recording,
    required List<ExtractedTask> approved,
    required TaskRepository tasks,
    required CalendarSyncService calendarSync,
  }) async {
    final source = recording.displayTitle;
    var created = 0;
    for (final candidate in approved) {
      final task = await tasks.create(
        title: candidate.title,
        description: candidate.describeFrom(source),
        priority: candidate.priority,
        dueAt: candidate.dueAt,
        // The model proposed these, the user only approved them - same
        // provenance the agent's own create_task tool records.
        createdBy: 'agent',
      );
      await calendarSync.syncTaskIfEnabled(task);
      created++;
    }
    return created;
  }
}
