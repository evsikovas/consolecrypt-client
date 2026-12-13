import 'dart:async';

import 'package:consolecrypt/app/app_info.dart';
import 'package:consolecrypt/automation/automation_providers.dart';
import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/automation/automation_service_delegation.dart';
import 'package:consolecrypt/automation/automation_service_delegation_dialog.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/l10n/app_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/service_delegation_fixture.dart';

final class FakeDelegation implements AutomationServiceDelegationService {
  FakeDelegation(this.intent);
  final ServiceDelegationIntent intent;
  final prepares = <AutomationJson>[],
      confirms = <AutomationJson>[],
      cancels = <AutomationJson>[],
      statuses = <AutomationJson>[],
      revokes = <AutomationJson>[];
  Completer<AutomationJson>? pendingPrepare, pendingConfirm;
  bool loseConfirm = false;
  bool malformedPrepare = false;
  Exception? prepareFailure;
  @override
  Future<AutomationJson> prepareServiceDelegation(AutomationJson request) async {
    prepares.add(request);
    if (prepareFailure case final failure?) throw failure;
    if (pendingPrepare != null) return pendingPrepare!.future;
    final schedule = request['schedule'];
    final value = schedule is AutomationJson && schedule['trigger'] == 'onConfirmation'
        ? immediatePreview(intent)
        : servicePreview(intent);
    if (malformedPrepare) (value['service'] as AutomationJson)['identityId'] = serviceRunner;
    return value;
  }

  @override
  Future<AutomationJson> confirmServiceDelegation(AutomationJson request) async {
    confirms.add(request);
    if (loseConfirm) throw StateError('synthetic transport uncertainty');
    if (pendingConfirm != null) return pendingConfirm!.future;
    final schedule = prepares.last['schedule'];
    return serviceStatus(
      intent.scope,
      runId: schedule is AutomationJson && schedule['trigger'] == 'onConfirmation' ? serviceRun : null,
    );
  }

  @override
  Future<AutomationJson> cancelServiceDelegation(AutomationJson request) async {
    cancels.add(request);
    return {...intent.scope.frame, 'reviewId': serviceReview, 'state': 'cancelRequested', 'remoteState': 'unknown'};
  }

  @override
  Future<AutomationJson> serviceDelegationStatus(AutomationJson request) async {
    statuses.add(request);
    return serviceStatus(intent.scope, local: 'deliveryUnknown', remote: 'enrolled');
  }

  @override
  Future<AutomationJson> revokeServiceDelegation(AutomationJson request) async {
    revokes.add(request);
    return serviceStatus(intent.scope, local: 'localBlocked', remote: 'unknown');
  }
}

final class FakeRunnerDelegation extends FakeDelegation
    implements AutomationRunnerService, AutomationRunnerEditingService, AutomationRunnerSetupService {
  FakeRunnerDelegation(super.intent);
  static const oldIdentity = 'fd6afef1-3dc9-449c-8d8b-dcaa37477dda';
  static const newIdentity = 'b0324a98-7120-4819-afa6-759151fdde52';
  final created = <AutomationJson>[];
  final updateIds = <String>[];
  final updateRevisions = <int>[];
  final updates = <AutomationJson>[];
  final setupCalls = <bool>[];
  AutomationRunnerProfile get profile => const AutomationRunnerProfile(
    id: serviceRunner,
    name: 'Owned service',
    revision: 3,
    readOnly: false,
    configuration: {'kind': 'service_remote', 'host_id': 'saved-host', 'identity_id': oldIdentity},
  );
  @override
  Future<AutomationRunnerCatalog> runners() async => AutomationRunnerCatalog(readOnly: false, runners: [profile]);
  @override
  Future<AutomationRunnerProfile> createRunner({required String name, required AutomationJson configuration}) async {
    created.add(configuration);
    return AutomationRunnerProfile(
      id: 'updated-runner',
      name: name,
      revision: 1,
      readOnly: false,
      configuration: configuration,
    );
  }

  @override
  Future<AutomationRunnerProfile> updateRunner(
    String id, {
    required int revision,
    required String name,
    required AutomationJson configuration,
  }) async {
    updateIds.add(id);
    updateRevisions.add(revision);
    updates.add(configuration);
    return AutomationRunnerProfile(
      id: id,
      name: name,
      revision: revision + 1,
      readOnly: false,
      configuration: configuration,
    );
  }

  @override
  Future<AutomationJson> connectRunner(String id) async => {};
  @override
  Future<void> disconnectRunner(String id) async {}
  @override
  Future<void> forgetRunner(String id, {required int revision}) async {}
  @override
  Future<AutomationJson> setupRunner(AutomationJson target, {required String operationId, bool install = false}) async {
    setupCalls.add(install);
    return {
      'instances': [oldIdentity, if (install) newIdentity],
      'bundled_installer': true,
      'agent_update_available': !install,
      'session_active': true,
      if (install) 'current_instance': newIdentity,
    };
  }

  @override
  Future<void> cancelRunnerSetup(String operationId) async {}
}

