import 'dart:async';

import 'package:consolecrypt/app/critical_notice_providers.dart';
import 'package:consolecrypt/automation/automation_background_history.dart';
import 'package:consolecrypt/automation/automation_providers.dart';
import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/automation/automation_service_delegation_service.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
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

void main() {
  testWidgets('a reopened Jobs view reads by original owner, and lock discards a late refresh', (tester) async {
    final service = _ReadOnly();
    final events = RuntimeNoticeEventAdapter();
    addTearDown(events.dispose);
    final original = serviceIntent().scope;
    events.acceptScope(
      originalEpoch: events.epoch,
      nativeProfile: {
        'active': true,
        'vault_state': 'unlocked',
        'id': serviceProfile,
        'notification_scope_id': original.notificationScopeId,
      },
    );
    const scope = AutomationScope(serviceProfile, true);
    final app = ProviderScope(
      overrides: [
        automationScopeProvider.overrideWithValue(scope),
        criticalNoticeScopeProvider.overrideWithValue(const CriticalNoticeScope(serviceProfile, true)),
        criticalRuntimeEventsProvider.overrideWithValue(events),
        automationJobServiceProvider.overrideWithValue(service),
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
        home: Scaffold(body: AutomationBackgroundHistory(scope: scope)),
      ),
    );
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
