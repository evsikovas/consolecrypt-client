import 'package:consolecrypt/automation/automation_event_view.dart';
import 'package:consolecrypt/automation/automation_history_time.dart';
import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/automation/automation_service_results.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart' show showSnack;
import 'package:material_ui/material_ui.dart';

class AutomationRecordedJobs extends StatefulWidget {
  const AutomationRecordedJobs({
    super.key,
    required this.recorded,
    this.onDelete,
    this.onApply,
    this.showEvents = true,
    this.title,
    this.onRefresh,
    this.refreshing = false,
  });
  final ServiceRecordedResults recorded;
  final Future<void> Function(ServiceRecordedJob job)? onDelete;
  final Future<void> Function(ServiceRecordedJob job)? onApply;
  final bool showEvents;
  final String? title;
  final Future<void> Function()? onRefresh;
  final bool refreshing;

  @override
  State<AutomationRecordedJobs> createState() => _AutomationRecordedJobsState();
}

class _AutomationRecordedJobsState extends State<AutomationRecordedJobs> {
  final details = <String>{};
  final output = <String>{};
  final applied = <String>{};

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    String resultFlag(bool? value) => value == null
        ? l.commonUnknown
        : value
        ? l.automationConfigYes
        : l.automationConfigNo;
    String resultState(String value) => switch (value) {
      'running' => l.automationStateRunning,
      'cancelling' => l.noticesCancelling,
      'succeeded' => l.automationStateSucceeded,
      'failed' => l.automationStateFailed,
      'cancelled' => l.automationStateCancelled,
      'interrupted' => l.automationStateInterrupted,
      _ => l.automationStateUnknown,
    };
    Widget fact(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(label), SelectableText(value)]),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InfoBanner(tone: BannerTone.info, message: l.automationServiceResultsRecorded),
        if (widget.recorded.jobs.isEmpty) Text(l.automationServiceResultsEmpty),
        for (final job in widget.recorded.jobs)
          Padding(
            key: ValueKey('service-result-${job.jobId}'),
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: InkWell(
              onTap: () => setState(() {
                if (!details.remove(job.jobId)) details.add(job.jobId);
              }),
              child: ContentSurface(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            widget.recorded.jobs.length == 1 && widget.title != null
                                ? widget.title!
                                : job.playbook ?? job.jobId,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        const SizedBox(width: 12),
                        GlassBadge(
                          label: resultState(job.state),
                          tone: switch (job.state) {
                            'succeeded' => GlassTone.success,
                            'failed' => GlassTone.danger,
                            'running' || 'cancelling' => GlassTone.info,
                            _ => GlassTone.neutral,
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      [
                        job.startedUtc != null
                            ? l.automationJobStartedAt(automationHistoryDate(context, job.startedUtc!))
                            : l.automationJobAcceptedAt(automationHistoryDate(context, job.acceptedUtc)),
                        if (job.mode case final mode?) mode == 'apply' ? l.automationApplyMode : l.automationCheckMode,
                        if (job.targetCount case final count?) l.automationReviewTargetCount(count.toString()),
                        if (job.exitCode case final code?) '${l.automationResultExitCode}: $code',
                      ].join(' · '),
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        if (widget.showEvents && (job.events.isNotEmpty || job.recap != null))
                          TextButton.icon(
                            key: ValueKey('automation-events-${job.jobId}'),
                            icon: const Icon(Icons.terminal, size: 18),
                            label: Text(l.automationOpenOutput),
                            onPressed: () => setState(() {
                              if (!output.remove(job.jobId)) output.add(job.jobId);
                            }),
                          ),
                        if (widget.onApply != null && job.successful && !applied.contains(job.jobId))
                          TextButton.icon(
                            key: ValueKey('apply-check-${job.jobId}'),
                            icon: const Icon(Icons.play_arrow, size: 18),
                            label: Text(l.automationApplyChecked),
                            onPressed: () async {
                              try {
                                await widget.onApply!(job);
                                if (mounted) setState(() => applied.add(job.jobId));
                              } catch (e) {
                                if (context.mounted) showSnack(context, errorMessage(l, e), error: true);
                              }
                            },
                          ),
                        TextButton(
                          key: ValueKey('automation-job-details-${job.jobId}'),
                          child: Text(l.automationJobDetails),
                          onPressed: () => setState(() {
                            if (!details.remove(job.jobId)) details.add(job.jobId);
                          }),
                        ),
                        if (widget.onDelete != null &&
                            !job.partial &&
                            const {'succeeded', 'failed', 'cancelled', 'interrupted'}.contains(job.state))
                          _DeleteServiceResult(jobId: job.jobId, onDelete: () => widget.onDelete!(job)),
                        if (widget.onRefresh case final refresh?)
                          IconButton(
                            tooltip: l.commonRetry,
                            onPressed: widget.refreshing ? null : refresh,
                            icon: const Icon(Icons.refresh, size: 18),
                          ),
                      ],
                    ),
                    if (output.contains(job.jobId)) ...[
                      if ((job.events.firstOrNull?.sequence ?? 1) > 1) Text(l.automationOutputLimited),
                      if (job.events.isNotEmpty || job.hostRecap.isNotEmpty)
                        AutomationRecordedEvents(job: job)
                      else if (job.recap case final counts?)
                        ContentSurface(
                          kind: ContentSurfaceKind.inset,
                          child: SelectableText(
                            // l10n-ignore: fixed Ansible output header and counters
                            'PLAY RECAP\n${counts.entries.map((c) => "${c.key}=${c.value}").join("  ")}',
                          ),
                        ),
                    ],
                    if (job.partial && job.state != 'running' && job.state != 'cancelling')
                      InfoBanner(tone: BannerTone.warning, message: l.automationServiceResultsPartial),
                    if (details.contains(job.jobId)) ...[
                      const Divider(),
                      SelectableText(job.jobId),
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
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class AutomationRecordedEvents extends StatefulWidget {
  const AutomationRecordedEvents({super.key, required this.job});
  final ServiceRecordedJob job;
  @override
  State<AutomationRecordedEvents> createState() => _AutomationRecordedEventsState();
}

class _AutomationRecordedEventsState extends State<AutomationRecordedEvents> {
  final scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => follow());
  }

  @override
  void didUpdateWidget(AutomationRecordedEvents oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.job.events.length != widget.job.events.length ||
        oldWidget.job.events.lastOrNull?.sequence != widget.job.events.lastOrNull?.sequence) {
      WidgetsBinding.instance.addPostFrameCallback((_) => follow());
    }
  }

  void follow() {
    if (mounted && scroll.hasClients) scroll.jumpTo(scroll.position.maxScrollExtent);
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hosts = {...widget.job.events.map((event) => event.host).nonNulls, ...widget.job.hostRecap.keys};
    final events = <AutomationJson>[
      for (final event in widget.job.events)
        if (event.kind != 'runner_summary')
          {
            'sequence': event.sequence,
            'type': event.kind,
            'payload': {
              if (event.task != null) 'task': event.task,
              if (event.play != null) 'play': event.play,
              if (event.host != null) 'host': event.host,
              if (event.output != null) 'stdout': event.output,
              if (event.changed != null) 'res': {'changed': event.changed},
            },
          },
      if (widget.job.hostRecap.isNotEmpty &&
          !widget.job.events.any(
            (event) => event.output?.contains('PLAY RECAP') ?? false,
          )) // l10n-ignore: fixed Ansible output header
        {
          'sequence': (widget.job.events.lastOrNull?.sequence ?? 0) + 1,
          'type': 'runner_summary',
          'payload': {
            'stats': {
              for (final field in const ['ok', 'changed', 'failures', 'dark', 'skipped', 'rescued', 'ignored'])
                field: {for (final entry in widget.job.hostRecap.entries) entry.key: entry.value[field] ?? 0},
            },
          },
        },
    ];
    return ContentSurface(
      key: ValueKey('service-terminal-${widget.job.jobId}'),
      kind: ContentSurfaceKind.inset,
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.terminal, size: 16),
              const SizedBox(width: 6),
              Text(context.l10n.automationEvents, style: Theme.of(context).textTheme.labelMedium),
            ],
          ),
          const SizedBox(height: 6),
          SingleChildScrollView(
            controller: scroll,
            child: AutomationHumanEvents(
              events: events,
              technical: false,
              job: {
                'manifest': {
                  'targets': [
                    for (final host in hosts) {'alias': host, 'address': host},
                  ],
                },
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _DeleteServiceResult extends StatefulWidget {
  const _DeleteServiceResult({required this.jobId, required this.onDelete});
  final String jobId;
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
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      TextButton.icon(
        key: ValueKey('automation-delete-job-${widget.jobId}'),
        icon: const Icon(Icons.delete_outline, size: 18),
        onPressed: busy ? null : remove,
        label: Text(context.l10n.commonDelete),
      ),
      if (error != null) Text('${context.l10n.automationJobDeleteOutputError} ${errorMessage(context.l10n, error!)}'),
    ],
  );
}
