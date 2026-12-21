import 'dart:async';
import 'dart:typed_data';

import 'package:consolecrypt/app/app.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/bridge/mapping.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/services/session_agent_service.dart';
import 'package:consolecrypt/core/services/terminal_service.dart';
import 'package:consolecrypt/terminal/cli_access_form.dart';
import 'package:consolecrypt/terminal/session_agent_panel.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

class _Agent extends Fake implements TerminalService, SessionAgentService {
  static const profileId = 'test-profile';
  static const approvedId = 'ddccee11234567890123456789012345';
  static const host = <String, dynamic>{
    'id': 'host-a',
    'name': 'staging-web',
    'user': 'test',
    'address': 'staging.example.net',
    'port': 22,
  };
  static const digest =
      'registry.example.org/reports@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
  String? level;
  DateTime? expiresAt;
  Future<Map<String, dynamic>> Function()? readProfile;
  Map<String, Object>? profileFields;
  final additionalHosts = <Map<String, dynamic>>[];
  final plans = <Map<String, dynamic>>[];
  final approvals = <Map<String, dynamic>>[];
  final decisions = <Map<String, Object>>[];
  bool installed = false;
  final automationInstances = <String>[];
  final tasks = <Map<String, dynamic>>[];
  String? policyReason;
  bool denyLinger = false;
  bool large = false;
  bool cliCurrent = true;
  List<String>? deleted;
  String? sessionName;
  Map<String, Object>? preparedTask;
  Map<String, Object>? readTask;
  final offers = <bool>[];
  final operations = <String>[];
  final channels = <TerminalSessionId, StreamController<TerminalEvent>>{};
  final writes = <List<int>>[];
  int connections = 0;
  bool running = true;
  int offlineAttempts = 0;
  Completer<void>? attachGate;
  String? attachRefusal;
  String terminalQuery = '';
  final viewports = <TerminalSessionId, TerminalSize>{};
  TerminalSessionHandle handle({String snapshot = ''}) {
    final id = TerminalSessionId.generate();
    // The channel belongs to this viewer and closes in close(id).
    // ignore: close_sinks
    final events = channels[id] = StreamController<TerminalEvent>();
    events.add(const TerminalStateChanged(SessionConnectionState.connected));
    return TerminalSessionHandle(
      id: id,
      output: Stream.value(Uint8List.fromList((snapshot + terminalQuery).codeUnits)),
      events: events.stream,
    );
  }

  void drop(TerminalSessionId id) {
    channels[id]!
      ..add(const TerminalExited(null))
      ..add(const TerminalStateChanged(SessionConnectionState.disconnected));
  }

  @override
  Future<void> reconnect(TerminalSessionId id) async {
    connections++;
    channels[id]!.add(
      TerminalStateChanged(
        offlineAttempts-- > 0 ? SessionConnectionState.disconnected : SessionConnectionState.connected,
      ),
    );
  }

  @override
  Future<TerminalSessionHandle> open({required ObjectId hostId, required TerminalSize size}) async => handle();
  @override
  Future<void> resize(TerminalSessionId id, TerminalSize size) async => viewports[id] = size;
  @override
  Future<void> write(TerminalSessionId id, Uint8List data) async => writes.add(List.of(data));
  @override
  Future<void> close(TerminalSessionId id) async {
    unawaited(channels.remove(id)?.close());
  }

