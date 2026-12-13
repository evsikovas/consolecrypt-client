import 'dart:async';

import 'package:consolecrypt/app/critical_notice_providers.dart';
import 'package:consolecrypt/automation/automation_checked_service_runs.dart';
import 'package:consolecrypt/automation/automation_history_time.dart';
import 'package:consolecrypt/automation/automation_providers.dart';
import 'package:consolecrypt/automation/automation_recorded_jobs.dart';
import 'package:consolecrypt/automation/automation_scope_guard.dart';
import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/automation/automation_service_delegation.dart';
import 'package:consolecrypt/automation/automation_service_delegation_dialog.dart';
import 'package:consolecrypt/automation/automation_service_results.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

typedef _HistoryRequest = ({
  AutomationServiceResultsService service,
  String profile,
  String nonce,
  int epoch,
  String runner,
  int revision,
});

final _history = FutureProvider.autoDispose.family<ServiceRecordedResults, _HistoryRequest>((ref, request) async {
  return _readHistory(request);
});

String _resultsDiagnostic(Object error) {
  if (error is FormatException) return 'client_decode';
  if (error is! AppException) return 'client_unknown';
  final field = error.args['field'];
  final rule = error.args['rule'];
  if ((field == 'service' || field == 'service_results') && rule != null) {
    const marker = '; stage=';
    final expected = field == 'service' ? 'service_unavailable_or_changed' : 'service_results_unavailable_or_changed';
    if (rule.startsWith(expected)) {
      final stage = rule.startsWith('$expected$marker') ? rule.substring('$expected$marker'.length) : 'unspecified';
      if (RegExp(r'^[a-z_]{1,40}$').hasMatch(stage)) return 'stage=$stage';
    }
  }
  return 'code=${error.code.name}';
}

String _resultsErrorText(AppLocalizations l, Object error) =>
    '${l.automationServiceResultsUnavailable}\n${_resultsDiagnostic(error)}';

Future<ServiceRecordedResults> _readHistory(_HistoryRequest request, {String? runId}) async {
  final scope = ServiceDelegationScope(request.profile, request.nonce);
  final raw = await request.service.serviceDelegationResults({
    ...scope.frame,
    'runnerId': request.runner,
    'expectedRunnerRevision': request.revision,
    'runId': ?runId,
  });
  return ServiceRecordedResults.parse(raw, scope, request.runner, runId: runId);
}

class AutomationBackgroundHistory extends ConsumerStatefulWidget {
  const AutomationBackgroundHistory({super.key, required this.scope});
  final AutomationScope scope;
  @override
  ConsumerState<AutomationBackgroundHistory> createState() => _AutomationBackgroundHistoryState();
}

