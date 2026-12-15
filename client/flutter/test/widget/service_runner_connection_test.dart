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
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/services/terminal_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/automation_ui_proof.dart';
import '../helpers/test_app.dart' show settle, tapKey;

const _scope = AutomationScope('owned-service-profile', true);
const _identity = 'fd6afef1-3dc9-449c-8d8b-dcaa37477dda';
const _profile = AutomationRunnerProfile(
  id: 'saved-service',
  name: 'Existing service',
  revision: 7,
  readOnly: false,
  configuration: {'kind': 'service_remote', 'host_id': 'saved-host', 'identity_id': _identity},
);

class _Terminal extends Fake implements TerminalService {}

class _Legacy extends Fake
    implements AutomationRunnerService, AutomationRunnerEditingService, AutomationRunnerSetupService {
  final updates = <AutomationJson>[];
  int disconnects = 0;
  int forgets = 0;
  @override
  Future<AutomationRunnerCatalog> runners() async =>
      const AutomationRunnerCatalog(readOnly: false, runners: [_profile]);
  @override
  Future<AutomationRunnerProfile> updateRunner(
    String id, {
    required int revision,
    required String name,
    required AutomationJson configuration,
  }) async {
    expect(id, _profile.id);
    expect(revision, 7);
    updates.add(configuration);
    return _profile;
  }

  @override
  Future<void> disconnectRunner(String id) async {
    disconnects++;
  }

  @override
  Future<void> forgetRunner(String id, {required int revision}) async {
    expect(id, _profile.id);
    expect(revision, 7);
    forgets++;
  }

  @override
  Future<AutomationJson> setupRunner(AutomationJson target, {required String operationId, bool install = false}) =>
      throw StateError('Service metadata must not install an ordinary helper');
  @override
  Future<AutomationJson> connectRunner(String id) => throw StateError('Service metadata must not use legacy connect');
}

class _Service extends _Legacy implements AutomationServiceDelegationService {
  @override
  Future<AutomationJson> prepareServiceDelegation(AutomationJson request) => throw StateError('No delegation on save');
  @override
  Future<AutomationJson> confirmServiceDelegation(AutomationJson request) =>
      throw StateError('No confirmation on save');
  @override
  Future<AutomationJson> cancelServiceDelegation(AutomationJson request) => throw StateError('No cancellation on save');
  @override
  Future<AutomationJson> serviceDelegationStatus(AutomationJson request) => throw StateError('No status on open');
  @override
  Future<AutomationJson> revokeServiceDelegation(AutomationJson request) => throw StateError('No revocation on save');
}

class _FailedRemoval extends _Service {
  @override
  Future<void> forgetRunner(String id, {required int revision}) async {
    throw const AppException(
      AppErrorCode.validation,
      'service_remove_failed',
      reason: AppErrorReason.invalidField,
      args: {'field': 'automation_runner', 'rule': 'service_remove_failed; task=Managed state; rc=2'},
    );
  }
}

class _SlowRemoval extends _Service implements AutomationRunnerSetupOutputService {
  final gate = Completer<void>();
  int cancels = 0;

  @override
  Future<void> forgetRunner(String id, {required int revision}) => gate.future;

  @override
  Future<AutomationJson> runnerSetupOutput(String operationId) async => {
    'lines': ['TASK [Stop and join only this selected original instance]'],
    'done': false,
  };

  @override
  Future<void> cancelRunnerSetup(String operationId) async {
    cancels++;
    if (!gate.isCompleted) gate.completeError(StateError('cancelled'));
  }
}

class _FirstInstall extends _Service {
  _FirstInstall({this.sessionsReady = false});
  final bool sessionsReady;
  final requests = <AutomationJson>[];
  bool created = false;
  AutomationJson? savedConfig;
  @override
  Future<AutomationRunnerCatalog> runners() async =>
      AutomationRunnerCatalog(readOnly: false, runners: created ? [_profile] : []);
  @override
  Future<AutomationJson> setupRunner(AutomationJson target, {required String operationId, bool install = false}) async {
    expect(target['kind'], 'service_remote');
    requests.add({...target, 'install': install});
    return {
      'instances': install ? [_identity] : <String>[],
      'agent_update_available': !install,
      'bundled_installer': true,
      'session_active': sessionsReady || install,
      'session_policy': install ? null : 'linger_disabled',
      'machine': 'x86_64',
      'distribution': 'ubuntu',
      'version': '24.04',
    };
  }

  @override
  Future<AutomationRunnerProfile> createRunner({required String name, required AutomationJson configuration}) async {
    expect(configuration['kind'], 'service_remote');
    expect(configuration['identity_id'], _identity);
    savedConfig = configuration;
    created = true;
    return _profile;
  }
}

