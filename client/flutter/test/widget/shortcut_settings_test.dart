import 'package:consolecrypt/app/commands.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

void main() {
  testWidgets('editor bindings do not reserve shell-only keys', (tester) async {
    const selectNext = ShortcutBinding(LogicalKeyboardKey.keyD);
    expect(selectNext.reservedFor(AppCommandId.editorNextMatch), isFalse);
    expect(selectNext.reservedFor(AppCommandId.commandPalette), isTrue);
    expect(const ShortcutBinding(LogicalKeyboardKey.keyC).reservedFor(AppCommandId.editorQuick), isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('holding the platform modifier reveals the currently assigned sidebar digits', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final settings = backend.services.settings;
    await settings.updateLocal(
      settings.currentLocal.copyWith(
        shortcutOverrides: {'goHosts': const ShortcutBinding(LogicalKeyboardKey.digit2).encode(), 'goPasswords': ''},
      ),
    );
    await pumpApp(tester, backend);
    Finder digit(String row, String value) =>
        find.descendant(of: find.byKey(ValueKey('nav-$row')), matching: find.text(value));
    final modifier = AppPlatform.usesMeta ? LogicalKeyboardKey.metaRight : LogicalKeyboardKey.controlRight;
    final other = AppPlatform.usesMeta ? LogicalKeyboardKey.controlLeft : LogicalKeyboardKey.metaLeft;
    expect(digit('hosts', '2'), findsNothing);
    await tester.sendKeyDownEvent(other);
    await tester.pump();
    expect(digit('hosts', '2'), findsNothing);
    await tester.sendKeyUpEvent(other);
    await tester.sendKeyDownEvent(modifier);
    await tester.pump();
    expect(digit('hosts', '2'), findsOneWidget);
    expect(digit('editor', '2'), findsNothing);
    expect(digit('passwords', '3'), findsNothing);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(digit('hosts', '2'), findsNothing);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(digit('hosts', '2'), findsOneWidget);
    await tester.sendKeyUpEvent(modifier);
    await tester.pump();
    expect(digit('hosts', '2'), findsNothing);
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS, TargetPlatform.windows, TargetPlatform.linux}));

  test('bindings round-trip and invalid overrides fall back to defaults', () {
    const binding = ShortcutBinding(LogicalKeyboardKey.keyJ, shift: true);
    expect(ShortcutBinding.decode(binding.encode()), binding);
    expect(ShortcutBinding.decode('garbage'), isNull);
    final commands = resolveAppCommands({
      AppCommandId.lockVault.name: binding.encode(),
      AppCommandId.snippets.name: '',
      AppCommandId.newHost.name: 'x:1',
    });
    expect(commandFor(AppCommandId.lockVault, commands).binding, binding);
    expect(commandFor(AppCommandId.snippets, commands).binding, isNull);
    expect(commandFor(AppCommandId.newHost, commands).binding, commandFor(AppCommandId.newHost).binding);
  });

  test('a previously assigned digit wins over a new navigation default', () {
    const binding = ShortcutBinding(LogicalKeyboardKey.digit1);
    final commands = resolveAppCommands({AppCommandId.newHost.name: binding.encode()});
    expect(commandFor(AppCommandId.newHost, commands).binding, binding);
    expect(commandFor(AppCommandId.goTerminal, commands).binding, isNull);
    expect(commandFor(AppCommandId.goEditor, commands).binding, const ShortcutBinding(LogicalKeyboardKey.digit2));
  });

  testWidgets('navigation digits switch workspaces and an unassigned section can take one', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    final container = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    final router = container.read(routerProvider);
    Future<void> shortcut(LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await settle(tester);
    }

    await shortcut(LogicalKeyboardKey.digit1);
    expect(router.state.matchedLocation, AppRoutes.terminal);
    await shortcut(LogicalKeyboardKey.digit2);
    expect(router.state.matchedLocation, AppRoutes.editor);
    await shortcut(LogicalKeyboardKey.digit3);
    expect(router.state.matchedLocation, AppRoutes.passwords);
    await tapKey(tester, 'nav-settings');
    await tapKey(tester, 'shortcut-change-goAutomation');
    await shortcut(LogicalKeyboardKey.digit2);
    expect(find.byKey(const ValueKey('shortcut-capture-conflict')), findsOneWidget);
    await tapKey(tester, 'shortcut-capture-assign');
    await shortcut(LogicalKeyboardKey.digit2);
    expect(router.state.matchedLocation, AppRoutes.automation);
    expect(commandFor(AppCommandId.goEditor, container.read(appCommandsProvider)).binding, isNull);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('a shortcut taken from another command is freed, and defaults come back', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    await tapKey(tester, 'nav-settings');
    await tapKey(tester, 'shortcut-change-lockVault');
    expect(find.byKey(const ValueKey('shortcut-capture')), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await settle(tester);
    expect(find.byKey(const ValueKey('shortcut-capture-conflict')), findsOneWidget);
    await tapKey(tester, 'shortcut-capture-assign');
    final container = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    final commands = container.read(appCommandsProvider);
    expect(commandFor(AppCommandId.lockVault, commands).binding, const ShortcutBinding(LogicalKeyboardKey.keyK));
    expect(commandFor(AppCommandId.commandPalette, commands).binding, isNull);
    expect(backend.services.settings.currentLocal.shortcutOverrides, hasLength(2));
    await tapKey(tester, 'shortcuts-reset-all');
    expect(backend.services.settings.currentLocal.shortcutOverrides, isEmpty);
    for (final command in container.read(appCommandsProvider)) {
      expect(command.binding, commandFor(command.id).binding);
    }
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
