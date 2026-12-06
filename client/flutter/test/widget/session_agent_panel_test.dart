import 'dart:async';
import 'dart:typed_data';

import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/bridge/mapping.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/services/session_agent_service.dart';
import 'package:consolecrypt/core/services/terminal_service.dart';
import 'package:consolecrypt/terminal/session_agent_panel.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

class _Agent extends Fake implements TerminalService, SessionAgentService {
  static const proposalId = 'c0ffee1234567890c0ffee1234567890';
  static const proposedArgv = ['/usr/bin/printf', '%s', 'a b', '', 'line\nnext', '\u202e'];
  Map<String, Object>? profileFields;
  bool installed = false;
  final tasks = <Map<String, dynamic>>[];
  String? policyReason;
  bool denyLinger = false;
  bool large = false;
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
  TerminalSessionHandle handle({String snapshot = ''}) {
    final id = TerminalSessionId.generate();
    // The channel belongs to this viewer and closes in close(id).
    // ignore: close_sinks
    final events = channels[id] = StreamController<TerminalEvent>();
    events.add(const TerminalStateChanged(SessionConnectionState.connected));
    return TerminalSessionHandle(
      id: id,
      output: Stream.value(Uint8List.fromList(snapshot.codeUnits)),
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
  Future<void> resize(TerminalSessionId id, TerminalSize size) async {}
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
          'ready': installed,
          'tasks': tasks,
          'large': large,
          'version': 'test',
          'available_version': 'test',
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
      case 'install':
        expect(policyReason, isNull);
        installed = true;
      case 'preference':
        large = fields['large']! as bool;
      case 'create':
        sessionName = fields['name']! as String;
        return {'session': 'demo'};
      case 'profile_info':
        return {};
      case 'profile_create':
        profileFields = fields;
      case 'task_prepare':
        preparedTask = fields;
        sessionName = 'uptime';
        return {'session': fields['proposal'] ?? 'demo', 'access': 'mock-capability'};
      case 'task_proposals':
        return {
          'proposals': [
            <String, dynamic>{'id': proposalId, 'argv': proposedArgv, 'cwd': '/tmp'},
          ],
        };
      case 'task_launch':
        expect(offers, isNotEmpty);
        expect(fields, {'session': proposalId, 'access': 'mock-capability'});
        return {'id': proposalId, 'state': 'queued'};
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
    if (session != 'demo' && session != proposalId) throw StateError('Unexpected agent session: $session');
    offers.add(large);
    await attachGate?.future;
    return (handle: handle(snapshot: 'snapshot ${offers.length}'), wire: 'CCZ2');
  }
}

void main() {
  testWidgets('temporary profile approves only selected hosts and removes actions above the chosen level', (
    tester,
  ) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final agent = _Agent()
      ..installed = true
      ..sessionName = 'Interactive shell';
    await pumpApp(
      tester,
      backend,
      size: const Size(1600, 1000),
      overrides: [terminalServiceProvider.overrideWithValue(agent)],
    );
    await enterKey(tester, 'hosts-search', 'staging-web');
    await tapKey(tester, 'connect-staging-web');
    await tapKey(tester, 'nav-agent');
    await tapKey(tester, 'agent-tasks-view');
    Future<void> tap(Finder item) async {
      await tester.ensureVisible(item);
      await tester.tap(item);
      await settle(tester);
    }

    await tap(find.text('Temporary CLI access'));
    final dialog = find.byType(GlassDialog);
    Finder label(String text) => find.descendant(of: dialog, matching: find.text(text));
    expect(tester.widget<GlassButton>(find.widgetWithText(GlassButton, 'Grant access')).onPressed, isNull);
    await tap(label('staging-web'));
    await tap(label('Read, write and execute'));
    await tap(label('Start nginx'));
    await tap(label('Read'));
    expect(label('Start nginx'), findsNothing);
    expect(tester.widget<GlassButton>(find.widgetWithText(GlassButton, 'Grant access')).onPressed, isNull);
    await tap(label('Uptime'));
    await tap(label('30 min'));
    await tap(label('Grant access'));
    expect(agent.profileFields?['operations'], ['uptime']);
    expect(agent.profileFields?['level'], 'read');
    expect(agent.profileFields?['minutes'], 30);
    expect(agent.profileFields?['hosts'], hasLength(1));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('reviewing a proposal shows literal arguments and starts once only after confirmation', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final agent = _Agent()
      ..installed = true
      ..sessionName = 'Interactive shell';
    await pumpApp(
      tester,
      backend,
      size: const Size(1600, 1000),
      overrides: [terminalServiceProvider.overrideWithValue(agent)],
    );
    await enterKey(tester, 'hosts-search', 'staging-web');
    await tapKey(tester, 'connect-staging-web');
    await tapKey(tester, 'nav-agent');
    Future<void> tap(String label) async {
      final item = find.text(label).first;
      await tester.ensureVisible(item);
      await tester.tap(item);
      await settle(tester);
    }

    await tapKey(tester, 'agent-tasks-view');
    await tap('AI proposals');
    await tap(_Agent.proposalId);
    expect(find.text('"%s"\n"a b"\n""\n"line\\nnext"\n"\\u202e"'), findsOneWidget);
    expect(find.text('staging-web · test@staging.example.net'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    await tap('Cancel');
    expect(agent.preparedTask, isNull);
    await tap('AI proposals');
    await tap(_Agent.proposalId);
    await tap('Approve and run');
    expect(agent.preparedTask, {
      'proposal': _Agent.proposalId,
      'argv': _Agent.proposedArgv,
      'cwd': '/tmp',
      'output': false,
    });
    expect(agent.operations.where((a) => a == 'task_launch'), hasLength(1));
    expect(find.text('CLI task access'), findsOneWidget);
    await tap('Close');
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  testWidgets('a CLI grant opens the approved task in its own tab with output private by default', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final agent = _Agent()
      ..installed = true
      ..sessionName = 'Interactive shell';
    await pumpApp(
      tester,
      backend,
      size: const Size(1600, 1000),
      overrides: [terminalServiceProvider.overrideWithValue(agent)],
    );
    await enterKey(tester, 'hosts-search', 'staging-web');
    await tapKey(tester, 'connect-staging-web');
    await tapKey(tester, 'nav-agent');
    final scope = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    final parent = scope.read(terminalTabsProvider).active;
    Future<void> tapText(String label) async {
      final item = find.text(label).first;
      await tester.ensureVisible(item);
      await tester.tap(item);
      await settle(tester);
    }

    await tapKey(tester, 'agent-tasks-view');
    await tapText('Authorize a CLI task');
    await tapText('Cancel');
    expect(agent.preparedTask, isNull);
    await tapText('Authorize a CLI task');
    await enterKey(tester, 'agent-task-program', '/usr/bin/uptime');
    await tapText('Authorize');
    expect(agent.preparedTask, {
      'argv': ['/usr/bin/uptime'],
      'cwd': '',
      'output': false,
    });
    expect(scope.read(terminalTabsProvider).active!.sshParent, same(parent));
    expect(scope.read(terminalTabsProvider).active!.agentSession, 'demo');
    expect(find.text('CLI task access'), findsOneWidget);
    expect(find.text('mock-capability'), findsNothing);
    await tapText('Close');
    const savedId = '1234567890abcdef1234567890abcdef';
    await tapKey(tester, 'agent-tasks-view');
    await tapText('Find a task by ID');
    await enterKey(tester, 'text-input-dialog-field', savedId);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.text('job log'), findsOneWidget);
    expect(agent.readTask, isNull);
    await tapText('CLI access');
    expect(find.byType(CheckboxListTile), findsNothing);
    await tapText('Allow CLI to read output');
    expect(agent.readTask, {'session': savedId, 'output': true});
    expect(agent.operations.where((action) => action == 'task_prepare'), hasLength(1));
    expect(find.text('CLI task access'), findsOneWidget);
    await tapText('Close');
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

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
    final proposals = tester.getRect(find.widgetWithText(OutlinedButton, 'AI proposals'));
    final authorize = tester.getRect(find.widgetWithText(OutlinedButton, 'Authorize a CLI task'));
    expect(authorize.top - proposals.bottom, greaterThanOrEqualTo(8));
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

    final install = find.widgetWithText(FilledButton, 'Install agent');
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
    await tapText('Install agent');
    expect(find.textContaining('other services'), findsOneWidget);
    await tapKey(tester, 'confirm-cancel');
    expect(service.installed, isFalse);
    expect(service.operations.contains('enable_linger'), isFalse);
    service.denyLinger = true;
    await tapText('Install agent');
    await tapKey(tester, 'confirm-ok');
    expect(find.text('loginctl enable-linger 1000'), findsOneWidget);
    expect(service.operations.contains('install'), isFalse);
    service.denyLinger = false;
    await tapText('Install agent');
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
    final remove = tester.widget<TextButton>(find.widgetWithText(TextButton, 'Remove agent'));
    expect(remove.onPressed, isNull);
    await tapText('Leave running');
    expect(container.read(terminalTabsProvider).active, same(root));
    expect(find.text('Running in background'), findsOneWidget);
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
