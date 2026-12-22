import '../../agent/orchestrator/fast_router.dart';
import '../../data/models/scheduled_job.dart';
import '../../data/repositories/job_repository.dart';

/// Works out, once per scheduled task, whether its result is told every time
/// or only when something was found.
class ReportModes {
  const ReportModes._();

  /// The task types whose result is Exa's own writing.
  static bool applies(ScheduledJob job) =>
      job.jobType == 'agent_task' || job.jobType == 'workflow';

  /// [job]'s report mode, asking the fast decision model and saving its
  /// answer when none is set. [task] is what the job does, in words.
  ///
  /// Null when it could not be decided; the next run asks again.
  static Future<String?> settle(
    ScheduledJob job, {
    required FastRouter? router,
    required JobRepository jobs,
    String? task,
  }) async {
    if (job.reportMode != null || !applies(job)) return job.reportMode;
    final everyTime = await router?.taskReportsEveryTime(
      task ?? job.description ?? '',
      job.scheduleInWords,
    );
    if (everyTime == null) return null;
    final mode =
        everyTime ? ScheduledJob.reportAlways : ScheduledJob.reportWhenFound;
    await jobs.settleReportMode(job.id, mode);
    return mode;
  }
}
