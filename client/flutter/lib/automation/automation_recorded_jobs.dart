import 'package:consolecrypt/automation/automation_history_time.dart';
import 'package:consolecrypt/automation/automation_service_results.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart' show showSnack;
import 'package:material_ui/material_ui.dart';

class AutomationRecordedJobs extends StatelessWidget {
  const AutomationRecordedJobs({super.key, required this.recorded, this.onDelete, this.onApply});
  final ServiceRecordedResults recorded;
  final Future<void> Function(ServiceRecordedJob job)? onDelete;
  final Future<void> Function(ServiceRecordedJob job)? onApply;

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
            subtitle: Text(
              job.startedUtc != null
                  ? l.automationJobStartedAt(automationHistoryDate(context, job.startedUtc!))
                  : l.automationJobAcceptedAt(automationHistoryDate(context, job.acceptedUtc)),
            ),
            children: [
              if (onApply != null && job.successful)
                TextButton.icon(
                  key: ValueKey('apply-check-${job.jobId}'),
                  icon: const Icon(Icons.play_arrow, size: 18),
                  label: Text(l.automationApplyChecked),
                  onPressed: () async {
                    try {
                      await onApply!(job);
                    } catch (e) {
                      if (context.mounted) showSnack(context, errorMessage(l, e), error: true);
                    }
                  },
                ),
              if (onDelete != null &&
                  !job.partial &&
                  const {'succeeded', 'failed', 'cancelled', 'interrupted'}.contains(job.state))
                _DeleteServiceResult(key: ValueKey(job.jobId), onDelete: () => onDelete!(job)),
              if (job.events.isNotEmpty) SelectableText(job.events.map((e) => '${e.sequence}  ${e.kind}').join('\n')),
              if (job.recap case final counts?)
                SelectableText('PLAY RECAP\n${counts.entries.map((c) => "${c.key}=${c.value}").join("  ")}'),
              if (job.partial && job.state != 'running' && job.state != 'cancelling')
                InfoBanner(tone: BannerTone.warning, message: l.automationServiceResultsPartial),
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

class _DeleteServiceResult extends StatefulWidget {
  const _DeleteServiceResult({super.key, required this.onDelete});
  final Future<void> Function() onDelete;
  @override
  State<_DeleteServiceResult> createState() => _DeleteServiceResultState();
}

class _DeleteServiceResultState extends State<_DeleteServiceResult> {
  bool busy = false;
  Object? error;

  Future<void> remove() async {
    final yes = await showGlassDialog<bool>(
      context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.automationDeleteJobTitle),
        content: Text(context.l10n.automationJobDeleteAgentBody),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(context.l10n.commonCancel)),
          TextButton(
            key: const ValueKey('confirm-delete-service-result'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.commonDelete),
          ),
        ],
      ),
    );
    if (!mounted || yes != true || busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.onDelete();
    } catch (e) {
      if (mounted) setState(() => error = e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      TextButton.icon(
        icon: const Icon(Icons.delete_outline, size: 18),
        onPressed: busy ? null : remove,
        label: Text(context.l10n.commonDelete),
      ),
      if (error != null) Text('${context.l10n.automationJobDeleteOutputError} ${errorMessage(context.l10n, error!)}'),
    ],
  );
}
