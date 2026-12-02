import '../models/tool_execution_record.dart';
import '../security/capability_policy.dart';

/// Failed lookups the turn went on to get right.
///
/// A model that asks for the wrong thing first and then the right thing has
/// one failure on record and the answer in hand. Counted as a failure, that
/// first call threw the answer away: the draft that had the data was set
/// aside because "a step failed", the rewrite worked from a trimmed copy too
/// small to total two pages of invoices, and the verifier insisted the
/// failure be disclosed - so the user was told the lookup did not work,
/// three calls after it did.
///
/// Deliberately narrow:
/// - only reads: a send or a change that failed is always reported, however
///   it ended - the side effect may or may not have happened;
/// - only when the same tool later succeeded, and for an API call on the
///   same connection: a different system succeeding fixes nothing;
/// - only failures: a declined or cancelled call was the user's decision.
class RecoveredFailures {
  const RecoveredFailures._();

  /// The tool call ids of failures a later call recovered from.
  static Set<String> idsIn(List<ToolExecutionRecord> records) {
    final ids = <String>{};
    for (var i = 0; i < records.length; i++) {
      final failed = records[i];
      if (failed.isControlPlane ||
          failed.status != ToolExecutionStatus.failure ||
          CapabilityGate.capabilityOf(failed.toolName) != ToolCapability.read) {
        continue;
      }
      for (final later in records.skip(i + 1)) {
        if (later.isControlPlane ||
            later.status != ToolExecutionStatus.success ||
            later.toolName != failed.toolName ||
            later.arguments['connection'] != failed.arguments['connection']) {
          continue;
        }
        ids.add(failed.toolCallId);
        break;
      }
    }
    return ids;
  }
}