class _AutomationBackgroundHistoryState extends ConsumerState<AutomationBackgroundHistory> {
  _HistoryRequest? selected;
  @override
  Widget build(BuildContext context) {
    final service = ref.watch(automationJobServiceProvider);
    if (service is! AutomationServiceResultsService ||
        !widget.scope.unlocked ||
        !identical(ref.watch(automationScopeProvider), widget.scope)) {
      return const SizedBox.shrink();
    }
    final profile = ref.watch(criticalNoticeScopeProvider);
    ref.watch(automationRuntimeFramesProvider);
    final frame = ref.watch(criticalRuntimeEventsProvider)?.currentScope;
    final scope = frame?.scope;
    if (frame == null ||
        scope == null ||
        !profile.unlocked ||
        frame.streamUnavailable ||
        frame.unsupported ||
        profile.profileId != scope.profileId ||
        widget.scope.profileId?.toString() != scope.profileId) {
      return const SizedBox.shrink();
    }
    final runners = ref.watch(automationRunnersProvider).asData?.value?.runners ?? const <AutomationRunnerProfile>[];
    final catalogRequest = service is AutomationScheduleCatalogService
        ? (
            service: service as AutomationScheduleCatalogService,
            profile: scope.profileId,
            scope: scope.nonce,
            epoch: frame.epoch,
          )
        : null;
    final catalog = catalogRequest == null
        ? null
        : ref.watch(automationScheduleCatalogProvider(catalogRequest)).asData?.value;
    final l = context.l10n;
    Widget runnerRow(AutomationRunnerProfile runner) {
      final request = (
        service: service as AutomationServiceResultsService,
        profile: scope.profileId,
        nonce: scope.nonce,
        epoch: frame.epoch,
        runner: runner.id,
        revision: runner.revision!,
      );
      final historyService = service is AutomationJobHistoryService ? service as AutomationJobHistoryService : null;
      Future<void> deleteResult(String policyDigest, ServiceRecordedJob job, {String? runId, int? revision}) async {
        await historyService!.deleteServiceJob({
          'scope': {
            ...ServiceDelegationScope(request.profile, request.nonce).frame,
            'runnerId': request.runner,
            'expectedRunnerRevision': revision ?? request.revision,
            'runId': ?runId,
          },
          'policyDigest': policyDigest,
          'jobId': job.jobId,
          'manifestDigest': job.manifestDigest,
        });
        if (mounted && catalogRequest != null) {
          if (runId != null) ref.read(checkedServiceRunsProvider).forget(runId);
          ref.invalidate(automationScheduleCatalogProvider(catalogRequest));
          ref.invalidate(automationRunHistoryProvider);
        }
      }

      final submitted = catalog
          ?.where(
            (row) =>
                row['runnerId'] == runner.id &&
                row['schedule'] is AutomationJson &&
                (row['schedule'] as AutomationJson)['trigger'] == 'onConfirmation' &&
                row['delivery'] != 'localBlocked' &&
                row['metadataAvailable'] == true,
          )
          .firstOrNull;
      final observed = selected == request ? ref.watch(_history(request)) : null;
      final scheduled =
          catalog?.any(
            (row) =>
                row['runnerId'] == runner.id &&
                row['schedule'] is AutomationJson &&
                (row['schedule'] as AutomationJson)['trigger'] != 'onConfirmation' &&
                row['delivery'] != 'localBlocked' &&
                row['metadataAvailable'] == true,
          ) ??
          false;
      final accepted = ref.watch(checkedServiceRunsProvider).recent(runner.id);
      final recent =
          accepted != null &&
              accepted.intent.scope.profileId == scope.profileId &&
              accepted.intent.scope.notificationScopeId == scope.nonce
          ? accepted
          : null;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (catalogRequest != null)
            _RunPages(
              key: ValueKey(request),
              scope: catalogRequest,
              parent: runner.id,
              runnerName: runner.name ?? runner.id,
              recent: recent,
              read: (id, revision) => _readHistory((
                service: request.service,
                profile: request.profile,
                nonce: request.nonce,
                epoch: request.epoch,
                runner: request.runner,
                revision: revision,
              ), runId: id),
              delete: historyService == null
                  ? null
                  : (id, revision, policy, job) => deleteResult(policy, job, runId: id, revision: revision),
            ),
          if (submitted != null)
            AutomationAgentRunStatus(
              key: ValueKey((request, submitted['scheduleId'])),
              title: '${submitted['playbook']} · ${runner.name ?? runner.id}', // l10n-ignore: runtime playbook and Runner names
              scheduleId: submitted['scheduleId'] as String,
              expires: DateTime.parse(submitted['expiresUtc'] as String),
              readResults: () => _readHistory(request),
              onDelete: historyService == null ? null : deleteResult,
            )
          else if (catalogRequest == null || scheduled)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ListTile(
                  title: Text(runner.name ?? runner.id),
                  subtitle: Text(l.automationServiceResultsRead),
                  trailing: const Icon(Icons.refresh),
                  onTap: () {
                    ref.invalidate(_history(request));
                    setState(() => selected = request);
                  },
                ),
                if (observed != null)
                  observed.when(
                    skipLoadingOnRefresh: false,
                    data: (value) => AutomationRecordedJobs(
                      recorded: value,
                      onDelete: historyService == null
                          ? null
                          : (job) async {
                              await deleteResult(value.policyDigest, job);
                              if (mounted) ref.invalidate(_history(request));
                            },
                    ),
                    loading: () => const LinearProgressIndicator(),
                    error: (error, _) => Text(_resultsErrorText(l, error)),
                  ),
              ],
            ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final runner in runners)
          if (!runner.readOnly && runner.revision != null && runner.configuration?['kind'] == 'service_remote')
            runnerRow(runner),
      ],
    );
  }
}

class _RunPages extends ConsumerStatefulWidget {
  const _RunPages({
    super.key,
    required this.scope,
    required this.parent,
    required this.runnerName,
    required this.recent,
    required this.read,
    required this.delete,
  });
  final AutomationScheduleCatalogRequest scope;
  final String parent, runnerName;
  final ServiceDelegationPreview? recent;
  final Future<ServiceRecordedResults> Function(String id, int revision) read;
  final Future<void> Function(String id, int revision, String policy, ServiceRecordedJob job)? delete;
  @override
  ConsumerState<_RunPages> createState() => _RunPagesState();
}

class _RunPagesState extends ConsumerState<_RunPages> {
  final cursors = <String?>[null];
  final appliedChecks = <String>{};
  String? selected;
  bool openingApply = false;

