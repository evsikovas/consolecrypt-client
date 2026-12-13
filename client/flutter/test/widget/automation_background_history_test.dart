import 'dart:async';

import 'package:consolecrypt/app/critical_notice_providers.dart';
import 'package:consolecrypt/automation/automation_background_history.dart';
import 'package:consolecrypt/automation/automation_checked_service_runs.dart';
import 'package:consolecrypt/automation/automation_providers.dart';
import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/automation/automation_service_delegation.dart';
import 'package:consolecrypt/automation/automation_service_results.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/services/runtime_notice_adapter.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/service_delegation_fixture.dart';
import '../support/service_results_fixture.dart';

class _ReadOnly extends Fake implements AutomationJobService, AutomationServiceResultsService {
  final reads = <AutomationJson>[];
  Completer<AutomationJson>? pending;
  @override
  Future<AutomationJson> serviceDelegationResults(AutomationJson request) async {
    reads.add(request);
    return pending == null ? recordedServiceResults() : await pending!.future;
  }
}

class _RunHistory extends _ReadOnly implements AutomationScheduleCatalogService {
  final runs = ['01944000-0000-7000-8000-000000000002', '01944000-0000-7000-8000-000000000001'];
  @override
  Future<AutomationJson> scheduleCatalog(AutomationJson request) async => {
    ...serviceIntent().scope.frame,
    'metadataOnly': true,
    'records': [
      if (request['runHistoryFor'] == serviceRunner)
        for (final (index, id) in runs.indexed)
          {
            'runnerId': serviceRunner,
            'runId': id,
            'scheduleId': serviceSchedule,
            'playbook': index == 0 ? 'deploy.yml' : 'verify.yml',
            'runnerRevision': 3,
            'issuedUtc': 1794657600 - index,
            'expiresUtc': '2026-11-15T12:00:00Z',
          },
    ],
  };
  @override
  Future<AutomationJson> serviceDelegationResults(AutomationJson request) async {
    reads.add(request);
    return recordedServiceResults()..['serviceId'] = request['runId'];
  }
}

class _CheckedHistory extends _RunHistory implements AutomationServiceDelegationService {
  final prepares = <AutomationJson>[], confirms = <AutomationJson>[];
  static const next = '019f0000-0000-7000-8000-000000000002';
  @override
  Future<AutomationJson> scheduleCatalog(AutomationJson request) async {
    final catalog = await super.scheduleCatalog(request);
    for (final row in catalog['records'] as List) {
      (row as Map)['projectId'] = serviceProject;
      row['playbook'] = 'site.yml';
    }
    return catalog;
  }

  @override
  Future<AutomationJson> serviceDelegationResults(AutomationJson request) async {
    final value = await super.serviceDelegationResults(request);
    ((value['jobs'] as List).single as Map).addAll(<String, Object>{
      'state': 'succeeded',
      'runnerState': 'succeeded',
      'exitCode': 0,
      'timedOut': false,
      'cancelRequested': false,
      'targetOutcome': 'known',
      'remoteChangesMayBePartial': false,
    });
    return value;
  }

  @override
  Future<AutomationJson> prepareServiceDelegation(AutomationJson request) async {
    prepares.add(request);
    final value = immediatePreview(serviceIntent());
    (value['review'] as Map)['mode'] = 'apply';
    (value['policy'] as Map)['modes'] = <String>['apply'];
    (value['policy'] as Map)['service_id'] = next;
    ((value['policy'] as Map)['execution_origin'] as Map)['service_id'] = next;
    (value['service'] as Map)['runId'] = next;
    (value['service'] as Map)['identityId'] = next;
    return value;
  }

  @override
  Future<AutomationJson> confirmServiceDelegation(AutomationJson request) async {
    confirms.add(request);
    throw StateError('lost acknowledgement');
  }
}

Widget _jobsView(AutomationJobService service, RuntimeNoticeEventAdapter events, {CheckedServiceRuns? checks}) {
  const scope = AutomationScope(serviceProfile, true);
  return ProviderScope(
    overrides: [
      automationScopeProvider.overrideWithValue(scope),
      criticalNoticeScopeProvider.overrideWithValue(const CriticalNoticeScope(serviceProfile, true)),
      criticalRuntimeEventsProvider.overrideWithValue(events),
      automationJobServiceProvider.overrideWithValue(service),
      if (checks != null) checkedServiceRunsProvider.overrideWith((ref) => checks),
      automationRunnersProvider.overrideWith(
        (ref) async => const AutomationRunnerCatalog(
          readOnly: false,
          runners: [
            AutomationRunnerProfile(
              id: serviceRunner,
              name: 'Fixture',
              revision: 3,
              readOnly: false,
              configuration: {'kind': 'service_remote'},
            ),
          ],
        ),
      ),
    ],
    child: const MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(child: AutomationBackgroundHistory(scope: scope)),
      ),
    ),
  );
}