Widget host(
  FakeDelegation service, {
  bool Function()? current,
  ServiceDelegationIntent? intent,
  Locale locale = const Locale('en'),
  bool singleRun = false,
  double scale = 1,
  double keyboard = 0,
  ValueChanged<ServiceDelegationPreview>? onRunDispatched,
  ValueChanged<AutomationRunnerProfile>? onRunnerUpdated,
}) {
  final selected = intent ?? service.intent;
  return MaterialApp(
    locale: locale,
    supportedLocales: AppLocalizations.supportedLocales,
    localizationsDelegates: const [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(scale),
        viewInsets: EdgeInsets.only(bottom: keyboard),
      ),
      child: child!,
    ),
    home: Scaffold(
      body: AutomationServiceDelegationDialog(
        key: const ValueKey('owned-service-dialog'),
        singleRun: singleRun,
        onRunDispatched: onRunDispatched,
        onRunnerUpdated: onRunnerUpdated,
        service: service,
        scope: selected.scope,
        uiScope: const AutomationScope(serviceProfile, true),
        runnerId: serviceRunner,
        runnerRevision: 3,
        runnerName: 'Owned service',
        intent: selected,
        original: current ?? () => true,
      ),
    ),
  );
}

Future<void> tap(WidgetTester tester, String id) async {
  final target = find.byKey(ValueKey(id));
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target.hitTestable());
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('an immediate agent run needs one explicit confirmation and no calendar setup', (tester) async {
    final service = FakeDelegation(serviceIntent());
    final dispatched = <ServiceDelegationPreview>[];
    service.pendingPrepare = Completer();
    await tester.pumpWidget(host(service, singleRun: true, onRunDispatched: dispatched.add));
    await tester.pump();
    expect(find.byKey(const ValueKey('service-zone')), findsNothing);
    expect(service.prepares, hasLength(1));
    service.pendingPrepare!.complete(immediatePreview(service.intent));
    await tester.pumpAndSettle();
    expect(service.confirms, isEmpty);
    expect(dispatched, isEmpty);
    await tap(tester, 'service-confirm');
    expect(service.confirms, hasLength(1));
    expect(dispatched, hasLength(1));
    expect(find.byKey(const ValueKey('service-confirm')), findsNothing);
  });

  testWidgets('an outdated agent shows the update requirement instead of an unknown error', (tester) async {
    final service = FakeDelegation(serviceIntent())..prepareFailure = const AutomationRunnerUpdateRequired();
    await tester.pumpWidget(host(service, singleRun: true, onRunDispatched: (_) {}));
    await tester.pumpAndSettle();
    final l = AppLocalizations.of(tester.element(find.byType(AutomationServiceDelegationDialog)));
    expect(find.text(l.automationAgentUpdateForRun), findsOneWidget);
    expect(find.text(l.errorUnknown), findsNothing);
    expect(service.confirms, isEmpty);
  });

  testWidgets('an outdated agent opens update directly and returns the replacement Runner', (tester) async {
    final service = FakeRunnerDelegation(serviceIntent())..prepareFailure = const AutomationRunnerUpdateRequired();
    final updated = <AutomationRunnerProfile>[];
    const scope = AutomationScope(serviceProfile, true);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          automationScopeProvider.overrideWithValue(scope),
          automationRunnerServiceProvider.overrideWithValue(service),
          automationRunnersProvider.overrideWith((ref) => service.runners()),
          hostsProvider.overrideWith((ref) => Stream.value(const [])),
        ],
        child: host(service, singleRun: true, onRunDispatched: (_) {}, onRunnerUpdated: updated.add),
      ),
    );
    await tester.pumpAndSettle();
    final update = find.byKey(const ValueKey('service-update-runner'));
    await tester.ensureVisible(update);
    await tester.tap(update.hitTestable());
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.widgetWithText(TextField, 'Owned service'), findsOneWidget);
    expect(service.setupCalls, [false]);
    final install = find.byKey(const ValueKey('automation-service-install'));
    final runnerScroll = find.descendant(of: find.byType(AlertDialog).last, matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(install, 200, scrollable: runnerScroll);
    await tester.pump();
    expect(install, findsOneWidget);
    await tester.ensureVisible(install);
    await tester.tap(install.hitTestable());
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final confirm = find.byKey(const ValueKey('confirm-ok'));
    await tester.ensureVisible(confirm);
    await tester.tap(confirm.hitTestable());
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(service.setupCalls, [false, true]);
    final save = find.byKey(const ValueKey('automation-runner-save'));
    await tester.ensureVisible(save);
    await tester.tap(save.hitTestable());
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(service.created, isEmpty);
    expect(service.updateIds, [serviceRunner]);
    expect(service.updateRevisions, [3]);
    expect(service.updates, [
      {
        'kind': 'service_remote',
        'host_id': 'saved-host',
        'identity_id': FakeRunnerDelegation.newIdentity,
        'agent_version': kAppFullVersion,
        'agent_current': true,
      },
    ]);
    expect(updated.single.id, serviceRunner);
    expect(updated.single.configuration?['identity_id'], FakeRunnerDelegation.newIdentity);
    expect(service.confirms, isEmpty);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('a malformed prepared review is cancelled instead of blocking the next attempt', (tester) async {
    final service = FakeDelegation(serviceIntent())..malformedPrepare = true;
    await tester.pumpWidget(host(service, singleRun: true, onRunDispatched: (_) {}));
    await tester.pumpAndSettle();
    expect(service.prepares, hasLength(1));
    expect(service.cancels, hasLength(1));
    expect(service.cancels.single['reviewId'], serviceReview);
    expect(service.confirms, isEmpty);
  });

  testWidgets('an uncertain immediate confirmation stays visible and is not reported as dispatched', (tester) async {
    final service = FakeDelegation(serviceIntent())..loseConfirm = true;
    final dispatched = <ServiceDelegationPreview>[];
    await tester.pumpWidget(host(service, singleRun: true, onRunDispatched: dispatched.add));
    await tester.pumpAndSettle();
    expect(service.prepares, hasLength(1));
    await tap(tester, 'service-confirm');
    expect(service.confirms, hasLength(1));
    expect(dispatched, isEmpty);
    expect(find.byKey(const ValueKey('owned-service-dialog')), findsOneWidget);
    expect(find.byKey(const ValueKey('service-delivery-unknown')), findsOneWidget);
  });

  testWidgets('opening sends nothing; exact Native review stays secret-free and explicit confirm is one-use', (
    tester,
  ) async {
    final service = FakeDelegation(serviceIntent());
    await tester.pumpWidget(host(service));
    await tester.pumpAndSettle();
    expect(service.prepares, isEmpty);
    expect(service.statuses, isEmpty);
    expect(service.revokes, isEmpty);
    await tap(tester, 'service-prepare');
    expect(service.prepares, hasLength(1));
    expect(service.confirms, isEmpty);
    expect(find.text('PRIVATE_EXTRA_VALUE'), findsNothing);
    expect(find.text(serviceCredential), findsNothing);
    service.pendingConfirm = Completer();
    final confirm = find.byKey(const ValueKey('service-confirm'));
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.tap(confirm);
    await tester.pump();
    expect(service.confirms, hasLength(1));
    expect(service.confirms.single.keys.toSet(), {
      'version',
      'profileId',
      'notificationScopeId',
      'reviewId',
      'policyId',
    });
    service.pendingConfirm!.complete(serviceStatus(service.intent.scope));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('service-confirm')), findsNothing);
  });
  testWidgets('late original prepare is cancelled on original owner after service replacement', (tester) async {
    final old = FakeDelegation(serviceIntent())..pendingPrepare = Completer();
    await tester.pumpWidget(host(old));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('service-prepare')));
    await tester.pump();
    final replacement = FakeDelegation(old.intent);
    await tester.pumpWidget(host(replacement));
    await tester.pump();
    old.pendingPrepare!.complete(servicePreview(old.intent));
    await tester.pumpAndSettle();
    expect(old.cancels, hasLength(1));
    expect(old.cancels.single['notificationScopeId'], old.intent.scope.notificationScopeId);
    expect(replacement.prepares, isEmpty);
    expect(replacement.cancels, isEmpty);
    expect(replacement.confirms, isEmpty);
    expect(find.byKey(const ValueKey('service-confirm')), findsNothing);
  });
  testWidgets('unknown confirmation never re-arms or automatically repeats', (tester) async {
    final service = FakeDelegation(serviceIntent())..loseConfirm = true;
    await tester.pumpWidget(host(service));
    await tester.pumpAndSettle();
    await tap(tester, 'service-prepare');
    await tap(tester, 'service-confirm');
    expect(service.confirms, hasLength(1));
    expect(find.byKey(const ValueKey('service-delivery-unknown')), findsOneWidget);
    expect(find.byKey(const ValueKey('service-confirm')), findsNothing);
    expect(find.byKey(const ValueKey('service-prepare')), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    expect(service.confirms, hasLength(1));
    expect(service.statuses, isEmpty);
  });
  testWidgets('status and offline revoke are explicit and do not depend on connection or run permission', (
    tester,
  ) async {
    final service = FakeDelegation(serviceIntent());
    await tester.pumpWidget(host(service));
    await tester.pumpAndSettle();
    await tap(tester, 'service-status-read');
    expect(service.statuses, hasLength(1));
    expect(service.prepares, isEmpty);
    await tap(tester, 'service-revoke');
    expect(service.revokes, isEmpty);
    await tap(tester, 'service-revoke-confirm');
    expect(service.revokes, hasLength(1));
    expect(service.revokes.single, {
      'version': 1,
      'profileId': serviceProfile,
      'notificationScopeId': service.intent.scope.notificationScopeId,
      'runnerId': serviceRunner,
      'expectedRunnerRevision': 3,
    });
    expect(service.confirms, isEmpty);
    expect(find.byKey(const ValueKey('service-prepare')), findsNothing);
  });
  testWidgets('actual original-lifetime loss denies late review without another read', (tester) async {
    var original = true;
    final service = FakeDelegation(serviceIntent())..pendingPrepare = Completer();
    await tester.pumpWidget(host(service, current: () => original));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('service-prepare')));
    await tester.pump();
    original = false;
    await tester.pumpWidget(const SizedBox.shrink());
    service.pendingPrepare!.complete(servicePreview(service.intent));
    await tester.pumpAndSettle();
    expect(service.cancels, hasLength(1));
    expect(service.confirms, isEmpty);
    expect(service.prepares, hasLength(1));
  });
  testWidgets('RU narrow keyboard layout keeps explicit prepare and status accessible', (tester) async {
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final service = FakeDelegation(serviceIntent());
    await tester.pumpWidget(host(service, locale: const Locale('ru'), scale: 1.5, keyboard: 220));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tap(tester, 'service-prepare');
    expect(service.prepares, hasLength(1));
    expect(find.byKey(const ValueKey('service-confirm')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tap(tester, 'service-status-read');
    expect(service.statuses, hasLength(1));
    expect(tester.takeException(), isNull);
  });
}