  ServiceDelegationIntent? originalCheck(AutomationJson row) => row['projectId'] is! String
      ? null
      : ref
            .read(checkedServiceRunsProvider)
            .find(
              profileId: widget.scope.profile,
              nonce: widget.scope.scope,
              runnerId: widget.parent,
              runId: row['runId'] as String,
              runnerRevision: row['runnerRevision'] as int,
              scheduleId: row['scheduleId'] as String,
              projectId: row['projectId'] as String,
            );

  Future<void> apply(AutomationJson row, ServiceRecordedJob job) async {
    if (openingApply) return;
    final service = ref.read(automationJobServiceProvider);
    final scope = ref.read(automationScopeProvider);
    final check = originalCheck(row);
    if (check == null || service is! AutomationServiceDelegationService) return;
    final runId = row['runId'] as String;
    bool current() =>
        mounted &&
        identical(ref.read(automationScopeProvider), scope) &&
        identical(ref.read(automationJobServiceProvider), service) &&
        identical(originalCheck(row), check);
    openingApply = true;
    try {
      final result = await widget.read(runId, check.runnerRevision);
      if (!current() ||
          !result.jobs.any(
            (item) =>
                item.successful &&
                item.jobId == job.jobId &&
                item.manifestDigest == job.manifestDigest &&
                item.scheduleId == row['scheduleId'],
          )) {
        return;
      }
      final intent = ServiceDelegationIntent(
        scope: check.scope,
        runnerId: check.runnerId,
        identityId: check.identityId,
        runnerRevision: check.runnerRevision,
        projectRevision: check.projectRevision,
        run: {...check.run, 'mode': 'apply'},
      );
      if (!mounted) return;
      await showGlassDialog<void>(
        context,
        builder: (_) => AutomationScopeGuard(
          scope: scope,
          builder: (dialog) => AutomationServiceDelegationDialog(
            service: service as AutomationServiceDelegationService,
            scope: intent.scope,
            uiScope: scope,
            runnerId: intent.runnerId,
            runnerRevision: intent.runnerRevision,
            runnerName: widget.runnerName,
            original: current,
            singleRun: true,
            intent: intent,
            onRunDispatched: (_) {
              if (!current()) return;
              appliedChecks.add(runId);
              ref.read(checkedServiceRunsProvider).forget(runId);
              ref.invalidate(automationRunHistoryProvider);
              Navigator.pop(dialog);
            },
          ),
        ),
      );
      if (mounted) setState(() {});
    } finally {
      openingApply = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    final seen = <String>{};
    String? next;
    for (final before in cursors) {
      final query = (scope: widget.scope, parent: widget.parent, before: before);
      final page = ref.watch(automationRunHistoryProvider(query));
      if (!page.hasValue) {
        if (page.hasError) {
          children.add(
            TextButton.icon(
              onPressed: () => ref.invalidate(automationRunHistoryProvider(query)),
              icon: const Icon(Icons.refresh),
              label: Text(context.l10n.automationServiceResultsUnavailable),
            ),
          );
        }
        break;
      }
      final value = page.requireValue;
      for (final row in value.rows) {
        final id = row['runId'] as String;
        if (!seen.add(id)) continue;
        final revision = row['runnerRevision'] as int;
        final title = '${row['playbook']} · ${widget.runnerName}';
        final date = DateTime.fromMillisecondsSinceEpoch((row['issuedUtc'] as int) * 1000, isUtc: true);
        if (id == selected || (selected == null && seen.length == 1)) {
          children.add(
            AutomationAgentRunStatus(
              key: ValueKey(id),
              title: title,
              scheduleId: row['scheduleId'] as String,
              expires: DateTime.parse(row['expiresUtc'] as String),
              readResults: () => widget.read(id, revision),
              onApply: originalCheck(row) == null || appliedChecks.contains(id) ? null : (job) => apply(row, job),
              onDelete: widget.delete == null ? null : (policy, job) => widget.delete!(id, revision, policy, job),
            ),
          );
        } else {
          children.add(
            Padding(
              key: ValueKey(id),
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: ContentSurface(
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(title, style: Theme.of(context).textTheme.titleSmall),
                  subtitle: Text(context.l10n.automationJobApprovedAt(automationHistoryDate(context, date))),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => setState(() => selected = id),
                ),
              ),
            ),
          );
        }
      }
      next = value.next;
    }
    final recent = widget.recent, recentId = recent?.runId;
    if (recent != null && recentId != null && !seen.contains(recentId)) {
      children.insert(
        0,
        AutomationAgentRunStatus(
          key: ValueKey(recentId),
          title:
              '${recent.review['playbook']} · ${widget.runnerName}', // l10n-ignore: runtime playbook and Runner names
          scheduleId: recent.policy['schedule_id'] as String,
          expires: recent.expiresUtc,
          readResults: () => widget.read(recentId, recent.intent.runnerRevision),
          onDelete: widget.delete == null
              ? null
              : (policy, job) => widget.delete!(recentId, recent.intent.runnerRevision, policy, job),
        ),
      );
    }
    if (next != null && !cursors.contains(next)) {
      children.add(
        TextButton(onPressed: () => setState(() => cursors.add(next)), child: Text(context.l10n.dbLoadMore)),
      );
    }
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      alignment: Alignment.topCenter,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    );
  }
}

