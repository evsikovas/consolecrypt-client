import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/models/terminal.dart';
import 'package:consolecrypt/terminal/terminal_only_app.dart';
import 'package:consolecrypt/terminal/terminal_only_settings.dart';
import 'package:consolecrypt/terminal/terminal_pane.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart' show TerminalView;

import '../helpers/test_app.dart' show tapKey, testBackend;

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    binding.platformDispatcher.localesTestValue = const [Locale('ru')];
    addTearDown(binding.platformDispatcher.clearLocalesTestValue);
  });

  testWidgets('settings search jumps to a control on an unopened tab', (tester) async {
    final backend = testBackend(seed: false);
    addTearDown(backend.dispose);
    await tester.pumpWidget(TerminalOnlyApp(settings: backend.settings, service: backend.terminal, initialShell: null));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.comma);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('settings-search'));
    await tester.enterText(search, 'многостроч');
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('terminal-allow-multiline-paste'));
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(row.hitTestable(), findsOneWidget);
    expect(tester.widget<TabBar>(find.byType(TabBar)).controller!.index, 1);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('terminal palette opens local shells, commands and new windows', (tester) async {
    const defaultShell = LocalShellProfile(id: 'macos:zsh', kind: 'zsh', label: 'zsh', shell: 'zsh');
    const bash = LocalShellProfile(id: 'macos:bash', kind: 'bash', label: 'bash', shell: 'bash');
    final backend = testBackend(seed: false);
    addTearDown(backend.dispose);
    await backend.settings.updateLocal(TerminalOnlySettings.defaults);
    final service = backend.terminal..localShellProfiles = const LocalShellProfiles(profiles: [defaultShell, bash]);
    var windows = 0;
    await tester.pumpWidget(
      TerminalOnlyApp(
        settings: backend.settings,
        service: service,
        initialShell: defaultShell,
        openWindow: () async {
          windows++;
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<TerminalPane>(find.byType(TerminalPane)).tab.target.label, 'zsh');
    await tapKey(tester, 'terminal-find-button');
    expect(find.byKey(const ValueKey('terminal-find-input')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('terminal-find-input')), findsNothing);

    for (final (key, physicalKey) in [
      (LogicalKeyboardKey.keyK, PhysicalKeyboardKey.keyK),
      (LogicalKeyboardKey.keyT, PhysicalKeyboardKey.keyT),
      (LogicalKeyboardKey.keyN, PhysicalKeyboardKey.keyN),
      (const LogicalKeyboardKey(0x043b), PhysicalKeyboardKey.keyK), // Russian keyboard layout.
    ]) {
      final terminal = tester.widget<TerminalPane>(find.byType(TerminalPane));
      await tester.tap(find.byWidget(terminal));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(key, physicalKey: physicalKey);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-only-search')), findsOneWidget);
      expect(find.text('Палитра команд'), findsOneWidget);
      expect(find.byKey(const ValueKey('terminal-only-new-window')), findsOneWidget);
      expect(find.text('zsh'), findsWidgets);
      expect(find.byKey(const ValueKey('terminal-only-shell-macos:bash')), findsOneWidget);
      expect(find.text('Hosts'), findsNothing);
      await tapKey(tester, 'terminal-only-shell-macos:bash');
    }
    expect(tester.widget<TerminalPane>(find.byType(TerminalPane)).tab.target.label, 'bash');
    await tapKey(tester, 'terminal-only-palette');
    final search = find.byKey(const ValueKey('terminal-only-search'));
    final newWindow = find.byKey(const ValueKey('terminal-only-new-window'));
    final lastShell = find.byKey(const ValueKey('terminal-only-shell-macos:bash'));
    expect(tester.getBottomLeft(lastShell).dy, lessThanOrEqualTo(tester.getTopLeft(newWindow).dy));
    await tester.enterText(search, 'zsh');
    await tester.pumpAndSettle();
    expect(newWindow, findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(tester.widget<TerminalPane>(find.byType(TerminalPane)).tab.target.label, 'zsh');
    await tapKey(tester, 'terminal-only-palette');
    await tester.enterText(search, 'окно');
    await tester.pumpAndSettle();
    expect(lastShell, findsNothing);
    await tapKey(tester, 'terminal-only-new-window');
    expect(windows, 1);
    await tapKey(tester, 'terminal-only-palette');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.widget<TerminalPane>(find.byType(TerminalPane)).tab.target.label, 'bash');
    await tapKey(tester, 'terminal-only-palette');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('theme-mode')), findsOneWidget);
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    await tapKey(tester, 'terminal-only-palette');
    await tester.enterText(search, 'кодировка');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('UTF-8'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tapKey(tester, 'terminal-only-palette');
    await tester.enterText(search, 'найти');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('terminal-find-input')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  Future<void> openLocalTerminal(WidgetTester tester) async {
    const shell = LocalShellProfile(id: 'local:zsh', kind: 'zsh', label: 'zsh', shell: 'zsh');
    final backend = testBackend(seed: false);
    addTearDown(backend.dispose);
    await backend.settings.updateLocal(TerminalOnlySettings.defaults);
    backend.terminal.localShellProfiles = const LocalShellProfiles(profiles: [shell]);
    await tester.pumpWidget(
      TerminalOnlyApp(settings: backend.settings, service: backend.terminal, initialShell: shell),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('splits only the focused pane and preserves the other sessions', (tester) async {
    await openLocalTerminal(tester);
    Finder pane(TerminalTab tab) => find.byWidgetPredicate((w) => w is TerminalPane && identical(w.tab, tab));
    TerminalTab focused() =>
        tester.widgetList<TerminalPane>(find.byType(TerminalPane)).singleWhere((p) => p.active).tab;
    final toolbar = find.byKey(const ValueKey('terminal-only-toolbar'));
    Rect buttonRect(String key) {
      final button = find.byKey(ValueKey(key));
      expect(find.descendant(of: toolbar, matching: button), findsOneWidget);
      return tester.getRect(button);
    }

    final splitRight = buttonRect('terminal-only-split-horizontal');
    final splitDown = buttonRect('terminal-only-split-vertical');
    final add = buttonRect('glass-tab-add');
    expect(splitRight.right, lessThanOrEqualTo(splitDown.left));
    expect(splitDown.right, lessThanOrEqualTo(add.left));
    expect(splitDown.center.dy, closeTo(add.center.dy, 1));
    String closeKey(TerminalTab tab) => 'terminal-only-close-${tab.sessionId.value}';
    Future<void> chord(LogicalKeyboardKey key) async {
      final modifier = AppPlatform.usesMeta ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(modifier);
      await tester.pumpAndSettle();
    }

    final topLeft = focused();
    expect(find.byTooltip('Закрыть панель'), findsNothing);
    expect(find.byKey(ValueKey(closeKey(topLeft))), findsNothing);
    await chord(LogicalKeyboardKey.keyW);
    expect(focused(), same(topLeft));
    await tapKey(tester, 'terminal-only-split-vertical');
    final bottom = focused();
    final originalBottom = tester.getRect(pane(bottom));
    expect(tester.getBottomLeft(pane(topLeft)).dy, lessThan(originalBottom.top));
    for (final tab in [topLeft, bottom]) {
      final frame = find.byKey(GlobalObjectKey(tab));
      expect(find.descendant(of: frame, matching: find.text(tab.displayTitle)), findsNothing);
      expect(tester.getTopLeft(pane(tab)).dy - tester.getTopLeft(frame).dy, GlassSpacing.s4);
    }

    await tester.tap(pane(topLeft));
    await tester.pumpAndSettle();
    expect(focused(), same(topLeft));
    await chord(LogicalKeyboardKey.bracketLeft);
    final topRight = focused();
    expect(buttonRect('terminal-only-split-vertical'), splitDown);
    final left = tester.getRect(pane(topLeft));
    final right = tester.getRect(pane(topRight));
    expect(right.left, greaterThan(left.right));
    expect(left.top, right.top);
    expect(left.bottom, right.bottom);
    expect(tester.getRect(pane(bottom)), originalBottom);
    expect(topLeft.allPanes, hasLength(3));
    expect(topRight.target, same(topLeft.target));
    tester.testTextInput.enterText('right_only');
    await tester.pumpAndSettle();
    expect(topRight.terminal.buffer.getText(), contains('right_only'));
    expect(topLeft.terminal.buffer.getText(), isNot(contains('right_only')));
    expect(bottom.terminal.buffer.getText(), isNot(contains('right_only')));

    await tapKey(tester, 'glass-tab-add');
    await tapKey(tester, 'terminal-only-shell-local:zsh');
    expect(find.byType(TerminalPane), findsOneWidget);
    tester.widget<GlassTabColumn>(find.byType(GlassTabColumn)).onSelect(0);
    await tester.pumpAndSettle();
    expect(focused(), same(topRight));
    expect(tester.getRect(pane(bottom)), originalBottom);
    expect(topRight.terminal.buffer.getText(), contains('right_only'));

    await tapKey(tester, 'terminal-only-split-vertical');
    expect(find.byType(TerminalPane), findsNWidgets(4));
    expect(
      tester.widget<IconButton>(find.byKey(const ValueKey('terminal-only-split-horizontal'))).onPressed,
      isNotNull,
    );
    expect(find.descendant(of: toolbar, matching: find.byIcon(Icons.close_rounded)), findsNothing);
    await chord(LogicalKeyboardKey.keyW);
    expect(tester.getRect(pane(topRight)), right);
    await tester.tap(pane(topLeft));
    await tester.pumpAndSettle();
    await tapKey(tester, closeKey(topLeft));
    expect(find.byType(TerminalPane), findsNWidgets(2));
    expect(tester.getRect(pane(bottom)), originalBottom);
    expect(tester.getSize(pane(topRight)).width, originalBottom.width);
    await tester.tap(pane(bottom));
    await tester.pumpAndSettle();
    await tapKey(tester, closeKey(bottom));
    expect(focused(), same(topRight));
    expect(find.byType(TerminalPane), findsOneWidget);
    expect(find.byKey(ValueKey(closeKey(topRight))), findsNothing);
    await tapKey(tester, 'terminal-only-split-horizontal');
    final rightColumn = focused();
    final untouched = tester.getRect(pane(topRight));
    expect(untouched.right, lessThan(tester.getRect(pane(rightColumn)).left));

    // All three ways to split down must divide just the right-hand pane.
    Future<void> paletteDown() async {
      await tapKey(tester, 'terminal-only-palette');
      await tester.enterText(find.byKey(const ValueKey('terminal-only-search')), 'разделить');
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byType(Dialog), matching: find.byType(ListTile)), findsNWidgets(2));
      expect(find.text(AppPlatform.shortcutLabel(LogicalKeyboardKey.bracketRight)), findsOneWidget);
      await tapKey(tester, 'terminal-only-split-down');
    }

    for (final splitDown in [
      () => tapKey(tester, 'terminal-only-split-vertical'),
      () => chord(LogicalKeyboardKey.bracketRight),
      paletteDown,
    ]) {
      await splitDown();
      final below = focused();
      final upper = tester.getRect(pane(rightColumn));
      final lower = tester.getRect(pane(below));
      expect(lower.top, greaterThan(upper.bottom));
      expect(lower.left, upper.left);
      expect(lower.right, upper.right);
      expect(tester.getRect(pane(topRight)), untouched);
      await tapKey(tester, closeKey(below));
      expect(focused(), same(rightColumn));
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS, TargetPlatform.windows, TargetPlatform.linux}));

  testWidgets('primary comma opens terminal settings with the shell focused', (tester) async {
    await openLocalTerminal(tester);
    await tester.tap(find.byType(TerminalPane));
    final modifier = AppPlatform.usesMeta ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(modifier);
    await tester.sendKeyEvent(LogicalKeyboardKey.comma);
    await tester.sendKeyUpEvent(modifier);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('theme-mode')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS, TargetPlatform.windows}));

  testWidgets('nine shells in one tab can be focused, closed and split again', (tester) async {
    await openLocalTerminal(tester);
    final panes = find.byType(TerminalPane);
    TerminalTab focused() => tester.widgetList<TerminalPane>(panes).singleWhere((p) => p.active).tab;
    Finder pane(TerminalTab tab) => find.byWidgetPredicate((w) => w is TerminalPane && identical(w.tab, tab));
    final right = find.byKey(const ValueKey('terminal-only-split-horizontal'));
    final down = find.byKey(const ValueKey('terminal-only-split-vertical'));
    final columns = [focused()];
    for (var i = 1; i < 3; i++) {
      await tapKey(tester, 'terminal-only-split-horizontal');
      columns.add(focused());
    }
    final rowsByColumn = <List<TerminalTab>>[];
    for (final top in columns) {
      await tester.tap(pane(top));
      await tester.pumpAndSettle();
      final rows = [top];
      for (var i = 1; i < 3; i++) {
        await tapKey(tester, 'terminal-only-split-vertical');
        rows.add(focused());
      }
      rowsByColumn.add(rows);
    }
    expect(panes, findsNWidgets(9));
    final all = rowsByColumn.expand((rows) => rows).toList();
    expect(all.map((tab) => tab.sessionId).toSet(), hasLength(9));
    for (final rows in rowsByColumn) {
      final rects = rows.map((tab) => tester.getRect(pane(tab))).toList();
      expect(rects.map((r) => r.left).toSet(), hasLength(1));
      expect(rects[0].bottom, lessThan(rects[1].top));
      expect(rects[1].bottom, lessThan(rects[2].top));
    }
    expect(columns.map((tab) => tester.getRect(pane(tab)).left).toSet(), hasLength(3));
    expect(tester.widget<IconButton>(right).onPressed, isNull);
    expect(tester.widget<IconButton>(down).onPressed, isNull);
    final middle = rowsByColumn[1][1];
    await tester.tap(pane(middle));
    await tester.pumpAndSettle();
    expect(focused(), same(middle));
    tester.testTextInput.enterText('middle_only');
    await tester.pumpAndSettle();
    expect(middle.terminal.buffer.getText(), contains('middle_only'));
    for (final tab in all.where((t) => t != middle)) {
      expect(tab.terminal.buffer.getText(), isNot(contains('middle_only')));
    }
    await tapKey(tester, 'terminal-only-close-${middle.sessionId.value}');
    expect(panes, findsNWidgets(8));
    await tapKey(tester, 'terminal-only-split-horizontal');
    expect(panes, findsNWidgets(9));
    for (final tab in all.where((t) => t != middle)) {
      expect(pane(tab), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS, TargetPlatform.windows, TargetPlatform.linux}));

  for (final axis in Axis.values) {
    testWidgets('nine consecutive splits keep each pane usable on the ${axis.name} axis', (tester) async {
      await openLocalTerminal(tester);
      for (var i = 1; i < 9; i++) {
        await tapKey(tester, 'terminal-only-split-${axis.name}');
      }
      final panes = find.byType(TerminalPane);
      expect(panes, findsNWidgets(9));
      for (final element in panes.evaluate()) {
        final size = tester.getSize(find.byWidget(element.widget));
        expect(size.width, greaterThan(32));
        expect(size.height, greaterThan(32));
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets('Ctrl shortcuts select a shell and tabs can move without reconnecting', (tester) async {
    const powershell = LocalShellProfile(
      id: 'windows:pwsh',
      kind: 'powershell',
      label: 'PowerShell',
      shell: 'powershell',
    );
    const cmd = LocalShellProfile(id: 'windows:cmd', kind: 'cmd', label: 'Command Prompt', shell: 'cmd');
    final backend = testBackend(seed: false);
    addTearDown(backend.dispose);
    await backend.settings.updateLocal(TerminalOnlySettings.defaults);
    final service = backend.terminal..localShellProfiles = const LocalShellProfiles(profiles: [powershell, cmd]);
    await tester.pumpWidget(TerminalOnlyApp(settings: backend.settings, service: service, initialShell: powershell));
    await tester.pumpAndSettle();
    TerminalTab activeTab() => tester.widget<TerminalPane>(find.byType(TerminalPane)).tab;
    final sessionIds = {activeTab().sessionId};
    expect(activeTab().controller.paintImages, isNotNull);
    for (final key in [LogicalKeyboardKey.keyK, LogicalKeyboardKey.keyN, LogicalKeyboardKey.keyT]) {
      await tester.tap(find.byType(TerminalPane));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('terminal-only-search')), findsOneWidget);
      expect(find.text('Палитра команд'), findsOneWidget);
      await tapKey(tester, 'terminal-only-shell-windows:cmd');
      expect(activeTab().target.label, 'Command Prompt');
      expect(activeTab().controller.paintImages, isNotNull);
      expect(sessionIds.add(activeTab().sessionId), isTrue);
    }
    final tab = activeTab();
    final column = find.byKey(const ValueKey('terminal-only-tab-column'));
    final strip = find.byKey(const ValueKey('terminal-only-tab-strip'));
    expect(tester.widget<GlassTabColumn>(column).collapsed, isTrue);
    expect(tester.getSize(column).width, GlassTabColumn.collapsedWidth + GlassTabColumn.handleWidth);
    expect(find.byKey(const ValueKey('terminal-only-toolbar')), findsOneWidget);
    Rect rect(String key) => tester.getRect(find.byKey(ValueKey(key)));
    final initialViewportTop = rect('terminal-only-viewport').top;
    final addButton = rect('glass-tab-add');
    final tools = rect('terminal-only-toolbar');
    await tapKey(tester, 'glass-tab-column-toggle');
    expect(tester.getSize(column).width, greaterThan(GlassTabColumn.collapsedWidth + GlassTabColumn.handleWidth));
    await tapKey(tester, 'terminal-only-tab-placement');
    await tapKey(tester, 'terminal-only-tabs-top');
    expect(strip, findsOneWidget);
    expect(column, findsNothing);
    expect(rect('terminal-only-viewport').top, initialViewportTop);
    expect(rect('glass-tab-add'), addButton);
    expect(rect('terminal-only-toolbar'), tools);
    expect(activeTab(), same(tab));
    await tapKey(tester, 'terminal-only-tab-placement');
    await tapKey(tester, 'terminal-only-tabs-left');
    expect(strip, findsNothing);
    expect(tester.widget<GlassTabColumn>(column).collapsed, isFalse);
    expect(activeTab(), same(tab));
    await tapKey(tester, 'terminal-only-tab-placement');
    await tapKey(tester, 'terminal-only-settings');
    expect(find.byKey(const ValueKey('theme-mode')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-reopen-last-profile')), findsNothing);
    await tapKey(tester, 'ui-accent-swatch-2275501');
    expect(backend.settings.currentLocal.uiAccentColor, 0x22b8ad);
    final originalBackground = tester.widget<TerminalView>(find.byType(TerminalView)).theme.background;
    await tapKey(tester, 'ui-background-swatch-2275501');
    expect(tester.widget<TerminalView>(find.byType(TerminalView)).theme.background, isNot(originalBackground));
    expect(
      tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor,
      tester.widget<TerminalView>(find.byType(TerminalView)).theme.background,
    );
    final windowCalls = <MethodCall>[];
    const channel = MethodChannel('consolecrypt/window');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      windowCalls.add(call);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final slider = tester.widget<Slider>(
      find.byKey(const ValueKey('terminal-window-transparency'), skipOffstage: false),
    );
    expect(slider.max, 75);
    slider.onChanged!(slider.max);
    await tester.pumpAndSettle();
    expect(windowCalls.where((call) => call.method == 'setTerminalWindowTransparency').last.arguments, 75);
    await tester.tap(find.widgetWithText(Tab, 'Безопасность'));
    await tester.pumpAndSettle();
    await tapKey(tester, 'terminal-allow-multiline-paste');
    expect(backend.settings.currentLocal.allowMultilinePaste, isTrue);
    await tester.tap(find.widgetWithText(Tab, 'Терминал'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('terminal-color-scheme')), findsOneWidget);
    expect(find.byKey(const ValueKey('terminal-allow-multiline-paste')).hitTestable(), findsNothing);
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    expect(activeTab(), same(tab));
    await tapKey(tester, 'glass-tab-add');
    expect(find.byKey(const ValueKey('terminal-only-search')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.linux}));
}
