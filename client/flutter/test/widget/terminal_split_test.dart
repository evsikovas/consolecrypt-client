import 'dart:async';
import 'dart:ui' as ui;

import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/mock/mock_backend.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/teams/team_providers.dart';
import 'package:consolecrypt/terminal/terminal_pane.dart';
import 'package:consolecrypt/terminal/terminal_screen.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

final _desktop = TargetPlatformVariant.only(TargetPlatform.windows);

/// Unlocked demo vault with two SSH tabs, Terminal on screen.
Future<(MockBackend, ProviderContainer)> _terminal(WidgetTester tester) async {
  final backend = testBackend();
  addTearDown(backend.dispose);
  await backend.debugSignInDemoAndUnlock();
  await pumpApp(tester, backend);
  final container = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
  final tabs = container.read(terminalTabsProvider.notifier);
  for (final name in ['raspberry-pi', 'prod-web-1']) {
    await tabs.open(backend.inventory.currentHosts.firstWhere((h) => h.name == name));
  }
  container.read(routerProvider).go(AppRoutes.terminal);
  await settle(tester);
  return (backend, container);
}

Future<void> _keys(WidgetTester tester, List<LogicalKeyboardKey> modifiers, LogicalKeyboardKey key) async {
  for (final modifier in modifiers) {
    await tester.sendKeyDownEvent(modifier);
  }
  await tester.sendKeyEvent(key);
  for (final modifier in modifiers.reversed) {
    await tester.sendKeyUpEvent(modifier);
  }
  await settle(tester);
}

/// Closing a session waits for its output stream to stop, in real time.
Future<void> _closed(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
  await settle(tester);
}

