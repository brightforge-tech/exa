import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../data/models/recording.dart';
import '../../services/recordings/recording_actions.dart';
import '../../shared/providers.dart';
import '../../shared/theme/exa_theme.dart';
import '../assistant/today_panel.dart';
import '../settings/pending_approvals_screen.dart';
import '../tasks/tasks_screen.dart';
import '../transcribe/task_review_sheet.dart';
import '../transcribe/transcript_analysis.dart';

/// One saved recording. Exa transcribes it and proposes task candidates for
/// approval automatically; this screen keeps the manual retry actions, opens
/// an approved transcript in the editable Transcribe editor, and deletes it.
class RecordingDetailScreen extends ConsumerStatefulWidget {
  const RecordingDetailScreen({super.key, required this.recordingId});

  final String recordingId;

  @override
  ConsumerState<RecordingDetailScreen> createState() =>
      _RecordingDetailScreenState();
}

class _RecordingDetailScreenState extends ConsumerState<RecordingDetailScreen> {
  Recording? _recording;
  bool _loading = true;
  bool _busy = false;
  String? _busyAction;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final repository = ref.read(recordingRepositoryProvider);
    var recording = await repository.get(widget.recordingId);
    if (recording == null) {
      // Cold start from a recording notification can race the foreground
      // sync that drains the native spool: run it once and look again.
      try {
        await ref.read(recordingIngestServiceProvider).sync();
      } catch (_) {}
      recording = await repository.get(widget.recordingId);
    }
    if (recording != null && recording.isUnseen) {
      try {
        await repository.markSeen(recording.id);
        ref.invalidate(recordingsProvider);
        ref.invalidate(recordingsUnseenCountProvider);
        recording = await repository.get(widget.recordingId) ?? recording;
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _recording = recording;
      _loading = false;
    });
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _transcribe() async {
    final recording = _recording;
    if (recording == null || _busy) return;
    if (!await File(recording.audioPath).exists()) {
      _snack('The audio file is no longer on this phone.');
      return;
    }
    final transcriber = ref.read(recordingAudioTranscriberProvider);
    if (!await transcriber.isConfigured) {
      _snack(
        'On-device transcription is unavailable here. Add a local AI '
        'transcription server in Settings > AI provider, then try again.',
      );
      return;
    }
    setState(() {
      _busy = true;
      _busyAction = 'transcribe';
    });
    try {
      final updated = await RecordingActions.transcribe(
        recording: recording,
        transcriber: transcriber,
        recordings: ref.read(recordingRepositoryProvider),
      );
      if (!mounted) return;
      setState(() => _recording = updated);
      ref.invalidate(recordingsProvider);
      if (updated.hasTranscript) unawaited(_runFollowupAfterTranscribe());
      _snack(switch (updated.transcriptStatus) {
        Recording.statusDone => 'Transcribed.',
        Recording.statusEmpty =>
          updated.transcriptError ?? 'No speech was found in this recording.',
        Recording.statusUnsupported =>
          updated.transcriptError ?? 'This audio cannot be transcribed.',
        Recording.statusFailed =>
          updated.transcriptError ?? 'Transcription did not finish.',
        _ => 'Transcription finished.',
      });
    } catch (e) {
      _snack('Could not transcribe: $e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyAction = null;
        });
      }
    }
  }

  /// A manual transcription becomes the trigger for the normal automatic
  /// task-extraction pass, so the user does not have to tap Pull out tasks too.
  Future<void> _runFollowupAfterTranscribe() async {
    try {
      await ref.read(recordingFollowupServiceProvider).sync();
    } catch (_) {}
    if (!mounted) return;
    ref.invalidate(recordingsProvider);
    ref.invalidate(todayDashboardProvider);
    ref.invalidate(waitingApprovalsProvider);
    ref.invalidate(pendingApprovalCountProvider);
    final refreshed = await ref
        .read(recordingRepositoryProvider)
        .get(widget.recordingId);
    if (mounted && refreshed != null) setState(() => _recording = refreshed);
  }

  Future<void> _findTasks() async {
    final recording = _recording;
    if (recording == null || _busy) return;
    if (!recording.hasTranscript) {
      _snack('Transcribe this recording first, then pull out tasks.');
      return;
    }
    setState(() {
      _busy = true;
      _busyAction = 'tasks';
    });
    final repository = ref.read(recordingRepositoryProvider);
    Future<void> markExtraction(String status, {String? error}) async {
      await repository.markTaskExtraction(
        recording.id,
        status: status,
        error: error,
      );
      ref.invalidate(recordingsProvider);
      ref.invalidate(todayDashboardProvider);
      final refreshed = await repository.get(recording.id) ?? recording;
      if (mounted) setState(() => _recording = refreshed);
    }

    AiSession? session;
    try {
      session = await openAiSession(ref);
      final found = await extractTasksFromTranscript(
        client: session.client,
        model: session.model,
        apiKey: session.apiKey,
        transcript: recording.transcriptText!,
      );
      if (!mounted) return;
      if (found == null) {
        await markExtraction(
          Recording.taskFailed,
          error:
              'Could not read the AI reply as tasks. Try Pull out tasks again.',
        );
        _snack(
          'Could not read the model\'s reply. Try again, or switch '
          'provider in Settings.',
        );
        return;
      }
      if (found.isEmpty) {
        await markExtraction(Recording.taskEmpty);
        await _supersedeRecordingProposals(recording.id);
        _snack('No action items found in this transcript.');
        return;
      }
      final approved = await showTaskReviewSheet(context, found);
      if (!mounted) return;
      // The manual pass replaces automatic extraction for this transcript,
      // whether the user created some candidates, none, or canceled review.
      if (approved == null || approved.isEmpty) {
        await _supersedeRecordingProposals(recording.id);
        await markExtraction(Recording.taskDone);
        if (approved != null && mounted) _snack('No tasks created.');
        return;
      }
      final created = await RecordingActions.createTasks(
        recording: recording,
        approved: approved,
        tasks: ref.read(taskRepositoryProvider),
        calendarSync: ref.read(calendarSyncServiceProvider),
      );
      await _supersedeRecordingProposals(recording.id);
      await markExtraction(Recording.taskDone);
      ref.invalidate(tasksProvider);
      ref.invalidate(todayDashboardProvider);
      ref.invalidate(recordingsProvider);
      _snack(created == 1 ? 'Task created.' : '$created tasks created.');
    } catch (e) {
      _snack('Could not analyze: $e');
    } finally {
      session?.owned?.dispose();
      if (mounted) {
        setState(() {
          _busy = false;
          _busyAction = null;
        });
      }
    }
  }

  Future<void> _supersedeRecordingProposals(String recordingId) async {
    try {
      await ref
          .read(approvalRepositoryProvider)
          .supersedeRecordingProposals(recordingId);
      ref.invalidate(waitingApprovalsProvider);
      ref.invalidate(pendingApprovalCountProvider);
      ref.invalidate(todayDashboardProvider);
    } catch (_) {
      // Reviewing manually still succeeds even if stale proposals stay.
    }
  }

  Future<void> _openTranscript() async {
    final recording = _recording;
    if (recording == null || _busy) return;
    if (!recording.hasTranscript) {
      _snack('Transcribe this recording first.');
      return;
    }
    setState(() {
      _busy = true;
      _busyAction = 'open';
    });
    try {
      final transcript = await RecordingActions.openTranscript(
        recording: recording,
        recordings: ref.read(recordingRepositoryProvider),
        transcripts: ref.read(transcriptRepositoryProvider),
      );
      ref.invalidate(transcriptsProvider);
      final refreshed =
          await ref.read(recordingRepositoryProvider).get(recording.id) ??
          recording;
      if (!mounted) return;
      setState(() {
        _recording = refreshed;
        _busy = false;
        _busyAction = null;
      });
      await context.push('/transcribe/${transcript.id}');
    } catch (e) {
      _snack('Could not open the transcript: $e');
      if (mounted) {
        setState(() {
          _busy = false;
          _busyAction = null;
        });
      }
    }
  }

  Future<void> _delete() async {
    final recording = _recording;
    if (recording == null || _busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete recording?'),
        content: Text(
          '${recording.displayTitle}\n\nThe audio file is removed from this '
          'phone. A transcript document you already opened stays.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _busyAction = 'delete';
    });
    try {
      await ref.read(recordingIngestServiceProvider).deleteRecording(recording);
      ref.invalidate(recordingsProvider);
      ref.invalidate(recordingsUnseenCountProvider);
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      _snack('Could not delete: $e');
      if (mounted) {
        setState(() {
          _busy = false;
          _busyAction = null;
        });
      }
    }
  }

  static String _formatDuration(int ms) {
    final total = (ms / 1000).round();
    final minutes = total ~/ 60;
    final seconds = total % 60;
    if (minutes <= 0) return '${seconds}s';
    return '${minutes}m ${seconds}s';
  }

  static String _formatSize(int bytes) {
    if (bytes <= 0) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  static IconData _iconFor(Recording r) => switch (r.source) {
    Recording.sourceCall => Icons.phone_in_talk_outlined,
    Recording.sourceVoiceNote => Icons.voice_chat_outlined,
    _ => Icons.record_voice_over_outlined,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final recording = _recording;
    final busyTranscribing = _busy && _busyAction == 'transcribe';
    final busyTasks = _busy && _busyAction == 'tasks';
    final busyOpening = _busy && _busyAction == 'open';

    return Scaffold(
      appBar: AppBar(
        title: Text(
          recording?.displayTitle ?? 'Recording',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : recording == null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.mic_off_outlined,
                      size: 40,
                      color: ExaColors.textTertiary,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Recording not found',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'It may have been deleted, or it is still being '
                      'saved. Pull to refresh the recordings list.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: ExaColors.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 16),
                    FilledButton.tonal(
                      onPressed: () => context.go('/recordings'),
                      child: const Text('Open recordings'),
                    ),
                  ],
                ),
              ),
            )
          : SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _headerCard(recording, theme),
                  if (recording.isCall) ...[
                    const SizedBox(height: 12),
                    _callNotice(theme),
                  ],
                  const SizedBox(height: 20),
                  Text(
                    'Transcript',
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: ExaColors.accent,
                    ),
                  ),
                  const SizedBox(height: 8),
                  _transcriptCard(recording, theme),
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    onPressed: _busy ? null : _transcribe,
                    icon: busyTranscribing
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.graphic_eq),
                    label: Text(
                      recording.hasTranscript
                          ? 'Transcribe again'
                          : 'Transcribe',
                    ),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.tonalIcon(
                    onPressed: _busy || !recording.hasTranscript
                        ? null
                        : _findTasks,
                    icon: busyTasks
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.checklist),
                    label: const Text('Pull out tasks'),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: _busy || !recording.hasTranscript
                        ? null
                        : _openTranscript,
                    icon: busyOpening
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.edit_note),
                    label: const Text('Open in Transcribe'),
                  ),
                  const SizedBox(height: 16),
                  TextButton.icon(
                    onPressed: _busy ? null : _delete,
                    style: TextButton.styleFrom(
                      foregroundColor: ExaColors.error,
                    ),
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('Delete recording'),
                  ),
                ],
              ),
            ),
    );
  }

  Widget _headerCard(Recording recording, ThemeData theme) {
    final when = DateFormat('MMM d, yyyy · HH:mm').format(recording.startedAt);
    final meta = <String>[
      when,
      if (recording.durationMs > 0) _formatDuration(recording.durationMs),
      if (recording.sizeBytes > 0) _formatSize(recording.sizeBytes),
    ];
    final contact = recording.contact?.trim();
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ExaColors.surface,
        borderRadius: BorderRadius.circular(ExaRadii.card),
        border: Border.all(color: ExaColors.outline.withValues(alpha: 0.5)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: ExaColors.accentContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(_iconFor(recording), color: ExaColors.accent),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  recording.sourceLabel,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: ExaColors.accent,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  recording.displayTitle,
                  style: theme.textTheme.titleMedium,
                ),
                if (contact != null && contact.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    contact,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: ExaColors.textSecondary,
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Text(
                  meta.join(' · '),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: ExaColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _callNotice(ThemeData theme) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: ExaColors.warning.withValues(alpha: 0.10),
      borderRadius: BorderRadius.circular(ExaRadii.chip),
      border: Border.all(color: ExaColors.warning.withValues(alpha: 0.35)),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Icon(Icons.info_outline, size: 18, color: ExaColors.warning),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'Android often mutes the other side of a call, so some of it '
            'may be missing here.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: ExaColors.textSecondary,
            ),
          ),
        ),
      ],
    ),
  );

  Widget _transcriptCard(Recording recording, ThemeData theme) {
    final Widget content;
    if (recording.hasTranscript) {
      content = SelectableText(
        recording.transcriptText!.trim(),
        style: theme.textTheme.bodyMedium?.copyWith(height: 1.4),
      );
    } else if (recording.transcriptStatus == Recording.statusFailed) {
      content = Text(
        recording.transcriptError ??
            'Transcription did not finish. Tap Transcribe to try again.',
        style: theme.textTheme.bodyMedium?.copyWith(
          color: ExaColors.warning,
          height: 1.4,
        ),
      );
    } else if (recording.transcriptStatus == Recording.statusUnsupported) {
      content = Text(
        recording.transcriptError ??
            'This audio cannot be transcribed on this device.',
        style: theme.textTheme.bodyMedium?.copyWith(
          color: ExaColors.textSecondary,
          height: 1.4,
        ),
      );
    } else if (recording.transcriptStatus == Recording.statusEmpty) {
      content = Text(
        recording.transcriptError ?? 'No speech was found in this recording.',
        style: theme.textTheme.bodyMedium?.copyWith(
          color: ExaColors.textSecondary,
          height: 1.4,
        ),
      );
    } else {
      content = Text(
        'Exa will transcribe this shortly, or tap Transcribe to do it now.',
        style: theme.textTheme.bodyMedium?.copyWith(
          color: ExaColors.textSecondary,
          height: 1.4,
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ExaColors.surfaceHigh,
        borderRadius: BorderRadius.circular(ExaRadii.card),
      ),
      child: content,
    );
  }
}
