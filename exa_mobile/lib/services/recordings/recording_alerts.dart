import '../../data/models/approval.dart';
import '../../data/models/recording.dart';
import '../../data/repositories/approval_repository.dart';
import '../../data/repositories/recording_repository.dart';
import '../notifications/notification_service.dart';

/// The one notification a recording ever causes: Exa found something in it
/// for the user to do. Saving and transcribing are silent, and a recording
/// with nothing to act on just waits in Recordings.
Future<void> sendTaskProposalsAlert({
  required NotificationService notifications,
  required ApprovalRepository approvals,
  required Recording recording,
  required List<Approval> proposed,
}) async {
  if (proposed.isEmpty) return;
  final from = recording.sourceLabel.toLowerCase();
  await notifications.showNow(
    id: RecordingRepository.stableNotificationId(recording.id),
    title: proposed.length == 1
        ? 'A task from your $from'
        : '${proposed.length} tasks from your $from',
    body: proposed.map((a) => a.title).join('\n'),
    route: '/settings/pending',
    channelId: NotificationService.approvalsChannelId,
  );
  // Exa's thinking pass announces proposals nobody was told about.
  await approvals.markNotified([for (final a in proposed) a.id]);
}
