import 'package:consolecrypt/app/critical_notice_providers.dart';
import 'package:consolecrypt/automation/automation_providers.dart';
import 'package:consolecrypt/automation/automation_recorded_jobs.dart';
import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/automation/automation_service_delegation.dart';
import 'package:consolecrypt/automation/automation_service_results.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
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
  final scope = ServiceDelegationScope(request.profile, request.nonce);
  final raw = await request.service.serviceDelegationResults({
    ...scope.frame,
    'runnerId': request.runner,
    'expectedRunnerRevision': request.revision,
  });
  return ServiceRecordedResults.parse(raw, scope, request.runner);
});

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
      final observed = selected == request ? ref.watch(_history(request)) : null;
      return Column(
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
              data: (value) => AutomationRecordedJobs(recorded: value),
              loading: () => const LinearProgressIndicator(),
              error: (_, _) => Text(l.automationServiceResultsUnavailable),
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
