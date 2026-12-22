import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../../data/models/approval.dart';
import '../../data/models/inbound_media.dart';
import '../../data/models/recording.dart';
import '../../data/repositories/approval_repository.dart';
import '../../data/repositories/inbound_media_repository.dart';
import '../../data/repositories/recording_repository.dart';
import '../../data/repositories/settings_repository.dart';
import '../../features/transcribe/transcript_analysis.dart';
import '../transcription/audio_transcriber.dart';
import 'recording_actions.dart';

/// Raised by a task extractor when no AI backend can run here yet - no API
/// key, or an on-device provider in a background isolate. The recording stays
/// queued for a later pass instead of being marked failed.
class RecordingTaskExtractionUnavailable implements Exception {
  const RecordingTaskExtractionUnavailable();
}

/// Extracts task candidates from one saved recording on a best-effort basis.
///
/// Returns null when the model reply could not be read as JSON, an empty list
/// when nobody committed to anything, and throws
/// [RecordingTaskExtractionUnavailable] when no backend is configured yet.
typedef RecordingTaskExtractor =
    Future<List<ExtractedTask>?> Function(Recording recording);

/// Counts from one automatic transcription/task-proposal pass.
class RecordingFollowupSummary {
  const RecordingFollowupSummary({
    this.transcribed = 0,
    this.taskProposals = 0,
    this.failures = 0,
  });

  final int transcribed;
  final int taskProposals;
  final int failures;

  bool get hasChanges => transcribed > 0 || taskProposals > 0;

  String get summary {
    final parts = <String>[
      if (transcribed > 0)
        'Transcribed $transcribed recording${transcribed == 1 ? '' : 's'}',
      if (taskProposals > 0)
        'proposed $taskProposals task${taskProposals == 1 ? '' : 's'} '
            'for approval',
    ];
    return parts.isEmpty ? '' : '${parts.join('; ')}.';
  }
}

