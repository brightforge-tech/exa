import 'package:clock/clock.dart';

import '../../data/models/approval.dart';
import '../../data/repositories/approval_repository.dart';
import '../../data/repositories/brain_signal_repository.dart';
import '../../data/repositories/insight_repository.dart';
import '../../data/repositories/settings_repository.dart';
import '../models/creation_provenance.dart';
import '../security/capability_policy.dart';
import '../services/tool_labels.dart';
import '../tools/tool_registry.dart';
import 'brain_settings.dart';

/// What approving did.
class ApprovalOutcome {
  const ApprovalOutcome({
    required this.ran,
    this.succeeded = 0,
    this.failed = 0,
    this.message,
  });

  /// False when it had already been decided (two taps, two devices).
  final bool ran;
  final int succeeded;
  final int failed;

  /// For the snackbar: what happened, in words.
  final String? message;

  bool get allSucceeded => ran && failed == 0;
}

/// Runs and dismisses approvals, and learns from the dismissals.
///
/// Approving is the user saying yes, so each call runs as an interactive
/// call through `ToolRegistry.execute` - every gate, permission switch,
/// schema check and log entry applies exactly as it would in chat. Nothing
/// here is a shortcut around them.
class ApprovalExecutor {
  ApprovalExecutor({
    required this.registry,
    required this.approvals,
    required this.signals,
    required this.insights,
    required this.settings,
  });

  final ToolRegistry registry;
  final ApprovalRepository approvals;
  final BrainSignalRepository signals;
  final InsightRepository insights;
  final SettingsRepository settings;

  /// Dismissals of one kind of proposal, with nothing of that kind approved,
  /// after which Exa stops proposing it for [muteFor].
  static const muteAfterDismissals = 3;
  static const learnWindow = Duration(days: 14);
  static const muteFor = Duration(days: 14);

  /// Whether the facts [approval] was proposed for still hold. False when
  /// any of them has stopped being true (the overdue task got done).
  Future<bool> stillHolds(Approval approval) async {
    if (approval.signalKeys.isEmpty) return true;
    final resolved = await signals.resolvedPersistentKeys(approval.signalKeys);
    return resolved.isEmpty;
  }

  Future<ApprovalOutcome> approve(String id) async {
    final approval = await approvals.getById(id);
    if (approval == null || !await approvals.claimForRun(id)) {
      return const ApprovalOutcome(
          ran: false, message: 'That was already handled.');
    }
    final provenance = CreationProvenance(
      originType: 'approval',
      sourceRecordId: approval.id,
      authorizationSource: 'user_approval',
      reason: approval.title,
    );
    final results = <Map<String, Object?>>[];
    var succeeded = 0;
    var failed = 0;
    String? firstError;
    for (final action in approval.actions) {
      final label = action.label ?? ToolLabels.describe(action.tool);
      try {
        final result = await registry.execute(
          action.tool,
          action.input,
          agentTurnId: 'approval:${approval.id}',
          capabilities: CapabilityContext(provenance: provenance),
        );
        if (result.success) {
          succeeded++;
          results.add({'tool': action.tool, 'label': label, 'ok': true});
        } else {
          failed++;
          firstError ??= result.error;
          results.add({
            'tool': action.tool,
            'label': label,
            'ok': false,
            'error': result.error,
          });
        }
      } catch (e) {
        failed++;
        firstError ??= '$e';
        results.add(
            {'tool': action.tool, 'label': label, 'ok': false, 'error': '$e'});
      }
    }
    await approvals.finish(
      id,
      success: failed == 0,
      result: results,
      error: failed == 0
          ? null
          : '$failed of ${approval.actions.length} '
              'step${approval.actions.length == 1 ? '' : 's'} failed: '
              '$firstError',
    );
    // Handled: what it was about no longer needs thinking about.
    await signals.markConsumed(approval.signalKeys);
    return ApprovalOutcome(
      ran: true,
      succeeded: succeeded,
      failed: failed,
      message: failed == 0
          ? 'Done.'
          : succeeded == 0
              ? 'It did not work: $firstError'
              : 'Partly done: $succeeded worked, $failed failed.',
    );
  }

  Future<bool> dismiss(String id, {String? reason}) async {
    final approval = await approvals.getById(id);
    final dismissed = await approvals.dismiss(id, reason: reason);
    if (!dismissed || approval == null) return dismissed;
    await signals.markConsumed(approval.signalKeys);
    final kind = approval.signalKind;
    if (kind != null) await learnFromDismissal(kind);
    return true;
  }

  /// Dismissing the same kind of thing again and again, and approving none
  /// of it, says "stop suggesting this". The mute lapses: it is inferred,
  /// not stated, and an inferred preference is a hypothesis.
  Future<bool> learnFromDismissal(String signalKind) async {
    final since = clock.now().subtract(learnWindow);
    final proposals = await approvals.decisions(signalKind, since);
    final notes = await insights.decisions(signalKind, since);
    final dismissed = proposals.dismissed + notes.dismissed;
    final kept = proposals.approved + notes.kept;
    if (dismissed < muteAfterDismissals || kept > 0) return false;
    await BrainSettings.mute(settings, signalKind, clock.now().add(muteFor));
    return true;
  }
}