RuntimeNoticeEventAdapter _events() {
  final events = RuntimeNoticeEventAdapter();
  addTearDown(events.dispose);
  events.acceptScope(
    originalEpoch: events.epoch,
    nativeProfile: {
      'active': true,
      'vault_state': 'unlocked',
      'id': serviceProfile,
      'notification_scope_id': serviceIntent().scope.notificationScopeId,
    },
  );
  return events;
}

void main() {
  testWidgets('a successful agent check prepares a separate apply to the same targets; lost ack never resends', (
    tester,
  ) async {
    final service = _CheckedHistory();
    service.runs
      ..clear()
      ..add(serviceRun);
    final intent = serviceIntent();
    final checks = CheckedServiceRuns()
      ..remember(ServiceDelegationPreview.parse(immediatePreview(intent), intent, intent.prepareSingleRun()));
    await tester.pumpWidget(_jobsView(service, _events(), checks: checks));
    await tester.pumpAndSettle();
    final apply = find.byKey(const ValueKey('apply-check-$resultJob'));
    await tester.ensureVisible(apply);
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(service.prepares.single['run'], {...intent.run, 'mode': 'apply'});
    expect(service.confirms, isEmpty);
    final confirm = find.byKey(const ValueKey('service-confirm'));
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(service.confirms, hasLength(1));
    expect(apply, findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    expect(service.prepares, hasLength(1));
    expect(service.confirms, hasLength(1));
  });
  testWidgets('a deleted one-shot never reads again or publishes a late result', (tester) async {
    final reply = recordedServiceResults();
    ((reply['jobs'] as List).single as AutomationJson).addAll({
      'state': 'succeeded',
      'runnerState': 'succeeded',
      'targetOutcome': 'known',
      'cancelRequested': false,
      'remoteChangesMayBePartial': false,
      'timedOut': false,
      'exitCode': 0,
    });
    final done = ServiceRecordedResults.parse(reply, serviceIntent().scope, serviceRunner);
    var reads = 0;
    final stale = Completer<ServiceRecordedResults>();
    var deleted = false;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SingleChildScrollView(
            child: AutomationAgentRunStatus(
              title: 'deploy.yml',
              scheduleId: serviceSchedule,
              expires: DateTime.now().add(const Duration(hours: 1)),
              readResults: () async => ++reads == 1 ? done : await stale.future,
              onDelete: (digest, job) async {
                expect(job.jobId, resultJob);
                expect(digest, 'a' * 64);
                deleted = true;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pump();
    expect(reads, 2);
    await tester.tap(find.byKey(const ValueKey('automation-delete-job-$resultJob')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-delete-service-result')));
    await tester.pumpAndSettle();
    expect(deleted, isTrue);
    stale.complete(done);
    await tester.pump();
    await tester.pump(const Duration(minutes: 10));
    expect(find.text('deploy.yml'), findsNothing);
    expect(find.textContaining(resultJob), findsNothing);
    expect(reads, 2);
  });

  testWidgets('a just accepted run reads its Run ID before the persisted catalog catches up', (tester) async {
    final service = _RunHistory()..runs.clear();
    final intent = serviceIntent();
    final checks = CheckedServiceRuns()
      ..remember(ServiceDelegationPreview.parse(immediatePreview(intent), intent, intent.prepareSingleRun()));
    await tester.pumpWidget(_jobsView(service, _events(), checks: checks));
    await tester.pumpAndSettle();
    expect(service.reads.single['runId'], serviceRun);
    expect(find.text('${intent.run['playbook']} · Fixture'), findsOneWidget);
    expect(find.text('Read recorded service results'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('automation-job-details-$resultJob')));
    await tester.pumpAndSettle();
    expect(find.textContaining(resultJob), findsOneWidget);
  });

  testWidgets('reopening identifies independent runs by their own ID under one agent', (tester) async {
    final service = _RunHistory();
    final app = _jobsView(service, _events());
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    expect(find.text('deploy.yml · Fixture'), findsOneWidget);
    expect(find.text('verify.yml · Fixture'), findsOneWidget);
    expect(service.reads.single['runId'], service.runs.first);
    await tester.tap(find.text('verify.yml · Fixture'));
    await tester.pumpAndSettle();
    expect(service.reads.last, {
      ...serviceIntent().scope.frame,
      'runnerId': serviceRunner,
      'expectedRunnerRevision': 3,
      'runId': service.runs.last,
    });
    await tester.tap(find.byKey(const ValueKey('automation-job-details-$resultJob')));
    await tester.pumpAndSettle();
    expect(find.textContaining(resultJob), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    expect(service.reads.last['runId'], service.runs.first);
    expect(find.text('verify.yml · Fixture'), findsOneWidget);
  });
  testWidgets('a live agent run resumes observation after losing SSH and stops polling after completion', (
    tester,
  ) async {
    var reads = 0;
    final original = serviceIntent().scope;
    final running = recordedServiceResults();
    ((running['jobs'] as List).first as AutomationJson).addAll({
      'state': 'running',
      'runnerState': 'running',
      'exitCode': null,
      'cancelRequested': null,
      'timedOut': null,
    });
    final done = recordedServiceResults();
    ((done['jobs'] as List).first as AutomationJson).addAll({
      'state': 'succeeded',
      'runnerState': 'succeeded',
      'exitCode': 0,
      'cancelRequested': false,
      'timedOut': false,
      'targetOutcome': 'known',
      'remoteChangesMayBePartial': false,
      'events': [
        {'sequence': 1, 'kind': 'playbook_on_play_start', 'play': 'Configure servers'},
        {'sequence': 2, 'kind': 'playbook_on_task_start', 'task': 'Gather facts'},
        {
          'sequence': 3,
          'kind': 'runner_on_ok',
          'task': 'Gather facts',
          'host': 'owned',
          'changed': true,
          'output': 'changed: [owned]',
        },
        {
          'sequence': 4,
          'kind': 'playbook_on_stats',
          'output': 'PLAY RECAP\n192.0.2.10 : ok=3  changed=1  failed=0  unreachable=0  skipped=0',
        },
      ],
      'recap': {
        '192.0.2.10': {'ok': 3, 'changed': 1, 'failures': 0, 'dark': 0, 'skipped': 0, 'rescued': 0, 'ignored': 0},
      },
    });
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SingleChildScrollView(
            child: AutomationAgentRunStatus(
              title: 'playbook.yml',
              scheduleId: serviceSchedule,
              expires: DateTime.now().add(const Duration(minutes: 10)),
              readResults: () async {
                reads++;
                if (reads == 2) {
                  throw const AppException(
                    AppErrorCode.validation,
                    'SSH disconnected',
                    reason: AppErrorReason.invalidField,
                    args: {
                      'field': 'service_results',
                      'rule': 'service_results_unavailable_or_changed; stage=agent_read',
                    },
                  );
                }
                return ServiceRecordedResults.parse(reads == 1 ? running : done, original, serviceRunner);
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('automation-job-details-$resultJob')));
    await tester.pumpAndSettle();
    expect(find.textContaining(resultJob), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(reads, 2);
    expect(find.textContaining('Connection interrupted'), findsOneWidget);
    expect(find.textContaining('stage=agent_read'), findsOneWidget);
    expect(find.textContaining(resultJob), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(reads, 3);
    await tester.tap(find.byKey(const ValueKey('automation-events-$resultJob')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('service-terminal-$resultJob')), findsOneWidget);
    expect(find.text('TASK [Gather facts]'), findsOneWidget);
    expect(find.text('changed: [owned]'), findsOneWidget);
    expect(find.text('PLAY RECAP'), findsOneWidget);
    expect(find.textContaining('192.0.2.10 : ok=3  changed=1  failed=0  unreachable=0  skipped=0'), findsOneWidget);
    expect(find.textContaining(resultJob), findsOneWidget);
    expect(find.textContaining('Connection interrupted'), findsNothing);
    await tester.pump(const Duration(minutes: 5));
    expect(reads, 3);
  });

  testWidgets('a reopened Jobs view reads by original owner, and lock discards a late refresh', (tester) async {
    final service = _ReadOnly();
    final events = _events();
    final original = serviceIntent().scope;
    final app = _jobsView(service, events);
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    expect(service.reads, isEmpty);
    await tester.tap(find.text('Fixture'));
    await tester.pumpAndSettle();
    expect(service.reads.single, {...original.frame, 'runnerId': serviceRunner, 'expectedRunnerRevision': 3});
    expect(find.textContaining(resultJob), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    expect(find.textContaining(resultJob), findsNothing);
    expect(service.reads, hasLength(1));
    await tester.tap(find.text('Fixture'));
    await tester.pumpAndSettle();
    expect(service.reads.last, service.reads.first);
    expect(find.textContaining(resultJob), findsOneWidget);
    service.pending = Completer();
    await tester.tap(find.text('Fixture'));
    await tester.pump();
    events.boundary();
    await tester.pump();
    service.pending!.complete(recordedServiceResults());
    await tester.pumpAndSettle();
    expect(find.textContaining(resultJob), findsNothing);
    expect(service.reads, hasLength(3));
  });
}
