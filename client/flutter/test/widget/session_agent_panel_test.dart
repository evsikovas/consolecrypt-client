import 'dart:typed_data';

import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/session_agent_service.dart';
import 'package:consolecrypt/core/services/terminal_service.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

class _Agent extends Fake implements TerminalService, SessionAgentService {
  bool installed = false;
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
          'policy': true,
          'arch': 'aarch64',
          'home': '/home/test',
          'user': 'test',
          'installed': installed,
          'ready': installed,
          'large': large,
          'version': 'test',
          'available_version': 'test',
          'histories': sessionName == null ? 0 : 1,
          'labels': <String, dynamic>{'demo': sessionName},
          'sessions': [
            if (sessionName != null) <String, dynamic>{'session': 'demo', 'running': true},
          ],
        };
      case 'install':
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
  testWidgets('install, detach and return to the same agent session with negotiated output', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final service = _Agent();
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

    await tapText('Install agent');
    await tapKey(tester, 'confirm-cancel');
    expect(service.installed, isFalse);
    await tapText('Install agent');
    await tapKey(tester, 'confirm-ok');
    await tapText('New session');
    await enterKey(tester, 'text-input-dialog-field', 'Build job');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    final first = container.read(terminalTabsProvider).active!;
    expect(first.sshParent, same(root));
    expect(first.displayTitle, 'Build job');
    expect(service.offers, [false]);
    expect(find.text('Output up to 16 KiB'), findsOneWidget);
    final remove = tester.widget<TextButton>(find.widgetWithText(TextButton, 'Remove agent'));
    expect(remove.onPressed, isNull);
    await tapText('Detach from session');
    expect(container.read(terminalTabsProvider).active, same(root));
    await tapText('Large output');
    expect(service.large, isTrue);
    await tapText('Running · Open session');
    expect(service.offers, [false, true]);
    expect(find.text('The server accepted frames up to 16 KiB.'), findsOneWidget);
    await container.read(terminalTabsProvider.notifier).close(root);
    await settle(tester);
    expect(container.read(terminalTabsProvider).tabs, isEmpty);
    expect(service.sessionName, 'Build job');
    expect(service.operations.where((op) => op == 'create').length, 1);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));
}
