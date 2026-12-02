import '../../data/repositories/api_connection_repository.dart';
import '../security/capability_policy.dart';
import 'models/workflow_skill.dart';

/// What a workflow needs to run on a schedule, read from its steps.
///
/// A scheduled run may only read and make local changes; anything outbound
/// needs a grant on the job, and some things cannot be granted at all. This
/// is worked out from the workflow rather than left to whoever schedules it,
/// so a job is created with exactly the grants its steps use - no wider - and
/// the user is told up front about any step that will be skipped.
class WorkflowGrantPlan {
  const WorkflowGrantPlan({
    required this.grants,
    required this.ungrantableSteps,
    this.untrustedReads = const [],
  });

  /// Outbound grants the job needs: `send_api_request:erp.send_invoice`
  /// for a step aimed at one operation, the bare tool name otherwise
  /// (`send_email`).
  final Set<String> grants;

  /// Step names that no grant can cover - deletes, rule changes, purchases.
  /// They are refused in every scheduled run.
  final List<String> ungrantableSteps;

  /// Titles of connections the workflow reads from that are not marked
  /// trusted. Once such data has been read, a scheduled run cannot send or
  /// change anything, grants or not - so a workflow that reads and then
  /// writes will have its writes refused (unless full autonomy is on).
  final List<String> untrustedReads;

  bool get writesAfterUntrustedRead =>
      untrustedReads.isNotEmpty && grants.isNotEmpty;

  /// Warnings to put in front of the user before they rely on the job.
  List<String> get warnings => [
        if (ungrantableSteps.isNotEmpty)
          'These steps cannot run unattended and will be skipped: '
              '${ungrantableSteps.join(', ')}.',
        if (writesAfterUntrustedRead)
          'It reads from ${untrustedReads.join(', ')}, which is not marked '
              'trusted, so its sending/changing steps will be refused in the '
              'scheduled run. Mark the connection trusted in Settings > '
              'Business systems if it is your own system of record.',
      ];

  /// The grants of [have] this plan needs but does not get.
  Set<String> missingFrom(Set<String> have) =>
      grants.where((grant) => !have.contains(grant)).toSet();

  static Future<WorkflowGrantPlan> of(
    WorkflowSkill workflow, {
    ApiConnectionRepository? connections,
  }) async {
    final grants = <String>{};
    final ungrantable = <String>[];
    final untrusted = <String>[];
    for (final step in workflow.steps) {
      final tool = step.toolName;
      switch (CapabilityGate.capabilityOf(tool)) {
        case ToolCapability.outbound:
          final target = JobPermissions.grantTargetOf(
              tool, step.argumentTemplate.cast<String, Object?>());
          grants.add(target == null ? tool : '$tool:$target');
        case ToolCapability.destructive:
        case ToolCapability.selfModifying:
        case ToolCapability.purchase:
          ungrantable.add(step.name);
        case ToolCapability.read:
        case ToolCapability.localWrite:
          break;
      }
      if (tool == 'query_api' && connections != null) {
        final name = step.argumentTemplate['connection'];
        if (name is String) {
          final connection = await connections.getConnectionByName(name);
          if (connection != null &&
              !connection.trusted &&
              !untrusted.contains(connection.title)) {
            untrusted.add(connection.title);
          }
        }
      }
    }
    return WorkflowGrantPlan(
      grants: grants,
      ungrantableSteps: ungrantable,
      untrustedReads: untrusted,
    );
  }
}
