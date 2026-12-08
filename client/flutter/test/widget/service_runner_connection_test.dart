import 'dart:async';

import 'package:consolecrypt/app/theme.dart';
import 'package:consolecrypt/automation/automation_providers.dart';
import 'package:consolecrypt/automation/automation_runners_dialog.dart';
import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/automation/automation_service_delegation_service.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/host.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/terminal_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/automation_ui_proof.dart';
import '../helpers/test_app.dart' show settle, tapKey;

const _scope = AutomationScope('owned-service-profile', true);
const _identity = 'fd6afef1-3dc9-449c-8d8b-dcaa37477dda';
const _profile = AutomationRunnerProfile(
  id: 'saved-service', name: 'Existing service', revision: 7, readOnly: false,
  configuration: {'kind': 'service_remote', 'host_id': 'saved-host', 'identity_id': _identity},
);

class _Terminal extends Fake implements TerminalService {}

class _Legacy extends Fake implements AutomationRunnerService, AutomationRunnerEditingService,
    AutomationRunnerSetupService {
  final updates = <AutomationJson>[];
  int disconnects = 0;
  @override
  Future<AutomationRunnerCatalog> runners() async =>
      const AutomationRunnerCatalog(readOnly: false, runners: [_profile]);
  @override
  Future<AutomationRunnerProfile> updateRunner(String id, {
    required int revision, required String name, required AutomationJson configuration,
  }) async {
    expect(id, _profile.id); expect(revision, 7);
    updates.add(configuration);
    return _profile;
  }
  @override
  Future<void> disconnectRunner(String id) async { disconnects++; }
  @override
  Future<AutomationJson> setupRunner(AutomationJson target, {required String operationId, bool install = false}) =>
      throw StateError('Service metadata must not install an ordinary helper');
  @override
  Future<AutomationJson> connectRunner(String id) =>
      throw StateError('Service metadata must not use legacy connect');
}

class _Service extends _Legacy implements AutomationServiceDelegationService {
  @override
  Future<AutomationJson> prepareServiceDelegation(AutomationJson request) => throw StateError('No delegation on save');
  @override
  Future<AutomationJson> confirmServiceDelegation(AutomationJson request) => throw StateError('No confirmation on save');
  @override
  Future<AutomationJson> cancelServiceDelegation(AutomationJson request) => throw StateError('No cancellation on save');
  @override
  Future<AutomationJson> serviceDelegationStatus(AutomationJson request) => throw StateError('No status on open');
  @override
  Future<AutomationJson> revokeServiceDelegation(AutomationJson request) => throw StateError('No revocation on save');
}

class _FirstInstall extends _Service {
  final requests = <AutomationJson>[];
  bool created = false;
  @override
  Future<AutomationRunnerCatalog> runners() async =>
      AutomationRunnerCatalog(readOnly: false, runners: created ? [_profile] : []);
  @override
  Future<AutomationJson> setupRunner(AutomationJson target, {required String operationId, bool install = false}) async {
    expect(target['kind'], 'service_remote');
    requests.add({...target, 'install': install});
    return {'instances': install ? [_identity] : [], 'bundled_installer': true,
      'session_active': install, 'session_policy': install ? null : 'linger_disabled',
      'machine': 'x86_64', 'distribution': 'ubuntu', 'version': '24.04'};
  }
  @override
  Future<AutomationRunnerProfile> createRunner({required String name, required AutomationJson configuration}) async {
    expect(configuration['kind'], 'service_remote');
    expect(configuration['identity_id'], _identity);
    created = true;
    return _profile;
  }
}

class _Upgrade extends _Service {
  static const replacement = 'b0324a98-7120-4819-afa6-759151fdde52';
  final created = <AutomationJson>[];

  @override
  Future<AutomationJson> setupRunner(AutomationJson target, {required String operationId, bool install = false}) async =>
      {
        'instances': [_identity, if (install) replacement],
        'bundled_installer': true,
        'agent_update_available': !install,
        'session_active': true,
        if (install) 'current_instance': replacement,
      };

  @override
  Future<AutomationRunnerProfile> createRunner({required String name, required AutomationJson configuration}) async {
    created.add(configuration);
    return _profile;
  }
}

