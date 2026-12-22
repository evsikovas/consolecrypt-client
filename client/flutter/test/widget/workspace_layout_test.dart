import 'dart:convert';

import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/bridge/mapping.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/sftp/sftp_controller.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart';

import '../helpers/test_app.dart';

void main() {
  test('older local settings, layout isolation, custom copy and disk round trip', () {
    final initial = localSettingsFromJson({
      'terminal_tab_placement': 'left',
      'terminal_tab_column_width': 201.0,
      'sidebar_collapsed': true,
    });
    expect(initial.workspaceLayouts.active, 'classic');
    final dev = initial.switchLayout('developer').changeLayout({'editorWidth': 316, 'chatWidth': 412});
    expect(dev.workspaceLayouts.current.ai, isTrue);
    expect(dev.terminalTabPlacement, TerminalTabPlacement.top);
    final custom = dev.switchLayout('custom-42', copyAs: 'Personal').changeLayout({
      'dock': true,
      'tree': true,
      'chatWidth': 496,
    });
    final restored = localSettingsFromJson(jsonDecode(jsonEncode(localSettingsToJson(custom))) as Map<String, dynamic>);
    expect(restored.workspaceLayouts.current.name, 'Personal');
    expect(restored.workspaceLayouts.current.chatWidth, 496);
    expect(restored.workspaceLayouts.current.tree, isTrue);
    final again = restored.switchLayout('developer', removeCurrent: true);
    expect(again.workspaceLayouts.items.containsKey('custom-42'), isFalse);
    expect(again.workspaceLayouts.current.chatWidth, 412);
    expect(again.workspaceLayouts.current.editorWidth, 316);
    final classic = again.switchLayout('classic');
    expect(classic.terminalTabColumnWidth, 201);
    expect(classic.terminalTabPlacement, TerminalTabPlacement.left);
    expect(classic.sidebarCollapsed, isTrue);
    expect(classic.workspaceLayouts.current.tree, isFalse);
    expect(again.resetLayout().workspaceLayouts.current.chatWidth, 384);
    expect(
      WorkspaceLayouts.decode({
        'active': 'unknown',
        'items': {
          'classic': {'dockHeight': -15},
        },
      }).current.dockHeight,
      180,
    );
  });

  const desktop = TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS, TargetPlatform.linux});
  testWidgets('switch live layouts, keep the same SSH view, connect files only on demand', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    await enterKey(tester, 'hosts-search', 'staging-web');
    await tapKey(tester, 'connect-staging-web');
    await tapKey(tester, 'accept-host-key');
    final terminal = tester.widget<TerminalView>(find.byType(TerminalView).first).terminal;
    final container = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    final settings = backend.services.settings;
    Future<void> use(String key) async {
      await settings.updateLocal(settings.currentLocal.switchLayout(key));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(tester.widget<TerminalView>(find.byType(TerminalView).first).terminal, same(terminal));
    }

    await use('infrastructure');
    expect(find.byKey(const ValueKey('layout-host-tree')), findsOneWidget);
    expect(find.byKey(const ValueKey('layout-dock')), findsOneWidget);
    expect(container.read(sftpControllerProvider).isConnected, isFalse);
    await tapKey(tester, 'layout-dock-connect');
    expect(container.read(sftpControllerProvider).isConnected, isTrue);
    await tapKey(tester, 'layout-dock-transfers');
    await tapKey(tester, 'layout-dock-files');
    final session = container.read(sftpControllerProvider).session;
    await use('minimal');
    expect(find.byKey(const ValueKey('terminal-tab-column')), findsOneWidget);
    await use('developer');
    await use('classic');
    expect(container.read(sftpControllerProvider).session, session);
    await use('infrastructure');
    tester.view.physicalSize = const Size(800, 520);
    await settle(tester);
    expect(find.byKey(const ValueKey('layout-host-tree')), findsNothing);
    expect(tester.takeException(), isNull);
  }, variant: desktop);

  testWidgets('choose and customize from settings, cycle with command, open editor with AI', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend, locale: AppLocale.ru);
    final settings = backend.services.settings;
    final container = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    await tapKey(tester, 'nav-settings');
    await enterKey(tester, 'settings-search', 'раскладк');
    final result = find.text('Рабочее пространство · Сменить раскладку').hitTestable();
    expect(result, findsOneWidget);
    await tester.tap(result);
    await settle(tester);
    await tapKey(tester, 'layout-select-infrastructure');
    expect(settings.currentLocal.workspaceLayouts.active, 'infrastructure');
    await tapKey(tester, 'layout-options');
    await tapKey(tester, 'layout-option-metrics');
    expect(settings.currentLocal.workspaceLayouts.current.metrics, isFalse);
    await tapKey(tester, 'layout-copy');
    await enterKey(tester, 'text-input-dialog-field', 'Мои серверы');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(settings.currentLocal.workspaceLayouts.current.name, 'Мои серверы');
    await tapKey(tester, 'layout-option-metrics');
    expect(settings.currentLocal.workspaceLayouts.current.metrics, isTrue);
    await tapKey(tester, 'layout-select-developer');
    container.read(routerProvider).go(AppRoutes.editor);
    await settle(tester);
    expect(container.read(workspaceToolsProvider).selected, WorkspaceTool.ai);
    final mod = defaultTargetPlatform == TargetPlatform.macOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(mod);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(mod);
    await settle(tester);
    expect(settings.currentLocal.workspaceLayouts.active, 'infrastructure');
    expect(container.read(workspaceToolsProvider).selected, isNull);
    expect(settings.currentLocal.workspaceLayouts.current.metrics, isFalse);
    expect(tester.takeException(), isNull);
  }, variant: desktop);
}