class _Synced extends _FirstInstall {
  _Synced(this.host);
  final Host host;
  final response = Completer<AutomationJson>();

  @override
  Future<AutomationRunnerCatalog> runners() async => AutomationRunnerCatalog.fromJson({
    'read_only': false,
    'runners': <AutomationJson>[],
    'synced': [
      {'name': 'Build farm', 'host_id': host.id.value, 'kind': 'service_remote'},
    ],
  });

  @override
  Future<AutomationJson> setupRunner(AutomationJson target, {required String operationId, bool install = false}) {
    expect(install, isFalse);
    requests.add(target);
    return response.future;
  }
}

class _Upgrade extends _Service {
  static const replacement = 'b0324a98-7120-4819-afa6-759151fdde52';
  AutomationRunnerProfile? listed;

  @override
  Future<AutomationRunnerCatalog> runners() async =>
      AutomationRunnerCatalog(readOnly: false, runners: [listed ?? _profile]);

  final created = <AutomationJson>[];
  int installs = 0;

  @override
  Future<AutomationJson> setupRunner(AutomationJson target, {required String operationId, bool install = false}) async {
    if (install) installs++;
    return {
      'instances': [_identity, if (install) replacement],
      'active_instances': [_identity, if (install) replacement],
      'bundled_installer': true,
      'agent_update_available': !install,
      'session_active': true,
      if (install) 'current_instance': replacement,
    };
  }

  @override
  Future<AutomationRunnerProfile> createRunner({required String name, required AutomationJson configuration}) async {
    created.add(configuration);
    return _profile;
  }
}

class _FailedUpgrade extends _Upgrade {
  @override
  Future<AutomationJson> setupRunner(AutomationJson target, {required String operationId, bool install = false}) async {
    if (install) {
      throw const AutomationRunnerSetupFailed('service_install_failed; task=Start automation service; rc=2');
    }
    return super.setupRunner(target, operationId: operationId, install: install);
  }
}

class _SlowUpgrade extends _Upgrade implements AutomationRunnerSetupOutputService {
  final gate = Completer<AutomationJson>();
  @override
  Future<AutomationJson> runnerSetupOutput(String operationId) async => {
    'lines': ['PLAY [Update ConsoleCrypt]', 'TASK [Install reviewed bundle]'],
    'done': false,
  };
  @override
  Future<AutomationJson> setupRunner(AutomationJson target, {required String operationId, bool install = false}) {
    if (install) return gate.future;
    return super.setupRunner(target, operationId: operationId, install: install);
  }
}

Future<void> _open(
  WidgetTester tester,
  _Legacy service, {
  Locale locale = const Locale('en'),
  Host? agentHost,
  List<Host> inventory = const [],
  bool edit = true,
}) async {
  await loadAutomationProofFonts(tester);
  await tester.binding.setSurfaceSize(const Size(820, 760));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        automationScopeProvider.overrideWithValue(_scope),
        automationRunnerServiceProvider.overrideWithValue(service),
        terminalServiceProvider.overrideWithValue(_Terminal()),
        hostsProvider.overrideWith((ref) => Stream.value(inventory)),
      ],
      child: MaterialApp(
        theme: AppTheme.dark(platform: TargetPlatform.linux),
        locale: locale,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
        home: const Scaffold(body: SizedBox()),
      ),
    ),
  );
  unawaited(
    showGlassDialog<void>(
      tester.element(find.byType(Scaffold)),
      builder: (_) => AutomationRunnersDialog(
        scope: _scope,
        service: service,
        initialRunner: edit && agentHost == null ? _profile : null,
        agentHost: agentHost,
      ),
    ),
  );
  await settle(tester);
}

