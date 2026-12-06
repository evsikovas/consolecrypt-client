import 'dart:typed_data';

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
  bool installed = false;
  String? policyReason;
  bool denyLinger = false;
  bool large = false;
  String? sessionName;
  final offers = <bool>[];
  final operations = <String>[];
  TerminalSessionHandle handle() => TerminalSessionHandle(
    id: TerminalSessionId.generate(),
    output: const Stream.empty(),
    events: Stream.value(const TerminalStateChanged(SessionConnectionState.connected)),
  );
  @override
  Future<TerminalSessionHandle> open({required ObjectId hostId, required TerminalSize size}) async => handle();
  @override
  Future<void> resize(TerminalSessionId id, TerminalSize size) async {}
  @override
  Future<void> write(TerminalSessionId id, Uint8List data) async {}
  @override
  Future<void> close(TerminalSessionId id) async {}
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
          'large': large,
          'version': 'test',
          'available_version': 'test',
          'histories': sessionName == null ? 0 : 1,
          'labels': <String, dynamic>{'demo': sessionName, 'old': 'Previous session'},
          'sessions': [
            if (sessionName != null) <String, dynamic>{'session': 'demo', 'running': true},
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
    expect(session, 'demo');
    offers.add(large);
    return (handle: handle(), wire: 'CCZ2');
  }
}

void main() {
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
