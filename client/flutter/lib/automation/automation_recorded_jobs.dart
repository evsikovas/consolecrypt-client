import 'package:consolecrypt/automation/automation_service_results.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:material_ui/material_ui.dart';

class AutomationRecordedJobs extends StatelessWidget {
  const AutomationRecordedJobs({super.key, required this.recorded});
  final ServiceRecordedResults recorded;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    String resultFlag(bool? value) => value == null
        ? context.l10n.commonUnknown
        : value
        ? context.l10n.automationConfigYes
        : context.l10n.automationConfigNo;
    String resultState(String value) => switch (value) {
      'running' => l.automationStateRunning,
      'cancelling' => l.noticesCancelling,
      'succeeded' => context.l10n.automationStateSucceeded,
      'failed' => context.l10n.automationStateFailed,
      'cancelled' => context.l10n.automationStateCancelled,
      'interrupted' => context.l10n.automationStateInterrupted,
      _ => context.l10n.automationStateUnknown,
    };
    Widget fact(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(label), SelectableText(value)]),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InfoBanner(tone: BannerTone.info, message: l.automationServiceResultsRecorded),
        if (recorded.jobs.isEmpty) Text(l.automationServiceResultsEmpty),
        for (final job in recorded.jobs)
          ExpansionTile(
            key: ValueKey('service-result-${job.jobId}'),
            title: Text('${job.jobId} · ${resultState(job.state)}'),
            children: [
              if (job.events.isNotEmpty) SelectableText(job.events.map((e) => '${e.sequence}  ${e.kind}').join('\n')),
              if (job.recap case final counts?)
                SelectableText('PLAY RECAP\n${counts.entries.map((c) => "${c.key}=${c.value}").join("  ")}'),
              if (job.partial && job.state != 'running' && job.state != 'cancelling') InfoBanner(tone: BannerTone.warning, message: l.automationServiceResultsPartial),
              fact(l.automationServiceResultsRunner, resultState(job.runnerState)),
              fact(
                l.automationServiceResultsTarget,
                job.targetOutcome == 'known' ? l.automationServiceResultsKnown : l.commonUnknown,
              ),
              fact(l.automationServiceResultsDue, job.dueUtc.toIso8601String()),
              fact(l.automationServiceResultsUpdated, job.updatedUtc.toIso8601String()),
              fact(l.automationResultExitCode, job.exitCode?.toString() ?? l.commonUnknown),
              fact(l.automationServiceResultsCancelled, resultFlag(job.cancelRequested)),
              fact(l.automationServiceResultsTimedOut, resultFlag(job.timedOut)),
            ],
          ),
      ],
    );
  }
}