void main() {
  testWidgets('a transparent terminal card replaces the desktop backdrop but leaves content opaque', (tester) async {
    final boundary = GlobalKey();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: RepaintBoundary(
            key: boundary,
            child: const SizedBox(
              width: 40,
              height: 40,
              child: ColoredBox(
                color: Color(0xffeeeeee),
                child: TerminalCardBackground(
                  color: Color(0xff204060),
                  percent: 75,
                  radius: 0,
                  child: Center(
                    child: SizedBox(width: 10, height: 10, child: ColoredBox(color: Color(0xffffffff))),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      final image = await (boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage();
      try {
        final bytes = (await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba))!;
        expect(bytes.getUint8((3 * 40 + 3) * 4 + 3), closeTo(64, 1));
        expect(bytes.getUint32((20 * 40 + 20) * 4), 0xffffffff);
      } finally {
        image.dispose();
      }
    });
  });
  testWidgets('primary comma opens app settings from a focused terminal', (tester) async {
    await _terminal(tester);
    await tester.tap(find.byType(TerminalPane).last);
    await _keys(tester, [LogicalKeyboardKey.metaLeft], LogicalKeyboardKey.comma);
    final container = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    expect(container.read(routerProvider).state.matchedLocation, AppRoutes.settings);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('split right and down: panes share the tab, the focused one is the active session', (tester) async {
    final (_, container) = await _terminal(tester);
    final controller = container.read(terminalTabsProvider.notifier);
    TerminalTabsState state() => container.read(terminalTabsProvider);
    final host = state().activeTab!;
    expect(find.byType(TerminalPane, skipOffstage: false), findsNWidgets(2), reason: 'one per tab');

    Finder pane(TerminalTab tab) => find.byWidgetPredicate((w) => w is TerminalPane && identical(w.tab, tab));
    await tapKey(tester, 'terminal-only-split-horizontal');
    expect(host.panes, hasLength(1));
    expect(state().tabs, hasLength(2));
    final right = host.focused;
    final leftRect = tester.getRect(pane(host));
    final rail = find.byKey(ValueKey(('terminal-split-scrollbar', right.sessionId)));
    final close = tester.getRect(find.byKey(ValueKey('terminal-only-close-${right.sessionId.value}')));
    final railRect = tester.getRect(rail);
    expect(railRect.right, closeTo(close.right, 1));
    expect(
      railRect.top + tester.widget<RawScrollbar>(rail).padding!.resolve(TextDirection.ltr).top,
      greaterThan(close.bottom),
    );
    for (var i = 0; i < 80; i++) {
      right.terminal.write('scroll line\r\n');
    }
    await settle(tester);
    final scroll = tester.widget<RawScrollbar>(rail).controller!;
    final end = scroll.position.maxScrollExtent;
    expect(end, greaterThan(0));
    scroll.jumpTo(end - 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    final thumb = Offset(railRect.right - 3, railRect.bottom - 8);
    final painter = tester
        .widgetList<CustomPaint>(find.descendant(of: rail, matching: find.byType(CustomPaint)))
        .map((paint) => paint.foregroundPainter)
        .whereType<ScrollbarPainter>()
        .single;
    expect(painter.hitTestOnlyThumbInteractive(thumb - railRect.topLeft, PointerDeviceKind.mouse), isTrue);
    final drag = await tester.startGesture(thumb, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 80));
    await drag.moveBy(const Offset(0, -72));
    await tester.pump();
    await drag.up();
    await tester.pump();
    expect(scroll.offset, lessThan(end - 1));
    expect(host.allPanes, hasLength(2));

    expect(tester.getRect(pane(right)).left, greaterThan(leftRect.right));
    await _keys(tester, [LogicalKeyboardKey.control], LogicalKeyboardKey.bracketRight);
    expect(host.panes, hasLength(2));
    final bottom = host.focused;
    expect(tester.getRect(pane(host)), leftRect);
    expect(tester.getRect(pane(bottom)).top, greaterThan(tester.getRect(pane(right)).bottom));
    await _keys(tester, [LogicalKeyboardKey.control, LogicalKeyboardKey.shift], LogicalKeyboardKey.bracketRight);
    expect(state().active, same(host));

    await tester.tap(pane(right));
    await settle(tester);
    expect(state().active, same(right));
    await tester.drag(find.byKey(ObjectKey(host.paneLayout)), const Offset(80, 0));
    await settle(tester);
    expect(tester.getRect(pane(host)).width, greaterThan(leftRect.width));
    await tapKey(tester, 'terminal-only-close-${bottom.sessionId.value}');
    await _closed(tester);
    expect(host.panes, hasLength(1));
    final heir = host.panes.first;
    final index = state().tabs.indexOf(host);
    unawaited(controller.close(host));
    await _closed(tester);
    expect(identical(state().tabs[index], heir), isTrue);
    expect(heir.panes, isEmpty);
    expect(heir.owner, isNull);
    expect(find.byKey(const ValueKey('terminal-pane-0')), findsNothing, reason: 'one pane again');

    await controller.split(heir, Axis.vertical);
    await settle(tester);
    expect((heir.paneLayout! as TerminalPanePair).axis, Axis.vertical);
    unawaited(controller.closeTab(heir));
    await _closed(tester);
    expect(state().tabs, hasLength(1));
    expect(tester.takeException(), isNull);
  }, variant: _desktop);

  Future<void> runPaletteCommand(WidgetTester tester, String query) async {
    await _keys(tester, [LogicalKeyboardKey.controlLeft], LogicalKeyboardKey.keyK);
    final input = find.byKey(const ValueKey('palette-input'));
    expect(input, findsOneWidget);
    await tester.enterText(input, query);
    await settle(tester);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
  }

  testWidgets('app palette splits the active session', (tester) async {
    final (_, container) = await _terminal(tester);
    final host = container.read(terminalTabsProvider).activeTab!;
    await runPaletteCommand(tester, 'Split down');
    expect(host.allPanes, hasLength(2));
  }, variant: _desktop);

  testWidgets('app palette opens search in the active terminal', (tester) async {
    await _terminal(tester);
    await runPaletteCommand(tester, 'Find in terminal');
    expect(find.byKey(const ValueKey('terminal-find-input')), findsOneWidget);
  }, variant: _desktop);

  testWidgets('a tab holds nine panes and their dividers still resize', (tester) async {
    final (_, container) = await _terminal(tester);
    final controller = container.read(terminalTabsProvider.notifier);
    final host = container.read(terminalTabsProvider).activeTab!;
    for (var i = 1; i < 9; i++) {
      expect(await controller.split(host, Axis.horizontal), isNotNull);
    }
    expect(await controller.split(host, Axis.horizontal), isNull);
    expect(host.allPanes, hasLength(9));
    await settle(tester);
    final root = host.paneLayout! as TerminalPanePair;
    final before = root.fraction;
    await tester.drag(find.byKey(ObjectKey(root)), const Offset(8, 0), touchSlopX: 0);
    await settle(tester);
    expect(root.fraction, isNot(before));
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('terminal-only-split-horizontal'))).onPressed, isNull);
    expect(tester.takeException(), isNull);
  }, variant: _desktop);

  testWidgets('a host moved into a team meanwhile is followed when splitting (testing report 26.10)', (tester) async {
    final (backend, container) = await _terminal(tester);
    final controller = container.read(terminalTabsProvider.notifier);
    final tab = container.read(terminalTabsProvider).activeTab!;
    final old = tab.host!;
    // A move copies the host under a new id and deletes the original.
    Host copy(ObjectId id) => Host(
      id: id,
      name: old.name,
      address: old.address,
      createdAt: old.createdAt,
      updatedAt: old.updatedAt,
      port: old.port,
      username: old.username,
      credentialId: old.credentialId,
    );
    final moved = copy(ObjectId.generate());
    await backend.inventory.saveHost(moved);
    await backend.inventory.deleteHost(old.id);
    await settle(tester);
    final pane = await tester.runAsync(() => controller.split(tab, Axis.horizontal));
    expect(pane, isNotNull);
    expect(pane!.host!.id, moved.id);
    await _closed(tester);

    // Two equal hosts (an earlier copy and the move): this device's move decides.
    final other = copy(ObjectId.generate());
    await backend.inventory.saveHost(other);
    container.read(movedObjectsProvider.notifier).record([old.id.value], [other.id.value]);
    controller.focusPane(tab); // Split from the pane that still holds the old host.
    await settle(tester);
    final second = await tester.runAsync(() => controller.split(tab, Axis.horizontal));
    expect(second!.host!.id, other.id);
    expect(tester.takeException(), isNull);
  }, variant: _desktop);
}