void main() {
  testWidgets('deleting a service runner requires confirmation before server removal', (tester) async {
    final service = _Service();
    await _open(tester, service, edit: false);
    final scrollbar = find.byKey(const ValueKey('automation-runners-scrollbar'));
    final list = tester.widget<ListView>(find.descendant(of: scrollbar, matching: find.byType(ListView)));
    expect(list.padding, const EdgeInsets.only(right: 16));
    final delete = find.byKey(const ValueKey('automation-delete-runner-saved-service'));
    await tester.tap(delete);
    await settle(tester);
    expect(find.text('Delete this Agent from the server?'), findsOneWidget);
    expect(service.disconnects, 0);
    expect(service.forgets, 0);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(service.forgets, 0);
    await tester.tap(delete);
    await settle(tester);
    await tester.tap(find.text('Delete Agent from server'));
    await settle(tester);
    expect(service.disconnects, 1);
    expect(service.forgets, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('service removal errors stay inside the affected runner card', (tester) async {
    await _open(tester, _FailedRemoval(), edit: false);
    await tester.tap(find.byKey(const ValueKey('automation-delete-runner-saved-service')));
    await settle(tester);
    await tester.tap(find.text('Delete Agent from server'));
    await settle(tester);
    final card = find.byKey(const ValueKey('automation-runner-card-saved-service'));
    expect(
      find.descendant(of: card, matching: find.text('service_remove_failed; task=Managed state; rc=2')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('service removal shows live tasks and can cancel a stalled operation', (tester) async {
    final service = _SlowRemoval();
    await _open(tester, service, edit: false);
    await tester.tap(find.byKey(const ValueKey('automation-delete-runner-saved-service')));
    await settle(tester);
    await tester.tap(find.text('Delete Agent from server'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('TASK [Stop and join only this selected original instance]'), findsOneWidget);
    final cancel = find.byKey(const ValueKey('automation-cancel-removal-saved-service'));
    expect(cancel, findsOneWidget);
    await tester.tap(cancel);
    await settle(tester);
    expect(service.cancels, 1);
    expect(cancel, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('updating the agent saves the identity verified by discovery', (tester) async {
    final service = _Upgrade();
    await _open(tester, service);
    await tapKey(tester, 'automation-service-discover');
    expect(
      tester.widget<GlassButton>(find.byKey(const ValueKey('automation-service-install'))).label,
      'Update automation',
    );
    await tapKey(tester, 'automation-service-install');
    expect(find.textContaining('keeps its identity'), findsOneWidget);
    await tapKey(tester, 'confirm-ok');
    await tapKey(tester, 'automation-runner-save');
    expect(service.created, isEmpty);
    expect(service.updates.single['identity_id'], _Upgrade.replacement);
    expect(service.disconnects, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('agent update shows a modal progress window until the actual operation completes', (tester) async {
    final service = _SlowUpgrade();
    await _open(tester, service);
    await tapKey(tester, 'automation-service-discover');
    await tapKey(tester, 'automation-service-install');
    await tapKey(tester, 'confirm-ok');
    await tester.pump();
    expect(find.byKey(const ValueKey('agent-update-progress')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-update-output')), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('TASK [Install reviewed bundle]'), findsOneWidget);
    service.gate.complete({
      'instances': [_identity, _Upgrade.replacement],
      'bundled_installer': true,
      'agent_update_available': false,
      'session_active': true,
      'current_instance': _Upgrade.replacement,
    });
    await settle(tester);
    expect(find.byKey(const ValueKey('agent-update-progress')), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('a failed service update shows only the bounded Ansible task debug', (tester) async {
    await _open(tester, _FailedUpgrade());
    await tapKey(tester, 'automation-service-discover');
    await tapKey(tester, 'automation-service-install');
    await tapKey(tester, 'confirm-ok');
    expect(find.text('service_install_failed; task=Start automation service; rc=2'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  for (final state in ['active', 'stopped', 'missing']) {
    final installed = state != 'missing';
    testWidgets('synced runners need an explicit check before save ($state)', (tester) async {
      final host = Host.create(name: 'Lab', address: 'example.invalid');
      final service = _Synced(host);
      await _open(tester, service, edit: false, inventory: [host]);
      if (state == 'active') await captureAutomationDialog(tester, 'runner-from-device');
      expect(find.text('Build farm'), findsOneWidget);
      expect(service.requests, isEmpty);
      await tester.tap(find.text('Check via SSH'));
      await tester.pump();
      await tester.pump();
      expect(service.requests, [
        {'kind': 'service_remote', 'host_id': host.id.value},
      ]);
      GlassButton save() => tester.widget<GlassButton>(find.byKey(const ValueKey('automation-runner-save')));
      expect(save().onPressed, isNull);
      service.response.complete({
        'instances': [if (installed) _identity],
        if (installed) 'current_instance': _identity,
        'active_instances': [if (state == 'active') _identity],
        'incomplete_installation': !installed,
        'bundled_installer': true,
        'session_active': true,
      });
      await settle(tester);
      expect(service.created, isFalse);
      if (state == 'active') {
        expect(save().onPressed, isNotNull);
        await tapKey(tester, 'automation-runner-save');
        expect(service.created, isTrue);
      } else {
        expect(save().onPressed, isNull);
        if (!installed) expect(find.textContaining('without a registered service'), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('Russian runner settings and installation keep the Ubuntu policy separate on narrow screens', (
    tester,
  ) async {
    final service = _FirstInstall(sessionsReady: true);
    const locale = Locale('ru');
    await _open(tester, service, locale: locale, edit: false);
    expect(find.text("Настройки Runner'ов"), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await _open(
      tester,
      service,
      locale: locale,
      agentHost: Host.create(name: 'Noble', address: 'example.invalid'),
    );
    final policy = find.byKey(const ValueKey('automation-service-ubuntu-policy'));
    final install = find.byKey(const ValueKey('automation-service-install'));
    expect(tester.widget<GlassButton>(install).label, 'Установить агент ConsoleCrypt для автоматизации');
    await captureAutomationDialog(tester, 'runner-agent-install');
    for (final width in [820.0, 390.0]) {
      await tester.binding.setSurfaceSize(Size(width, 820));
      await settle(tester);
      final scroll = find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first;
      await tester.scrollUntilVisible(install, 120, scrollable: scroll);
      await settle(tester);
      expect(tester.getTopLeft(install).dy - tester.getBottomLeft(policy).dy, greaterThanOrEqualTo(12));
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS, TargetPlatform.android}));

  testWidgets('a discovered agent can be added without upgrading it', (tester) async {
    final service = _Upgrade();
    final host = Host.create(name: 'Lab', address: 'example.invalid');
    await _open(tester, service, locale: const Locale('ru'), agentHost: host);
    final add = find.byKey(const ValueKey('automation-runner-save'));
    final update = find.byKey(const ValueKey('automation-service-install'));
    expect(tester.widget<GlassButton>(add).label, "Добавить в список Runner'ов");
    expect(update, findsOneWidget);
    await captureAutomationDialog(tester, 'runner-existing-actions');
    await tester.binding.setSurfaceSize(const Size(390, 820));
    await settle(tester);
    await tester.ensureVisible(add);
    await settle(tester);
    expect(tester.getRect(add).overlaps(tester.getRect(update)), isFalse);
    expect(tester.getTopLeft(update).dy - tester.getBottomLeft(add).dy, greaterThanOrEqualTo(12));
    await tapKey(tester, 'automation-runner-save');
    expect(service.created.single['identity_id'], _identity);
    expect(service.created.single['host_id'], host.id.value);
    expect(service.created.single['agent_current'], isNull);
    expect(service.installs, 0);
    expect(service.disconnects, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS, TargetPlatform.android}));

  testWidgets('a saved agent on the same host is not added twice', (tester) async {
    final host = Host.create(name: 'Lab', address: 'example.invalid');
    final service = _Upgrade()
      ..listed = AutomationRunnerProfile(
        id: 'existing',
        name: 'Lab',
        revision: 1,
        readOnly: false,
        configuration: {'kind': 'service_remote', 'host_id': host.id.value, 'identity_id': _identity},
      );
    await _open(tester, service, locale: const Locale('ru'), agentHost: host);
    final add = tester.widget<GlassButton>(find.byKey(const ValueKey('automation-runner-save')));
    expect(add.label, "Уже в списке Runner'ов");
    expect(add.onPressed, isNull);
    expect(service.created, isEmpty);
    expect(service.installs, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a synced active runner can be saved with its old manifest and no upgrade', (tester) async {
    final host = Host.create(name: 'Lab', address: 'example.invalid');
    final service = _Synced(host);
    await _open(tester, service, edit: false, inventory: [host]);
    await tester.tap(find.text('Check via SSH'));
    service.response.complete({
      'instances': [_identity],
      'active_instances': [_identity],
      'installed_packages': {_identity: 'a' * 64},
      'agent_update_available': true,
      'session_active': true,
    });
    await settle(tester);
    expect(find.byKey(const ValueKey('automation-service-install')), findsOneWidget);
    await tapKey(tester, 'automation-runner-save');
    expect(service.created, isTrue);
    expect(service.requests, hasLength(1));
    expect(service.savedConfig?['agent_manifest_sha256'], 'a' * 64);
    expect(service.savedConfig?['agent_current'], isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a fresh host installs both roles with the bundled package and can save the discovered service', (
    tester,
  ) async {
    final service = _FirstInstall();
    await _open(
      tester,
      service,
      agentHost: Host.create(name: 'Noble', address: 'example.invalid'),
    );
    expect(find.byKey(const ValueKey('automation-service-identity')), findsNothing);
    expect(
      tester.widget<GlassButton>(find.byKey(const ValueKey('automation-service-install'))).label,
      'Install the ConsoleCrypt agent for automation',
    );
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
      expect(service.updates, [
        {'kind': 'service_remote', 'host_id': 'saved-host', 'identity_id': _identity},
      ]);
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
    expect(service.updates, isEmpty);
    expect(service.disconnects, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('old implementation cannot save service metadata', (tester) async {
    final service = _Legacy();
    await _open(tester, service);
    expect(tester.widget<GlassButton>(find.byKey(const ValueKey('automation-runner-save'))).onPressed, isNull);
    expect(service.updates, isEmpty);
    expect(service.disconnects, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
