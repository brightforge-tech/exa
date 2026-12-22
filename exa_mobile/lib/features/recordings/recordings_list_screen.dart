import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../data/models/recording.dart';
import '../../shared/providers.dart';
import '../../shared/theme/exa_theme.dart';
import '../../shared/widgets/exa_empty_state.dart';
import '../assistant/today_panel.dart';
import '../settings/pending_approvals_screen.dart';
import '../transcribe/transcripts_list_screen.dart';

/// Everything Exa turned from speech into words: what it recorded
/// (conversations, calls, voice notes), and what the user dictated.
///
/// Opening the list opportunistically drains the native spool so a segment
/// that finished while Exa was already open shows up without waiting for an
/// app resume or a background job.
class RecordingsListScreen extends ConsumerStatefulWidget {
  const RecordingsListScreen({super.key, this.showDictated = false});

  /// Open on the Dictated tab.
  final bool showDictated;

  @override
  ConsumerState<RecordingsListScreen> createState() =>
      _RecordingsListScreenState();
}

class _RecordingsListScreenState extends ConsumerState<RecordingsListScreen> {
  Timer? _refresh;

  @override
  void initState() {
    super.initState();
    // Recordings are transcribed by a background engine that cannot tell
    // this one when a row changed.
    _refresh = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted) ref.invalidate(recordingsProvider);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  Future<void> _sync() async {
    try {
      await ref.read(recordingIngestServiceProvider).sync();
      await ref.read(recordingFollowupServiceProvider).sync();
    } catch (_) {
      // The list still shows whatever is already saved.
    }
    if (!mounted) return;
    ref.invalidate(recordingsProvider);
    ref.invalidate(recordingsUnseenCountProvider);
    ref.invalidate(todayDashboardProvider);
    ref.invalidate(waitingApprovalsProvider);
    ref.invalidate(pendingApprovalCountProvider);
  }

  Future<void> _delete(Recording recording) async {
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
    if (confirmed != true) return;
    await ref.read(recordingIngestServiceProvider).deleteRecording(recording);
    ref.invalidate(recordingsProvider);
    ref.invalidate(recordingsUnseenCountProvider);
  }

  Future<void> _deleteWordless(List<Recording> wordless) async {
    final count = wordless.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Delete $count recording${count == 1 ? '' : 's'}?'),
        content: const Text(
          'Exa found no words in them. Their audio files are removed from '
          'this phone.',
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
    if (confirmed != true) return;
    final service = ref.read(recordingIngestServiceProvider);
    for (final recording in wordless) {
      await service.deleteRecording(recording);
    }
    ref.invalidate(recordingsProvider);
    ref.invalidate(recordingsUnseenCountProvider);
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      initialIndex: widget.showDictated ? 1 : 0,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Recordings'),
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Recorded'),
              Tab(text: 'Dictated'),
            ],
          ),
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: () => context.push('/transcribe/new'),
          backgroundColor: ExaColors.accent,
          foregroundColor: Colors.white,
          icon: const Icon(Icons.mic),
          label: const Text('Dictate'),
        ),
        body: TabBarView(children: [_recorded(), const TranscriptsList()]),
      ),
    );
  }

  Widget _recorded() {
    return ref
        .watch(recordingsProvider)
        .when(
          skipLoadingOnReload: true,
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, _) => Center(child: Text('Error: $error')),
          data: (all) {
            // Audio with no words in it is kept until the user says so, but it
            // does not get to bury the recordings that say something.
            final wordless = [
              for (final r in all)
                if (r.transcriptStatus == Recording.statusEmpty) r,
            ];
            final recordings = [
              for (final r in all)
                if (r.transcriptStatus != Recording.statusEmpty) r,
            ];
            if (all.isEmpty) {
              return ExaEmptyState(
                icon: Icons.mic_none,
                title: 'No recordings yet',
                message:
                    'Turn on conversation recording and Exa writes down what '
                    'was said and suggests tasks from it.',
                actionLabel: 'Recording settings',
                onAction: () => context.push('/settings/voice'),
              );
            }
            return RefreshIndicator(
              color: ExaColors.accent,
              backgroundColor: ExaColors.surfaceHigh,
              onRefresh: _sync,
              child: ListView.separated(
                padding: const EdgeInsets.only(bottom: 96),
                physics: const AlwaysScrollableScrollPhysics(),
                itemCount: recordings.length + (wordless.isEmpty ? 0 : 1),
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, index) => index == recordings.length
                    ? ListTile(
                        leading: const Icon(Icons.volume_off_outlined),
                        title: Text(
                          '${wordless.length} recording'
                          '${wordless.length == 1 ? '' : 's'} with no words',
                        ),
                        trailing: TextButton(
                          onPressed: () => _deleteWordless(wordless),
                          child: const Text('Delete'),
                        ),
                      )
                    : _RecordingTile(
                        recording: recordings[index],
                        onDelete: () => _delete(recordings[index]),
                      ),
              ),
            );
          },
        );
  }
}

class _RecordingTile extends StatelessWidget {
  const _RecordingTile({required this.recording, required this.onDelete});

  final Recording recording;
  final VoidCallback onDelete;

  static IconData _iconFor(Recording r) => switch (r.source) {
    Recording.sourceCall => Icons.phone_in_talk_outlined,
    Recording.sourceVoiceNote => Icons.voice_chat_outlined,
    _ => Icons.record_voice_over_outlined,
  };

  static String formatDuration(int ms) {
    if (ms <= 0) return '';
    final total = (ms / 1000).round();
    final minutes = total ~/ 60;
    final seconds = total % 60;
    if (minutes <= 0) return '${seconds}s';
    return '${minutes}m ${seconds}s';
  }

  String get _meta {
    final when = DateFormat('MMM d, HH:mm').format(recording.startedAt);
    final parts = <String>[recording.sourceLabel, when];
    final duration = formatDuration(recording.durationMs);
    if (duration.isNotEmpty) parts.add(duration);
    final contact = recording.contact?.trim();
    if (contact != null && contact.isNotEmpty) parts.add(contact);
    return parts.join(' · ');
  }

  String get _preview {
    if (recording.hasTranscript) {
      return recording.transcriptText!.trim().replaceAll('\n', ' ');
    }
    return switch (recording.transcriptStatus) {
      Recording.statusFailed =>
        recording.transcriptError ??
            'Transcription did not finish. Open to try again.',
      Recording.statusUnsupported =>
        recording.transcriptError ??
            'This audio cannot be transcribed on this device.',
      Recording.statusEmpty =>
        recording.transcriptError ?? 'No speech was found in this recording.',
      _ => 'Transcribing soon',
    };
  }

  @override
  Widget build(BuildContext context) {
    // Without a name of its own, a recording is best known by what was said.
    final saysItself =
        recording.hasTranscript &&
        recording.displayTitle == recording.sourceLabel;
    return ListTile(
      leading: Icon(_iconFor(recording)),
      title: Text(
        saysItself ? _preview : recording.displayTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_meta, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (!saysItself)
            Text(
              _preview,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: recording.hasTranscript
                    ? ExaColors.textSecondary
                    : ExaColors.textTertiary,
              ),
            ),
        ],
      ),
      trailing: recording.isUnseen
          ? Container(
              width: 10,
              height: 10,
              decoration: const BoxDecoration(
                color: ExaColors.accent,
                shape: BoxShape.circle,
              ),
            )
          : null,
      onTap: () => context.push('/recordings/${recording.id}'),
      onLongPress: onDelete,
    );
  }
}