Future<void> _open(WidgetTester tester, _Legacy service, {Locale locale = const Locale('en'), Host? agentHost}) async {
  await loadAutomationProofFonts(tester);
  await tester.binding.setSurfaceSize(const Size(820, 760));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(ProviderScope(
    overrides: [
      automationScopeProvider.overrideWithValue(_scope),
      automationRunnerServiceProvider.overrideWithValue(service),
      terminalServiceProvider.overrideWithValue(_Terminal()),
      hostsProvider.overrideWith((ref) => Stream.value([])),
    ],
    child: MaterialApp(
      theme: AppTheme.dark(platform: TargetPlatform.linux), locale: locale,
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: const [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
      home: const Scaffold(body: SizedBox()),
    ),
  ));
  unawaited(showGlassDialog<void>(tester.element(find.byType(Scaffold)),
    builder: (_) => AutomationRunnersDialog(scope: _scope, service: service,
      initialRunner: agentHost == null ? _profile : null, agentHost: agentHost)));
  await settle(tester);
}

void main() {
  testWidgets('updating the agent keeps the original runner for its scheduled jobs', (tester) async {
    final service = _Upgrade();
    await _open(tester, service);
    await tapKey(tester, 'automation-service-discover');
    await tapKey(tester, 'automation-service-install');
    expect(find.textContaining('original instance'), findsOneWidget);
    await tapKey(tester, 'confirm-ok');
    await tapKey(tester, 'automation-runner-save');
    expect(service.created.single['identity_id'], _Upgrade.replacement);
    expect(service.updates, isEmpty);
    expect(service.disconnects, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('a fresh host installs both roles with the bundled package and can save the discovered service', (tester) async {
    final service = _FirstInstall();
    await _open(tester, service, agentHost: Host.create(name: 'Noble', address: 'example.invalid'));
    expect(find.byKey(const ValueKey('automation-service-identity')), findsNothing);
    final policy = find.byKey(const ValueKey('automation-service-ubuntu-policy'));
    expect(tester.widget<CheckboxListTile>(policy).value, isFalse);
    await tester.ensureVisible(policy);
    await tester.tap(policy);
    await tester.pump();
    expect(tester.widget<CheckboxListTile>(policy).value, isTrue);
    await tapKey(tester, 'automation-service-install');
    expect(service.requests.length, 1);
    expect(find.textContaining('after logout'), findsOneWidget);
    await tapKey(tester, 'confirm-ok');
    expect(service.requests.last['install'], isTrue);
    expect(service.requests.last['allow_session_linger'], isTrue);
    expect(service.requests.last['allow_ubuntu_bwrap_profile'], isTrue);
    expect(find.textContaining(_identity), findsOneWidget);
    expect(find.byKey(const ValueKey('automation-service-install')), findsNothing);
    await tapKey(tester, 'automation-runner-save');
    expect(service.created, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  for (final locale in [const Locale('en'), const Locale('ru')]) {
    testWidgets('service metadata saves fixed connection only: ${locale.languageCode}', (tester) async {
      final service = _Service();
      await _open(tester, service, locale: locale);
      expect(find.byKey(const ValueKey('automation-service-identity')), findsOneWidget);
      expect(find.byKey(const ValueKey('automation-detect-runner')), findsNothing);
      final save = tester.widget<GlassButton>(find.byKey(const ValueKey('automation-runner-save')));
      expect(save.onPressed, isNotNull);
      await tapKey(tester, 'automation-runner-save');
      expect(service.disconnects, 1);
      expect(service.updates, [{'kind': 'service_remote', 'host_id': 'saved-host', 'identity_id': _identity}]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('invalid or nil identity cannot save or invoke Native', (tester) async {
    final service = _Service();
    await _open(tester, service);
    for (final value in ['', 'not-a-uuid', '00000000-0000-0000-0000-000000000000', _identity.toUpperCase()]) {
      await tester.enterText(find.byKey(const ValueKey('automation-service-identity')), value);
      await tester.pump();
      expect(tester.widget<GlassButton>(find.byKey(const ValueKey('automation-runner-save'))).onPressed, isNull);
    }
    expect(service.updates, isEmpty); expect(service.disconnects, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('old implementation cannot save service metadata', (tester) async {
    final service = _Legacy();
    await _open(tester, service);
    expect(tester.widget<GlassButton>(find.byKey(const ValueKey('automation-runner-save'))).onPressed, isNull);
    expect(service.updates, isEmpty); expect(service.disconnects, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