/// Watches the original approved job on demand while its Jobs view is visible.
/// Reads are serialized and never re-submit the playbook after a lost response.
class AutomationAgentRunStatus extends StatefulWidget {
  const AutomationAgentRunStatus({
    super.key,
    required this.title,
    required this.scheduleId,
    required this.expires,
    required this.readResults,
    this.onDelete,
    this.onApply,
  });

  final Future<void> Function(String policyDigest, ServiceRecordedJob job)? onDelete;
  final Future<void> Function(ServiceRecordedJob job)? onApply;
  final String title, scheduleId;
  final DateTime expires;
  final Future<ServiceRecordedResults> Function() readResults;

  @override
  State<AutomationAgentRunStatus> createState() => _AutomationAgentRunStatusState();
}

class _AutomationAgentRunStatusState extends State<AutomationAgentRunStatus> {
  Timer? retry;
  ServiceRecordedResults? latest;
  Object? error;
  int failures = 0;
  bool reading = false;
  bool removed = false;
  int generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(refresh());
  }

  @override
  void dispose() {
    retry?.cancel();
    super.dispose();
  }

  Future<void> refresh() async {
    if (reading || !mounted || removed) return;
    final attempt = generation;
    retry?.cancel();
    setState(() => reading = true);
    Duration? next;
    try {
      final result = await widget.readResults();
      if (!mounted || generation != attempt) return;
      latest = result.forSchedule(widget.scheduleId);
      error = null;
      failures = 0;
      final job = latest!.jobs.firstOrNull;
      if (job?.state == 'running' ||
          job?.state == 'cancelling' ||
          job == null && DateTime.now().isBefore(widget.expires)) {
        next = const Duration(seconds: 5);
      }
    } catch (exception) {
      if (!mounted || generation != attempt) return;
      error = exception;
      failures++;
      next = Duration(seconds: [5, 10, 20, 40, 60][(failures - 1).clamp(0, 4)]);
    } finally {
      if (mounted && generation == attempt) {
        setState(() => reading = false);
        if (next != null) retry = Timer(next, refresh);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (removed) return const SizedBox.shrink();
    final l = context.l10n;
    final waiting = latest == null || latest!.jobs.isEmpty && DateTime.now().isBefore(widget.expires);
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      alignment: Alignment.topCenter,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (waiting)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: ContentSurface(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(child: Text(widget.title, style: Theme.of(context).textTheme.titleSmall)),
                        const SizedBox(width: 12),
                        GlassBadge(label: l.automationStateQueued, tone: GlassTone.info),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      failures > 0
                          ? '${l.automationAgentAwaitReconnect}\n${_resultsDiagnostic(error!)}'
                          : l.automationAgentAwaitJob,
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: IconButton(
                        tooltip: l.commonRetry,
                        onPressed: reading ? null : refresh,
                        icon: const Icon(Icons.refresh, size: 18),
                      ),
                    ),
                    if (reading) const LinearProgressIndicator(),
                  ],
                ),
              ),
            ),
          if (!waiting && failures > 0)
            InfoBanner(
              tone: BannerTone.warning,
              message: '${l.automationAgentAwaitReconnect}\n${_resultsDiagnostic(error!)}',
            ),
          if (latest case final value? when value.jobs.isNotEmpty || !DateTime.now().isBefore(widget.expires))
            AutomationRecordedJobs(
              recorded: value,
              title: widget.title,
              onRefresh: refresh,
              refreshing: reading,
              onApply: widget.onApply,
              onDelete: widget.onDelete == null
                  ? null
                  : (job) async {
                      await widget.onDelete!(value.policyDigest, job);
                      if (!mounted) return;
                      retry?.cancel();
                      setState(() {
                        generation++;
                        latest = null;
                        removed = true;
                      });
                    },
            ),
        ],
      ),
    );
  }
}