  @override
  Future<Map<String, dynamic>> sessionAgentAction(
    TerminalSessionId parent,
    String action, [
    Map<String, Object> fields = const {},
  ]) async {
    operations.add(action);
    switch (action) {
      case 'probe':
        return {
          'linux': true,
          'policy': policyReason == null,
          'policy_reason': policyReason,
          'arch': 'aarch64',
          'home': '/home/test',
          'user': 'test',
          'uid': 1000,
          'installed': installed,
          'ansibleInstances': automationInstances,
          'ready': installed,
          'tasks': tasks,
          'large': large,
          'version': 'test',
          'available_version': 'test',
          'session_cli_current': cliCurrent,
          'histories': sessionName == null ? 0 : 1,
          'labels': <String, dynamic>{'demo': sessionName, 'old': 'Previous session'},
          'sessions': [
            if (sessionName != null) <String, dynamic>{'session': 'demo', 'running': running},
            if (sessionName != null) <String, dynamic>{'session': 'old', 'running': false},
          ],
        };
      case 'enable_linger':
        if (denyLinger) throw const AppException(AppErrorCode.validation, 'denied', args: {'rule': 'linger_denied'});
        policyReason = null;
      case 'task_delete':
        deleted = (fields['sessions']! as List).cast<String>();
        tasks.removeWhere((task) => deleted!.contains(task['id']));
      case 'install':
        cliCurrent = true;
        expect(policyReason, isNull);
        installed = true;
      case 'preference':
        large = fields['large']! as bool;
      case 'create':
        sessionName = fields['name']! as String;
        return {'session': 'demo'};
      case 'profile_info':
        expect(parent.value, 'workspace');
        if (readProfile case final read?) return read();
        if (level == null) return {};
        return {
          'profile': profileId,
          'level': additionalHosts.any((h) => h['level'] != level) ? 'mixed' : level,
          'hosts': [
            {...host, 'level': level},
            ...additionalHosts,
          ],
          'expires_at': (expiresAt ?? DateTime.now().add(const Duration(hours: 1))).millisecondsSinceEpoch ~/ 1000,
          'deployment_plans': plans,
          'approved_tasks': approvals,
        };
      case 'profile_create':
        expect(parent.value, 'workspace');
        profileFields = fields;
        level = fields['level'] as String;
      case 'profile_add_hosts':
        expect(parent.value, 'workspace');
        expect(fields['profile'], profileId);
        for (final id in fields['hosts'] as List) {
          additionalHosts.add({
            'id': id,
            'name': 'Reports',
            'address': 'reports.example',
            'user': 'ops',
            'level': fields['level'],
          });
        }
      case 'profile_revoke':
        expect(parent.value, 'workspace');
        expect(fields['profile'], profileId);
        level = null;
        additionalHosts.clear();
      case 'profile_deploy_result':
        return {'run': fields['run'], 'state': 'finished', 'exit_code': 0};
      case 'profile_approve_deploy':
      case 'profile_deny_deploy':
        expect(parent.value, 'workspace');
        decisions.add(fields);
        plans.singleWhere((p) => p['run'] == fields['run'])['state'] = action == 'profile_approve_deploy'
            ? 'started'
            : 'denied';
      case 'profile_approve_batch':
      case 'profile_deny_batch':
        decisions.add(fields);
        for (final plan in plans.where((plan) => plan['batch'] == fields['batch'])) {
          plan['state'] = action == 'profile_approve_batch' ? 'started' : 'denied';
        }
      case 'profile_batch_result':
        return {
          'batch': fields['batch'],
          'results': [
            for (final plan in plans.where((plan) => plan['batch'] == fields['batch']))
              {'host': plan['host'], 'run': plan['run'], 'state': 'finished', 'exit_code': 0},
          ],
        };
      case 'task_prepare':
        expect(parent.value, 'workspace');
        preparedTask = fields;
        approvals.add({'id': approvedId, 'session': 'remote', 'host': 'host-a'});
        return {'run': approvedId, 'session': 'remote', 'host': 'host-a'};
      case 'task_inspect':
        return {'id': fields['session'], 'state': 'finished', 'exit_code': 7, 'output': 'job log', 'truncated': true};
      case 'task_access':
        readTask = fields;
        return {'session': fields['session'], 'access': 'second-mock-capability'};
      default:
        throw StateError('Unexpected operation $action');
    }
    return {};
  }

  @override
  Future<({TerminalSessionHandle handle, String wire})> attachAgentSession(
    TerminalSessionId parent,
    String session, {
    required bool large,
  }) async {
    if (session != 'demo') throw StateError('Unexpected agent session: $session');
    offers.add(large);
    await attachGate?.future;
    if (attachRefusal case final rule?) {
      throw AppException(
        AppErrorCode.validation,
        rule,
        reason: AppErrorReason.invalidField,
        args: {'field': 'session_agent', 'rule': rule},
      );
    }
    return (handle: handle(snapshot: 'snapshot ${offers.length}'), wire: 'CCZ2');
  }
}