/// Finishes the recordings pipeline after capture/import:
///
/// 1. Transcribes saved recordings automatically with the on-device Parakeet
///    first and the configured local server as fallback.
/// 2. Sends finished transcripts to the configured AI provider for task
///    extraction and queues one **pending** approval per candidate.
///
/// It never creates a task itself. Tasks only appear after the user approves
/// the proposal in Approvals. Each recording is attempted once per stage, so
/// a failure does not spin in every background tick; manual Transcribe and
/// Pull out tasks remain the retry paths. Gated on the recording opt-in.
class RecordingFollowupService {
  RecordingFollowupService({
    required this.recordings,
    required this.transcriber,
    required this.approvals,
    required this.settings,
    required this.extractTasks,
    this.media,
    this.onProposals,
    this.maxPerPass = 3,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final RecordingRepository recordings;
  final AudioTranscriber transcriber;
  final ApprovalRepository approvals;
  final SettingsRepository settings;
  final RecordingTaskExtractor extractTasks;
  final InboundMediaRepository? media;

  /// Told about the new task proposals from one recording.
  final Future<void> Function(Recording recording, List<Approval> proposed)?
  onProposals;

  /// Bound on each stage per pass, so startup/resume stays responsive and the
  /// remainder drains on the next sync or background tick.
  final int maxPerPass;

  final DateTime Function() _clock;

  static const _uuid = Uuid();

  Future<RecordingFollowupSummary> sync() async {
    if (!await settings.recordingsEnabled()) {
      return const RecordingFollowupSummary();
    }
    final transcribed = await _transcribeBatch();
    final proposals = await _extractBatch();
    return RecordingFollowupSummary(
      transcribed: transcribed.$1,
      failures: transcribed.$2 + proposals.$2,
      taskProposals: proposals.$1,
    );
  }

  Future<(int, int)> _transcribeBatch() async {
    var transcribed = 0;
    var failures = 0;
    final pending = await recordings.recordingsAwaitingTranscription(
      limit: maxPerPass,
    );
    if (pending.isEmpty) return (0, 0);
    final bool configured;
    try {
      configured = await transcriber.isConfigured;
    } catch (_) {
      return (0, 0);
    }
    if (!configured) return (0, 0);

    for (final recording in pending) {
      try {
        // The app and the background service can both be draining the queue.
        final current = await recordings.get(recording.id);
        if (current?.transcriptStatus != Recording.statusNone) continue;
        final updated = await RecordingActions.transcribe(
          recording: recording,
          transcriber: transcriber,
          recordings: recordings,
        );
        if (updated.hasTranscript) {
          transcribed++;
          await _mirrorToVoiceNoteMedia(updated);
        } else if (updated.transcriptStatus == Recording.statusFailed ||
            updated.transcriptStatus == Recording.statusUnsupported) {
          failures++;
        }
      } catch (_) {
        failures++;
        try {
          await recordings.recordTranscription(
            recording.id,
            status: Recording.statusFailed,
            error:
                'Automatic transcription could not finish. Tap Transcribe '
                'to try again.',
          );
        } catch (_) {}
      }
    }
    return (transcribed, failures);
  }

  /// When an imported chat voice note was transcribed here before the chat
  /// media pass saw it, write the words back so that pass does not pay for
  /// the same audio again and the chat bubble gets the transcript too.
  Future<void> _mirrorToVoiceNoteMedia(Recording recording) async {
    final mediaRepository = media;
    final ref = recording.originRef;
    final text = recording.transcriptText?.trim();
    if (mediaRepository == null ||
        ref == null ||
        !ref.startsWith('voice_note:') ||
        text == null ||
        text.isEmpty) {
      return;
    }
    try {
      final id = ref.substring('voice_note:'.length);
      final row = await mediaRepository.get(id);
      if (row == null || row.isTranscribed) return;
      await mediaRepository.recordTranscription(
        id,
        text: text,
        status: InboundMedia.statusDone,
      );
    } catch (_) {
      // The recording row already has its words; mirroring is best effort.
    }
  }

  Future<(int, int)> _extractBatch() async {
    var proposed = 0;
    var failures = 0;
    final pending = await recordings.recordingsAwaitingTaskExtraction(
      limit: maxPerPass,
    );
    for (final recording in pending) {
      try {
        final current = await recordings.get(recording.id);
        if (current?.taskStatus != Recording.taskNone) continue;
        final tasks = await extractTasks(recording);
        if (tasks == null) {
          failures++;
          await recordings.markTaskExtraction(
            recording.id,
            status: Recording.taskFailed,
            error:
                'Could not read the AI reply as tasks. Tap Pull out tasks '
                'to try again.',
          );
          continue;
        }
        if (tasks.isEmpty) {
          await recordings.markTaskExtraction(
            recording.id,
            status: Recording.taskEmpty,
          );
          continue;
        }
        final now = _clock();
        final fresh = <Approval>[];
        for (final task in tasks) {
          final approval = _buildApproval(recording, task, now);
          if (await approvals.propose(approval)) fresh.add(approval);
        }
        proposed += fresh.length;
        await recordings.markTaskExtraction(
          recording.id,
          status: Recording.taskDone,
        );
        if (fresh.isNotEmpty) {
          try {
            await onProposals?.call(recording, fresh);
          } catch (_) {
            // The proposals are queued either way.
          }
        }
      } on RecordingTaskExtractionUnavailable {
        // No backend configured yet (or on-device unavailable in the
        // background isolate): keep queued, quietly try again next pass.
      } catch (_) {
        failures++;
        try {
          await recordings.markTaskExtraction(
            recording.id,
            status: Recording.taskFailed,
            error:
                'Could not propose tasks automatically. Tap Pull out tasks '
                'to try again.',
          );
        } catch (_) {}
      }
    }
    return (proposed, failures);
  }

  Approval _buildApproval(
    Recording recording,
    ExtractedTask task,
    DateTime now,
  ) {
    final description = task.describeFrom(recording.displayTitle);
    final heardIn = recording.displayTitle == recording.sourceLabel
        ? 'a ${recording.sourceLabel.toLowerCase()}'
        : recording.displayTitle;
    return Approval(
      id: _uuid.v4(),
      title: task.title,
      reason:
          'Heard in $heardIn, '
          '${DateFormat('MMM d, HH:mm').format(recording.startedAt)}',
      source: Approval.sourceRecording,
      signalKind: Approval.recordingTaskKind,
      actions: [
        ProposedAction(
          tool: 'create_task',
          label: 'Create task',
          input: {
            'title': task.title,
            'description': ?description,
            'due_at': ?task.dueAt?.toIso8601String(),
            'priority': task.priority,
          },
        ),
      ],
      refs: {
        'recordings': [recording.id],
      },
      externalContent: true,
      dedupeKey: _dedupeKey(recording.id, task.title),
      createdAt: now,
      expiresAt: now.add(const Duration(days: 7)),
    );
  }

  /// Stable across extraction reruns so re-transcribing a recording cannot
  /// ask the same task question twice, even after it was dismissed/approved.
  static String _dedupeKey(String recordingId, String title) {
    final normalized = title.trim().toLowerCase().replaceAll(
      RegExp(r'\s+'),
      ' ',
    );
    var hash = 0x811c9dc5;
    for (final unit in '$recordingId|$normalized'.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return 'recording_task:$recordingId:${hash.toRadixString(16)}';
  }
}
