import 'dart:convert';

import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/navigation_customization.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/bridge/mapping.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/models/navigation.dart';
import 'package:consolecrypt/core/providers.dart';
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
    expect(dev.themeMode, initial.themeMode);
    final darkDev = dev.copyWith(themeMode: AppThemeMode.dark).switchLayout('minimal');
    expect(darkDev.themeMode, AppThemeMode.dark);
    final saved = localSettingsFromJson(jsonDecode(jsonEncode(localSettingsToJson(darkDev))) as Map<String, dynamic>);
    expect(saved.switchLayout('developer').themeMode, AppThemeMode.dark);
    expect(saved.switchLayout('developer').resetLayout().themeMode, AppThemeMode.dark);
    expect(saved.switchLayout('classic').themeMode, AppThemeMode.dark);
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

  test('legacy layout themes never override global colors on switch, copy or reset', () {
    for (final mode in AppThemeMode.values) {
      final initial = localSettingsFromJson({
        'theme_mode': mode.name,
        'ui_accent_color': 0x654321,
        'ui_background_color': 0x123456,
        'workspace_layouts': {
          'items': {
            'developer': {'theme': 'light', 'editorWidth': 307},
            'custom-1': {'theme': 'dark', 'preset': 'minimal', 'name': 'Copy'},
          },
        },
      });
      var settings = initial.switchLayout('custom-2', copyAs: 'New');
      expect(settings.switchLayout('developer').workspaceLayouts.current.editorWidth, 307);
      for (final key in settings.workspaceLayouts.items.keys) {
        settings = settings.switchLayout(key);
        expect(settings.appearance, initial.appearance);
        expect(settings.workspaceLayouts.current.toJson(), isNot(contains('theme')));
        settings = settings.resetLayout();
        expect(settings.appearance, initial.appearance);
      }
    }
  });

  testWidgets('Infrastructure rail has independent pins, order and reset, including after sync', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final settings = backend.services.settings;
    await settings.updateLocal(
      settings.currentLocal
          .switchLayout('infrastructure')
          .copyWith(themeMode: AppThemeMode.dark, uiAccentColor: 0x123456, uiBackgroundColor: 0x16324f),
    );
    await pumpApp(tester, backend);
    final all = find.byKey(const ValueKey('nav-all-sections'));
    final dialog = showNavigationCustomization(tester.element(all));
    await settle(tester);
    expect(find.byKey(const ValueKey('create-nav-folder')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('pin-nav-hosts')));
    await settle(tester);
    expect(find.byKey(const ValueKey('nav-hosts')), findsNothing);
    expect(all, findsOneWidget);
    expect(find.byKey(const ValueKey('nav-settings')), findsOneWidget);
    final firstRow = tester.getTopLeft(find.byKey(const ValueKey('order-nav-terminal')));
    final drag = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('drag-nav-sftp'))));
    await drag.moveBy(const Offset(0, -18));
    await tester.pump();
    await drag.moveTo(firstRow + const Offset(16, 26));
    await tester.pump(const Duration(milliseconds: 300));
    await drag.up();
    await settle(tester);
    final prefs = settings.currentVault!.navigationLayout!;
    expect(prefs.visible('hosts'), isTrue);
    expect(prefs.infrastructure!.visible('hosts'), isFalse);
    expect(prefs.infrastructure!.order.first, 'sftp');
    expect(prefs.appearance, settings.currentLocal.appearance);
    await tapKey(tester, 'navigation-restore-defaults');
    expect(settings.currentVault!.navigationLayout!.infrastructure!.visible('hosts'), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await dialog;
    await settings.updateLocal(settings.currentLocal.switchLayout('developer').copyWith(themeMode: AppThemeMode.light));
    final payload = prefs.withAppearance((mode: AppThemeMode.dark, accent: 0x26c3a5, background: null));
    final incoming = NavigationPreferences.fromJson(jsonDecode(jsonEncode(payload.toJson())))!;
    await settings.updateVault(settings.currentVault!.copyWith(navigationLayout: incoming));
    await settle(tester);
    final header = tester.element(find.byKey(const ValueKey('workspace-header-developer')));
    expect(Theme.of(header).brightness, Brightness.dark);
    expect(settings.currentLocal.workspaceLayouts.active, 'developer');
    final container = ProviderScope.containerOf(header);
    expect(container.read(appearanceSettingsProvider).appearance, payload.appearance);
    final profile = container.read(activeProfileProvider)!.id.value;
    await container.read(navigationPreferencesControllerProvider).restore(profile);
    expect(settings.currentVault!.navigationLayout!.infrastructure!.order.first, 'sftp');
    expect(settings.currentVault!.navigationLayout!.appearance, payload.appearance);
    await settings.updateLocal(settings.currentLocal.switchLayout('classic'));
    await settle(tester);
    expect(find.byKey(const ValueKey('nav-hosts')), findsOneWidget);
    await settings.updateLocal(settings.currentLocal.switchLayout('infrastructure'));
    await settle(tester);
    expect(find.byKey(const ValueKey('nav-hosts')), findsNothing);
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('nav-sftp'))).dy,
      lessThan(tester.getTopLeft(find.byKey(const ValueKey('nav-terminal'))).dy),
    );
    await tapKey(tester, 'toggle-sidebar');
    expect(find.byKey(const ValueKey('nav-hosts')), findsNothing);
    expect(find.byKey(const ValueKey('nav-sftp')), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  const desktop = TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS, TargetPlatform.linux});
  testWidgets('workspace header owns the only wordmark when the sidebar opens', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend, size: const Size(1100, 800));
    await tapKey(tester, 'nav-settings');
    final settings = backend.services.settings;
    final logo = find.byKey(const ValueKey('brand-wordmark'));
    final sidebar = find.byKey(const ValueKey('glass-sidebar'));
    expect(find.descendant(of: sidebar, matching: logo), findsOneWidget);
    for (final layout in ['developer', 'infrastructure', 'minimal']) {
      await settings.updateLocal(settings.currentLocal.switchLayout(layout));
      await settle(tester);
      expect(logo, findsOneWidget);
      await tapKey(tester, 'toggle-sidebar');
      expect(find.descendant(of: sidebar, matching: find.byKey(const ValueKey('profile-switcher'))), findsOneWidget);
      expect(logo, findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('workspace-sections')), matching: logo), findsOneWidget);
      await tapKey(tester, 'toggle-sidebar');
      expect(logo, findsOneWidget);
    }
    await settings.updateLocal(settings.currentLocal.switchLayout('classic'));
    await settle(tester);
    expect(find.descendant(of: sidebar, matching: logo), findsOneWidget);
  }, variant: desktop);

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
    expect(find.byKey(const ValueKey('infrastructure-rail')), findsOneWidget);
    expect(find.byKey(const ValueKey('workspace-header-infrastructure')), findsOneWidget);
    expect(find.byKey(const ValueKey('layout-dock')), findsOneWidget);
    expect(container.read(sftpControllerProvider).isConnected, isFalse);
    await tapKey(tester, 'layout-dock-connect');
    expect(container.read(sftpControllerProvider).isConnected, isTrue);
    await tapKey(tester, 'layout-dock-transfers');
    await tapKey(tester, 'layout-dock-files');
    final session = container.read(sftpControllerProvider).session;
    await use('minimal');
    expect(find.byKey(const ValueKey('terminal-tab-column')), findsOneWidget);
    expect(find.byKey(const ValueKey('session-sections')), findsOneWidget);
    expect(find.byKey(const ValueKey('workspace-header-minimal')), findsOneWidget);
    expect(find.byKey(const ValueKey('terminal-session-bar')), findsNothing);
    expect(find.byKey(const ValueKey('terminal-ask-ai')), findsOneWidget);
    await tapKey(tester, 'session-sections');
    await tapKey(tester, 'all-nav-terminal');
    await use('developer');
    expect(find.byKey(const ValueKey('workspace-header-developer')), findsOneWidget);
    expect(find.byKey(const ValueKey('infrastructure-rail')), findsNothing);
    await use('classic');
    expect(find.byKey(const ValueKey('glass-sidebar')), findsOneWidget);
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
  testWidgets('large Russian settings keep padding and wrap labels at narrow sizes', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final settings = backend.services.settings;
    await settings.updateLocal(settings.currentLocal.switchLayout('infrastructure').copyWith(uiFontScale: 1.4));
    await pumpApp(tester, backend, locale: AppLocale.ru, size: const Size(860, 760));
    await tapKey(tester, 'nav-settings');
    await enterKey(tester, 'settings-search', 'раскладк');
    await tester.tap(find.text('Рабочее пространство · Сменить раскладку').hitTestable());
    await settle(tester);
    await tapKey(tester, 'layout-options');
    final tile = find.byKey(const ValueKey('layout-option-tree'));
    await tester.ensureVisible(tile);
    await settle(tester);
    final label = tester.getRect(find.text('Дерево хостов в терминале'));
    final bounds = tester.getRect(tile);
    expect(label.left - bounds.left, greaterThanOrEqualTo(10));
    expect(bounds.right - label.right, greaterThanOrEqualTo(44));
    expect(label.bottom, lessThanOrEqualTo(bounds.bottom));
    await settings.updateLocal(settings.currentLocal.switchLayout('developer'));
    tester.view.physicalSize = const Size(1440, 900);
    await settle(tester);
    expect(tile, findsOneWidget, reason: 'switch to developer');
    await settings.updateLocal(settings.currentLocal.switchLayout('infrastructure'));
    tester.view.physicalSize = const Size(860, 760);
    await settle(tester);
    expect(tile, findsOneWidget, reason: 'switch back to infrastructure');
    expect(tester.takeException(), isNull);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));
}