void main() {
  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await settle(tester);
  }

  testWidgets('CLI access finds hosts without a terminal, grants a profile and revokes it', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent();
    await pumpApp(tester, backend, overrides: [terminalServiceProvider.overrideWithValue(service)]);
    final scope = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    await tapKey(tester, 'nav-cliAccess');
    expect(tester.widget<GlassButton>(find.widgetWithText(GlassButton, 'Grant access')).onPressed, isNull);
    await enterKey(tester, 'cli-access-host-search', 'staging.example.net');
    await tap(tester, find.descendant(of: find.byType(CliAccessForm), matching: find.text('staging-web')));
    expect(find.text('Selected hosts (1)'), findsOneWidget);
    final duration = find.byKey(const ValueKey('cli-access-duration'));
    expect(tester.widget<DropdownButtonFormField<int>>(duration).initialValue, 15);
    await tap(tester, duration);
    for (final label in ['15 min', '30 min', '1 h', '2 h', '4 h', '8 h', '12 h']) {
      expect(find.text(label), findsWidgets);
    }
    await tap(tester, find.text('12 h').last);
    await tap(tester, find.text('Grant access'));
    expect(service.profileFields, {
      'level': 'read',
      'hosts': [backend.inventory.currentHosts.singleWhere((h) => h.name == 'staging-web').id.value],
      'minutes': 720,
    });
    expect(find.text('test@staging.example.net'), findsOneWidget);
    final grantedHost = find.byKey(const ValueKey('cli-granted-host-host-a'));
    expect(find.descendant(of: grantedHost, matching: find.text('Read')), findsOneWidget);
    expect(find.text('Authorize a CLI task'), findsNothing);
    await tap(tester, find.text('Revoke profile'));
    expect(find.byType(CliAccessForm), findsOneWidget);
    expect(scope.read(terminalTabsProvider).tabs, isEmpty);
    expect(service.operations, isNot(contains('probe')));
  }, variant: TargetPlatformVariant.desktop());

  testWidgets('add a read-only host to an active execute profile', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final reports = Host.create(name: 'Reports', address: 'reports.example');
    final service = _Agent()..level = 'execute';
    await pumpApp(
      tester,
      backend,
      overrides: [
        terminalServiceProvider.overrideWithValue(service),
        hostsProvider.overrideWith((ref) => Stream.value([reports])),
      ],
    );
    await tapKey(tester, 'nav-cliAccess');
    await tap(tester, find.widgetWithText(GlassButton, 'Add host'));
    await enterKey(tester, 'cli-access-host-search', 'reports');
    await tap(tester, find.descendant(of: find.byType(CliAccessForm), matching: find.text('Reports')));
    expect(find.byKey(const ValueKey('cli-access-duration')), findsNothing);
    await tap(tester, find.text('Grant access'));
    expect(find.byType(CliAccessForm), findsNothing);
    expect(find.text('ops@reports.example'), findsOneWidget);
    expect(find.text('test@staging.example.net'), findsOneWidget);
    expect(service.additionalHosts.single['level'], 'read');
    final existing = find.byKey(const ValueKey('cli-granted-host-host-a'));
    final added = find.byKey(ValueKey('cli-granted-host-${reports.id.value}'));
    expect(find.descendant(of: existing, matching: find.text('Read, write and execute')), findsOneWidget);
    expect(find.descendant(of: added, matching: find.text('Read')), findsOneWidget);
    expect(service.level, 'execute');
    final previousReads = service.operations.where((op) => op == 'profile_info').length;
    await tester.pump(const Duration(seconds: 5));
    await settle(tester);
    expect(service.operations.where((op) => op == 'profile_info').length, greaterThan(previousReads));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('CLI profile errors stop loading and only one read survives rebuilds and a user retry', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    setTestLocale(backend, AppLocale.en);
    final service = _Agent()
      ..readProfile = () async =>
          throw const AppException(AppErrorCode.notFound, 'Session closed', reason: AppErrorReason.sessionClosed);
    // Production uses Riverpod's default retry policy for providers without their own policy.
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appServicesProvider.overrideWithValue(backend.services),
          terminalServiceProvider.overrideWithValue(service),
        ],
        child: const ConsoleCryptApp(),
      ),
    );
    await settle(tester);
    await tapKey(tester, 'nav-cliAccess');
    final retry = find.widgetWithText(GlassButton, 'Retry');
    expect(find.text('The session is closed.'), findsOneWidget);
    expect(retry, findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    int reads() => service.operations.where((op) => op == 'profile_info').length;
    expect(reads(), 1);

    final stalled = Completer<Map<String, dynamic>>();
    service.readProfile = () => stalled.future;
    await tap(tester, retry);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await backend.services.settings.updateLocal(backend.services.settings.currentLocal.copyWith(uiFontScale: 1.1));
    await settle(tester);
    expect(reads(), 2);
    await tester.pump(const Duration(seconds: 11));
    await settle(tester);
    expect(find.text('CLI access details took too long to load.'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(retry, findsOneWidget);

    service.readProfile = null;
    await tap(tester, retry);
    expect(find.byType(CliAccessForm), findsOneWidget);
    expect(reads(), 3);
    stalled.complete({'profile': 'old'});
    await settle(tester);
    expect(find.byType(CliAccessForm), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  for (final (locale, label) in [
    (AppLocale.ru, '12 ч'),
    (AppLocale.en, '12 h'),
    (AppLocale.es, '12 h'),
    (AppLocale.zh, '12 小时'),
  ]) {
    testWidgets('profile duration fits the narrow panel in ${locale.name}', (tester) async {
      final backend = testBackend();
      addTearDown(backend.dispose);
      await backend.debugSignInDemoAndUnlock();
      final settings = backend.services.settings;
      await settings.updateLocal(settings.currentLocal.copyWith(uiFontScale: 1.4));
      await pumpApp(tester, backend, locale: locale);
      final context = tester.element(find.byType(Navigator).last);
      unawaited(
        showDialog<void>(
          context: context,
          builder: (_) => Center(
            child: SizedBox(
              width: 240,
              height: 600,
              child: Material(
                child: SingleChildScrollView(
                  child: CliAccessForm(hosts: const [], groups: const [], grant: (_) {}),
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      final duration = find.byKey(const ValueKey('cli-access-duration'));
      await tap(tester, duration);
      await tap(tester, find.text(label).last);
      final control = tester.getRect(duration);
      final text = tester.getRect(find.descendant(of: duration, matching: find.text(label)));
      expect(text.left, greaterThanOrEqualTo(control.left));
      expect(text.right, lessThanOrEqualTo(control.right));
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }

  testWidgets('the expiry label includes the local date across midnight', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day + 1, 0, 15);
    final service = _Agent()
      ..level = 'read'
      ..expiresAt = tomorrow;
    await pumpApp(
      tester,
      backend,
      locale: AppLocale.ru,
      size: const Size(1024, 720),
      overrides: [terminalServiceProvider.overrideWithValue(service)],
    );
    await tapKey(tester, 'nav-cliAccess');
    expect(find.text('Действует до ${DateFormat.yMMMd('ru').add_Hm().format(tomorrow)}'), findsOneWidget);
    await tapKey(tester, 'workspace-tools-close');
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('host search handles 130 hosts, adds nested groups and removes individual entries', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final root = Group.create('Rack A');
    final rack = Group.create('West', parentId: root.id);
    final nodes = [
      for (var i = 1; i <= 130; i++)
        Host.create(
          name: 'node-${i.toString().padLeft(3, '0')}',
          address: '10.0.0.$i',
        ).withGroup(i < 4 ? rack.id : null),
    ];
    final service = _Agent();
    await pumpApp(
      tester,
      backend,
      overrides: [
        terminalServiceProvider.overrideWithValue(service),
        hostsProvider.overrideWith((ref) => Stream.value(nodes)),
        groupsProvider.overrideWith((ref) => Stream.value([root, rack])),
      ],
    );
    await tapKey(tester, 'nav-cliAccess');
    final form = find.byType(CliAccessForm);
    Finder label(String value) => find.descendant(of: form, matching: find.text(value));
    await enterKey(tester, 'cli-access-host-search', 'rack');
    await tap(tester, label('Rack A'));
    expect(label('Selected hosts (3)'), findsOneWidget);
    await tap(tester, find.byTooltip('Remove node-002'));
    expect(label('Selected hosts (2)'), findsOneWidget);
    await enterKey(tester, 'cli-access-host-search', '10.0.0.130');
    expect(label('node-129'), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    await tap(tester, label('Grant access'));
    expect(service.profileFields?['hosts'], [nodes[0].id, nodes[2].id, nodes.last.id]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Docker deployment review shows digest and bound ports before recording a decision', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent()..level = 'execute';
    service.plans.addAll([
      for (final name in ['report', 'metrics'])
        {
          'host': 'host-a',
          'run': name,
          'name': name,
          'image': _Agent.digest,
          'host_port': 9001,
          'container_port': 8000,
          'state': 'pending',
        },
    ]);
    await pumpApp(tester, backend, overrides: [terminalServiceProvider.overrideWithValue(service)]);
    await tapKey(tester, 'nav-cliAccess');
    expect(find.text(_Agent.digest), findsWidgets);
    expect(find.text('127.0.0.1:9001 → 8000/tcp'), findsWidgets);
    expect(service.decisions, isEmpty);
    await tap(tester, find.text('Confirm and deploy').first);
    expect(find.text('Deployment submitted'), findsOneWidget);
    await tap(tester, find.text('Check result').first);
    expect(find.textContaining('Exit code 0'), findsOneWidget);
    await tap(tester, find.text('Decline').first);
    expect(find.text('Declined'), findsOneWidget);
    expect(service.decisions, [
      {'profile': _Agent.profileId, 'host': 'host-a', 'run': 'report'},
      {'profile': _Agent.profileId, 'host': 'host-a', 'run': 'metrics'},
    ]);
    expect(service.offers, isEmpty);
    await tapKey(tester, 'workspace-tools-close');
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('batch review confirms once and reads each host result', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent()..level = 'execute';
    service.additionalHosts.add({
      'id': 'host-b',
      'name': 'Reports',
      'address': 'reports.example',
      'user': 'ops',
      'level': 'execute',
    });
    service.plans.addAll([
      for (final host in ['host-a', 'host-b'])
        {
          'host': host,
          'run': 'run-$host',
          'operation': 'write_file',
          'path': '/tmp/reviewed-script',
          'content': '#!/bin/sh\necho reviewed\n',
          'mode': 448,
          'state': 'pending',
          'batch': 'batch-fixture',
        },
    ]);
    await pumpApp(tester, backend, overrides: [terminalServiceProvider.overrideWithValue(service)]);
    await tapKey(tester, 'nav-cliAccess');
    expect(find.text('Group task · Create file'), findsOneWidget);
    expect(find.textContaining('staging-web'), findsWidgets);
    expect(find.textContaining('Reports'), findsWidgets);
    expect(service.decisions, isEmpty);
    await tap(tester, find.text('Confirm and run on the selected hosts'));
    expect(service.decisions, [
      {'profile': _Agent.profileId, 'batch': 'batch-fixture'},
    ]);
    await tap(tester, find.text('Read group results'));
    expect(find.textContaining('Succeeded'), findsWidgets);
    await tapKey(tester, 'workspace-tools-close');
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('reviews an exact container or maintenance target with its requested action', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent()..level = 'execute';
    const container = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    service.plans.addAll([
      {
        'host': 'host-a',
        'run': 'web',
        'name': 'web',
        'container_id': container,
        'container_action': 'rebind',
        'bind_address': '0.0.0.0',
        'host_port': 14328,
        'container_port': 8000,
        'state': 'pending',
      },
      {'host': 'host-a', 'run': 'logs', 'maintenance_action': 'rotate_logs', 'state': 'pending'},
    ]);
    await pumpApp(tester, backend, overrides: [terminalServiceProvider.overrideWithValue(service)]);
    await tapKey(tester, 'nav-cliAccess');
    expect(find.text(container), findsOneWidget);
    expect(find.text('0.0.0.0:14328 → 8000/tcp'), findsOneWidget);
    expect(find.text('Rotate logs'), findsWidgets);
    expect(service.decisions, isEmpty);
    await tapKey(tester, 'workspace-tools-close');
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('limited approval keeps the SSH tab and uses a public run ID', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final agent = _Agent()
      ..level = 'limited'
      ..installed = true
      ..sessionName = 'Interactive shell';
    await pumpApp(tester, backend, overrides: [terminalServiceProvider.overrideWithValue(agent)]);
    await enterKey(tester, 'hosts-search', 'staging-web');
    await tapKey(tester, 'connect-staging-web');
    final scope = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    final parent = scope.read(terminalTabsProvider).active!;
    await tapKey(tester, 'nav-cliAccess');
    await tap(tester, find.text('Authorize a CLI task'));
    await tap(tester, find.text('Cancel').last);
    expect(agent.preparedTask, isNull);
    await tap(tester, find.text('Authorize a CLI task'));
    await enterKey(tester, 'agent-task-program', '/usr/bin/uptime');
    await tap(tester, find.text('Allow status only'));
    expect(agent.preparedTask, {
      'profile': _Agent.profileId,
      'host': 'host-a',
      'argv': ['/usr/bin/uptime'],
      'cwd': '',
      'output': false,
    });
    expect(scope.read(terminalTabsProvider).active, same(parent));
    expect(scope.read(terminalTabsProvider).tabs, [parent]);
    expect(agent.offers, isEmpty);
    expect(find.text(_Agent.approvedId), findsWidgets);
    expect(agent.operations, isNot(contains('task_launch')));
    await tapKey(tester, 'nav-agent');
    await tapKey(tester, 'agent-tasks-view');
    expect(find.text('Authorize a CLI task'), findsNothing);
    expect(find.text('AI proposals'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('agent offers an update above tasks and only deletes confirmed finished selections', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    const done = 'aabbccddeeff00112233445566778899';
    const failed = 'babbccddeeff00112233445566778899';
    const live = 'cabbccddeeff00112233445566778899';
    final agent = _Agent()
      ..installed = true
      ..cliCurrent = false;
    agent.tasks.addAll([
      {'id': done, 'label': 'hostname', 'state': 'finished', 'exit_code': 0},
      {'id': failed, 'label': 'uptime', 'state': 'failed'},
      {'id': live, 'label': 'work', 'state': 'running'},
    ]);
    await pumpApp(
      tester,
      backend,
      size: const Size(1440, 900),
      overrides: [terminalServiceProvider.overrideWithValue(agent)],
    );
    await enterKey(tester, 'hosts-search', 'staging-web');
    await tapKey(tester, 'connect-staging-web');
    await tapKey(tester, 'nav-agent');
    expect(find.text('Update agent'), findsOneWidget);
    await tapKey(tester, 'agent-update');
    await tapKey(tester, 'confirm-ok');
    expect(agent.operations, contains('install'));
    expect(find.text('Update agent'), findsNothing);
    expect(find.byType(Checkbox), findsNothing);
    await tapKey(tester, 'agent-task-select');
    expect(tester.widget<Checkbox>(find.byKey(const ValueKey('agent-check-$live'))).onChanged, isNull);
    await tapKey(tester, 'agent-task-$done');
    await tapKey(tester, 'agent-task-delete');
    await tapKey(tester, 'confirm-cancel');
    expect(agent.deleted, isNull);
    await tapKey(tester, 'agent-task-delete');
    await tapKey(tester, 'confirm-ok');
    expect(agent.deleted, [done]);
    expect(find.byKey(const ValueKey('agent-task-$done')), findsNothing);
    agent.tasks.add({'id': done, 'label': 'again', 'state': 'expired'});
    await tester.tap(find.byTooltip('Refresh').last);
    await settle(tester);
    await tapKey(tester, 'agent-task-select');
    await tapKey(tester, 'agent-task-select-all');
    expect(find.text('Delete (2)'), findsOneWidget);
    await tapKey(tester, 'agent-task-delete');
    await tapKey(tester, 'confirm-ok');
    expect(agent.deleted, unorderedEquals([failed, done]));
    expect(agent.tasks.single['id'], live);
    expect(tester.takeException(), isNull);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS}));

  testWidgets('empty host guides session creation; history opens without issuing CLI access', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final agent = _Agent()..installed = true;
    await pumpApp(
      tester,
      backend,
      size: const Size(1600, 1000),
      overrides: [terminalServiceProvider.overrideWithValue(agent)],
    );
    await enterKey(tester, 'hosts-search', 'staging-web');
    await tapKey(tester, 'connect-staging-web');
    await tapKey(tester, 'nav-agent');
    expect(find.byKey(const ValueKey('agent-new-session')), findsOneWidget);
    expect(find.text('AI proposals'), findsNothing);
    expect(find.text('Authorize a CLI task'), findsNothing);
    expect(find.text('Find a task by ID'), findsNothing);
    const id = 'aabbccddeeff00112233445566778899';
    agent.tasks.add({'id': id, 'label': 'hostname', 'state': 'finished', 'exit_code': 7});
    await tester.tap(find.byTooltip('Refresh').last);
    await settle(tester);
    final row = find.byKey(const ValueKey('agent-task-$id'));
    expect(find.descendant(of: row, matching: find.textContaining('Exit code 7')), findsOneWidget);
    await tester.ensureVisible(row);
    await tester.tap(row);
    await settle(tester);
    expect(find.text('job log'), findsOneWidget);
    expect(find.text('Showing the end of the output'), findsOneWidget);
    expect(agent.readTask, isNull);
    expect(agent.operations, isNot(contains('task_launch')));
    await tester.tap(find.text('CLI access'));
    await settle(tester);
    await tester.tap(find.text('Allow status only'));
    await settle(tester);
    expect(agent.readTask, {'session': id, 'output': false});
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets('SSH recovery reuses the tab, and a fresh workspace restores only the saved agent ID', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent()
      ..installed = true
      ..sessionName = 'Build job';
    Future<ProviderContainer> launch() async {
      await pumpApp(tester, backend, overrides: [terminalServiceProvider.overrideWithValue(service)]);
      final scope = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
      scope.read(routerProvider).go(AppRoutes.terminal);
      await settle(tester);
      return scope;
    }

    var scope = await launch();
    var tabs = scope.read(terminalTabsProvider.notifier);
    final host = backend.inventory.currentHosts.first;
    final parent = await tabs.open(host);
    await settle(tester);
    await tabs.attachAgent(parent, 'demo', label: 'Build job', large: true);
    await settle(tester);
    final child = scope.read(terminalTabsProvider).active!;
    final initialHandle = child.sessionId;
    service.offlineAttempts = 1;
    service.drop(parent.sessionId);
    service.drop(initialHandle);
    await tester.pump();
    expect(child.state, SessionConnectionState.reconnecting);
    tabs.runInTab(child, 'must-not-replay');
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(seconds: 8));
    }
    expect(service.connections, 2);
    expect(scope.read(terminalTabsProvider).active, same(child));
    expect(child.sessionId, isNot(initialHandle));
    expect(child.isConnected, isTrue);
    expect(child.terminal.buffer.getText(), contains('snapshot 2'));
    expect(child.terminal.buffer.getText(), isNot(contains('snapshot 1')));
    expect(service.writes, isEmpty);
    expect(service.offers, [true, true]);

    service.channels[parent.sessionId]!.add(
      const TerminalStateChanged(
        SessionConnectionState.disconnected,
        retryable: false,
        message: 'SSH authentication failed',
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 40));
    expect(child.state, SessionConnectionState.disconnected);
    expect(child.message, 'SSH authentication failed');
    expect(service.connections, 2);

    final settings = backend.services.settings;
    final persisted = localSettingsToJson(settings.currentLocal);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(service.channels, isEmpty);
    await settings.updateLocal(localSettingsFromJson(persisted));
    scope = await launch();
    expect(scope.read(terminalTabsProvider).tabs, isEmpty);
    await tester.tap(find.byKey(const ValueKey('restore-agent-tab')));
    await settle(tester);
    await tester.pump(const Duration(seconds: 2));
    await settle(tester);
    final restored = scope.read(terminalTabsProvider).active!;
    expect(restored.agentSession, 'demo');
    expect(restored.customTitle, 'Build job');
    expect(restored.terminal.buffer.getText(), contains('snapshot 3'));
    expect(service.operations.every((op) => op == 'probe'), isTrue);
    expect(service.offers, [true, true, true]);
    expect(find.byKey(const ValueKey('restore-agent-tab')), findsNothing);

    service.running = false;
    service.drop(restored.sessionId);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await settle(tester);
    expect(restored.exited, isTrue);
    expect(settings.currentLocal.agentTabs, isEmpty);
    expect(service.offers.length, 3);
    tabs = scope.read(terminalTabsProvider.notifier);
    await tabs.close(restored);
    expect(tester.takeException(), isNull);
  });

  testWidgets('two SSH connections can open the same session and detach independently', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent()
      ..installed = true
      ..sessionName = 'Build job';
    await pumpApp(tester, backend, overrides: [terminalServiceProvider.overrideWithValue(service)]);
    final scope = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    final tabs = scope.read(terminalTabsProvider.notifier);
    final host = backend.inventory.currentHosts.first;
    scope.read(routerProvider).go(AppRoutes.terminal);
    final firstParent = await tabs.open(host);
    await settle(tester);
    await tabs.attachAgent(firstParent, 'demo', label: 'Build job', large: false);
    await settle(tester);
    final first = scope.read(terminalTabsProvider).active!;
    final secondParent = await tabs.open(host);
    await settle(tester);
    await tapKey(
      tester,
      find.byKey(const ValueKey('terminal-tool-agent')).evaluate().isNotEmpty ? 'terminal-tool-agent' : 'nav-agent',
    );
    final card = find.byKey(const ValueKey('agent-card-demo'));
    final open = find.descendant(of: card, matching: find.text('Open'));

    service.attachRefusal = 'another viewer is attached';
    await tap(tester, open);
    expect(find.textContaining('one connection at a time'), findsOneWidget);
    expect(scope.read(terminalTabsProvider).active, same(secondParent));
    expect(service.channels, contains(first.sessionId));

    service.attachRefusal = null;
    await tap(tester, open);
    final second = scope.read(terminalTabsProvider).active!;
    expect(second.agentSession, first.agentSession);
    expect(second.sessionId, isNot(first.sessionId));
    expect(service.channels, contains(first.sessionId));
    await tap(tester, find.descendant(of: card, matching: find.text('End session')));
    expect(find.textContaining('close on all devices'), findsOneWidget);
    await tapKey(tester, 'confirm-cancel');

    service.attachRefusal = 'session viewer limit reached';
    service.drop(second.sessionId);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await settle(tester);
    expect(second.state, SessionConnectionState.reconnecting);
    expect(find.textContaining('reached its connection limit'), findsOneWidget);
    expect(service.channels, contains(first.sessionId));
    service.attachRefusal = null;
    await tester.pump(const Duration(seconds: 4));
    await settle(tester);
    expect(second.isConnected, isTrue);
    expect(find.textContaining('reached its connection limit'), findsNothing);

    await tabs.detachChildSession(second);
    await settle(tester);
    expect(scope.read(terminalTabsProvider).active, same(secondParent));
    expect(scope.read(terminalTabsProvider).tabs, contains(first));
    expect(service.channels.keys, unorderedEquals([first.sessionId, firstParent.sessionId, secondParent.sessionId]));
    expect(service.operations, isNot(contains('close')));
    expect(backend.services.settings.currentLocal.agentTabs, isNotEmpty);
  }, variant: allClientPlatforms);

  testWidgets('an attached viewer reports its own pane size and leaves device replies to the server', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent()
      ..installed = true
      ..sessionName = 'Build job'
      ..terminalQuery = '\x1b[06n';
    await pumpApp(tester, backend, overrides: [terminalServiceProvider.overrideWithValue(service)]);
    final scope = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    final tabs = scope.read(terminalTabsProvider.notifier);
    scope.read(routerProvider).go(AppRoutes.terminal);
    final parent = await tabs.open(backend.inventory.currentHosts.first);
    await settle(tester);
    // A plain SSH terminal still answers the device status request.
    expect(String.fromCharCodes(service.writes.single), matches(r'^\x1b\[\d+;\d+R$'));
    service.writes.clear();
    await tabs.attachAgent(parent, 'demo', label: 'Build job', large: false);
    await settle(tester);
    final viewer = scope.read(terminalTabsProvider).active!;
    final initial = service.viewports[viewer.sessionId];
    expect(initial, TerminalSize(viewer.terminal.viewWidth, viewer.terminal.viewHeight));
    tester.view.physicalSize = const Size(1400, 900);
    await settle(tester);
    expect(service.viewports[viewer.sessionId], TerminalSize(viewer.terminal.viewWidth, viewer.terminal.viewHeight));
    expect(service.viewports[viewer.sessionId], isNot(initial));
    expect(service.writes, isEmpty);
    viewer.terminal.textInput('pwd');
    await settle(tester);
    expect(String.fromCharCodes(service.writes.single), 'pwd');
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS, TargetPlatform.windows}));

  testWidgets('closing a tab during reattachment disposes the late viewer and forgets the bookmark', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent()
      ..installed = true
      ..sessionName = 'Build job';
    await pumpApp(tester, backend, overrides: [terminalServiceProvider.overrideWithValue(service)]);
    final scope = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    final tabs = scope.read(terminalTabsProvider.notifier);
    final parent = await tabs.open(backend.inventory.currentHosts.first);
    await settle(tester);
    await tabs.attachAgent(parent, 'demo', label: 'Build job', large: false);
    await settle(tester);
    final child = scope.read(terminalTabsProvider).active!;
    service.attachGate = Completer<void>();
    service.drop(child.sessionId);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(service.offers.length, 2);
    await tabs.close(child);
    service.attachGate!.complete();
    await settle(tester);
    expect(service.channels.keys, [parent.sessionId]);
    expect(backend.services.settings.currentLocal.agentTabs, isEmpty);
    expect(scope.read(terminalTabsProvider).tabs, [parent]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a narrow agent panel keeps session controls and adjacent cards apart', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent()
      ..installed = true
      ..automationInstances.add('fd6afef1-3dc9-449c-8d8b-dcaa37477dda')
      ..sessionName = 'Production database migration from the weekend backup';
    await pumpApp(
      tester,
      backend,
      size: const Size(1200, 900),
      overrides: [terminalServiceProvider.overrideWithValue(service)],
    );
    await enterKey(tester, 'hosts-search', 'staging-web');
    await tapKey(tester, 'connect-staging-web');
    final navigator = tester.state<NavigatorState>(find.byType(Navigator).first);
    final context = navigator.overlay!.context;
    final parent = ProviderScope.containerOf(context).read(terminalTabsProvider).active!;
    showDialog<void>(
      context: context,
      builder: (context) => Center(
        child: SizedBox(
          width: 240,
          height: 680,
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.5)),
            child: SessionAgentPanel(parent: parent),
          ),
        ),
      ),
    );
    await settle(tester);
    expect(tester.getSize(find.byType(SessionAgentPanel)).width, 240);
    final live = find.byKey(const ValueKey('agent-card-demo'));
    final ended = find.byKey(const ValueKey('agent-card-old'));
    final open = find.descendant(of: live, matching: find.widgetWithText(OutlinedButton, 'Open'));
    final stop = find.descendant(of: live, matching: find.widgetWithText(TextButton, 'End session'));
    final openBounds = tester.getRect(open);
    final stopBounds = tester.getRect(stop);
    expect(openBounds.overlaps(stopBounds), isFalse);
    final bounds = tester.getRect(live);
    for (final button in [openBounds, stopBounds]) {
      expect(button.left, greaterThanOrEqualTo(bounds.left));
      expect(button.right, lessThanOrEqualTo(bounds.right));
      expect(button.bottom, lessThanOrEqualTo(bounds.bottom));
    }
    expect(bounds.bottom, lessThan(tester.getRect(ended).top));
    expect(find.descendant(of: ended, matching: find.text('Remove from list')), findsOneWidget);
    await tapKey(tester, 'agent-tasks-view');
    expect(find.text('Ansible Runner'), findsNothing);
    expect(find.text('Automation settings'), findsNothing);
    expect(find.text('AI proposals'), findsNothing);
    expect(find.text('Authorize a CLI task'), findsNothing);
    expect(find.text('Find a task by ID'), findsOneWidget);
    await tap(tester, find.text('Agent settings'));
    expect(find.text('Automation settings'), findsOneWidget);
    expect(tester.takeException(), isNull);
    navigator.pop();
    await settle(tester);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets('install, detach and return to the same agent session with negotiated output', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent()..policyReason = 'linger_disabled';
    await pumpApp(
      tester,
      backend,
      size: const Size(1600, 1000),
      overrides: [terminalServiceProvider.overrideWithValue(service)],
    );
    await enterKey(tester, 'hosts-search', 'staging-web');
    await tapKey(tester, 'connect-staging-web');
    await tapKey(tester, 'nav-agent');
    final container = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    final root = container.read(terminalTabsProvider).active!;
    Future<void> tapText(String text) async {
      final match = find.text(text);
      await tester.ensureVisible(match.first);
      await tester.tap(match.first);
      await settle(tester);
    }

    final install = find.widgetWithText(FilledButton, 'Install SSH sessions only');
    expect(tester.widget<FilledButton>(install).onPressed, isNotNull);
    service.policyReason = 'user_manager_unavailable';
    await tester.tap(find.byTooltip('Refresh').last);
    await settle(tester);
    expect(find.text(r'systemctl status "user@$(id -u).service"'), findsOneWidget);
    expect(tester.widget<FilledButton>(install).onPressed, isNull);
    service.policyReason = 'linger_disabled';
    await tester.tap(find.byTooltip('Refresh').last);
    await settle(tester);
    expect(tester.widget<FilledButton>(install).onPressed, isNotNull);
    await tapText('Install SSH sessions only');
    expect(find.textContaining('other services'), findsOneWidget);
    await tapKey(tester, 'confirm-cancel');
    expect(service.installed, isFalse);
    expect(service.operations.contains('enable_linger'), isFalse);
    service.denyLinger = true;
    await tapText('Install SSH sessions only');
    await tapKey(tester, 'confirm-ok');
    expect(find.text('loginctl enable-linger 1000'), findsOneWidget);
    expect(service.operations.contains('install'), isFalse);
    service.denyLinger = false;
    await tapText('Install SSH sessions only');
    await tapKey(tester, 'confirm-ok');
    final plus = find.byTooltip('New session');
    final refresh = find.byTooltip('Refresh').last;
    expect(find.text('New session'), findsNothing);
    expect(tester.getCenter(plus).dy, tester.getCenter(refresh).dy);
    expect(tester.getRect(plus).right, lessThanOrEqualTo(tester.getRect(refresh).left));
    final newSession = find.byKey(const ValueKey('agent-new-session'));
    final glyph = find.descendant(of: newSession, matching: find.byIcon(Icons.add_rounded));
    final surface = find.descendant(of: newSession, matching: find.byType(Material));
    final settings = backend.services.settings;
    for (final (mode, accent) in [(AppThemeMode.light, 0x983557), (AppThemeMode.dark, 0x73CDA9)]) {
      await settings.updateLocal(settings.currentLocal.copyWith(themeMode: mode, uiAccentColor: accent));
      await settle(tester);
      final context = tester.element(glyph);
      expect(IconTheme.of(context).color, GlassTokens.of(context).palette.accent);
      expect(tester.widget<Material>(surface.first).color?.a ?? 0, 0);
    }
    await tapKey(tester, 'agent-new-session');
    await enterKey(tester, 'text-input-dialog-field', 'Build job');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    final first = container.read(terminalTabsProvider).active!;
    expect(first.sshParent, same(root));
    expect(first.displayTitle, 'Build job');
    expect(service.offers, [false]);
    expect(find.textContaining('KiB'), findsNothing);
    expect(find.text('Open here'), findsOneWidget);
    final selectedCard = find.byKey(const ValueKey('agent-card-demo'));
    final endedCard = find.byKey(const ValueKey('agent-card-old'));
    expect(tester.getRect(selectedCard).bottom, lessThan(tester.getRect(endedCard).top));
    final selectedSurface = tester.widget<Material>(
      find.descendant(of: selectedCard, matching: find.byType(Material)).first,
    );
    final endedSurface = tester.widget<Material>(find.descendant(of: endedCard, matching: find.byType(Material)).first);
    expect(selectedSurface.color, isNot(endedSurface.color));
    expect(tester.widget<Semantics>(selectedCard).properties.selected, isTrue);
    await tapText('Agent settings');
    final remove = tester.widget<TextButton>(find.widgetWithText(TextButton, 'Remove SSH session support'));
    expect(remove.onPressed, isNull);
    await tapText('Leave running');
    expect(container.read(terminalTabsProvider).active, same(root));
    expect(find.text('Running'), findsOneWidget);
    if (find.text('Large output').evaluate().isEmpty) await tapText('Agent settings');
    await tapText('Large output');
    expect(service.large, isTrue);
    await tapText('Open');
    expect(service.offers, [false, true]);
    if (find.text('Large output').evaluate().isEmpty) await tapText('Agent settings');
    expect(find.text('The server uses standard output mode for this session.'), findsOneWidget);
    expect(find.textContaining('KiB'), findsNothing);
    await container.read(terminalTabsProvider.notifier).close(root);
    await settle(tester);
    expect(container.read(terminalTabsProvider).tabs, isEmpty);
    expect(service.sessionName, 'Build job');
    expect(service.operations.where((op) => op == 'create').length, 1);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));
}
