import 'dart:async';

import 'package:consolecrypt/app/navigation_customization.dart';
import 'package:consolecrypt/app/navigation_folder_icons.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/navigation.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/nerd_symbols.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';
import 'terminal_minimal_mode_test.dart' show pumpMinimalTerminal;

Finder keyed(String key) => find.byKey(ValueKey(key));

Future<void> openCustomization(WidgetTester tester) async {
  unawaited(showNavigationCustomization(tester.element(keyed('nav-all-sections'))));
  await settle(tester);
}

void main() {
  test('each stored folder icon has a corresponding glyph', () {
    expect(navigationFolderIcons.keys, unorderedEquals(navigationGroupIcons));
  });
  testWidgets('choose a Nerd Fonts symbol by name and save the folder', (tester) async {
    await tester.runAsync(loadNerdSymbols);
    final mobile = debugDefaultTargetPlatformOverride == TargetPlatform.android;
    final (_, container) = await pumpMinimalTerminal(
      tester,
      size: mobile ? const Size(390, 844) : const Size(1280, 900),
    );
    final anchor = keyed(mobile ? 'mobile-navigation' : 'nav-all-sections');
    unawaited(showNavigationCustomization(tester.element(anchor)));
    await settle(tester);
    await tapKey(tester, 'create-nav-folder');
    await enterKey(tester, 'name-nav-folder', 'Deploy');
    await tapKey(tester, 'choose-nav-folder-symbol');
    await enterKey(tester, 'nerd-symbol-search', 'access point');
    await settle(tester);
    final target = keyed('nerd-symbol-access_point');
    expect(target, findsOneWidget);
    final code = tester.widget<NerdFontGlyph>(find.descendant(of: target, matching: find.byType(NerdFontGlyph))).code;
    await tapKey(tester, 'nerd-symbol-access_point');
    await tapKey(tester, 'save-nav-folder');
    final group = container.read(navigationPreferencesProvider)!.groups.single;
    expect(group.name, 'Deploy');
    expect(group.icon, navigationNerdIconKey(code));
    await tapKey(tester, 'edit-nav-folder-${group.id}');
    await tapKey(tester, 'choose-nav-folder-symbol');
    expect(keyed('nerd-symbol-access_point').hitTestable(), findsOneWidget);
    final selection = find.ancestor(of: keyed('nerd-symbol-access_point'), matching: find.byType(Semantics));
    expect(tester.widgetList<Semantics>(selection).any((node) => node.properties.selected == true), isTrue);
    expect(tester.takeException(), isNull);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.android}));

  testWidgets('dragging between folders then deleting a folder preserves the sections', (tester) async {
    final (_, container) = await pumpMinimalTerminal(tester);
    final profile = container.read(activeProfileProvider)!.id.value;
    final controller = container.read(navigationPreferencesControllerProvider);
    await controller.createGroup(profile, 'A', 'folder');
    await controller.createGroup(profile, 'B', 'tools');
    await settle(tester);
    final folders = container.read(navigationPreferencesProvider)!.groups;
    await openCustomization(tester);
    Future<void> dragTo(String target) async {
      final handle = keyed('drag-nav-hosts'), dest = keyed(target);
      expect(handle.hitTestable(), findsOneWidget);
      expect(dest.hitTestable(), findsOneWidget);
      final g = await tester.startGesture(tester.getCenter(handle));
      await g.moveBy(const Offset(0, -15));
      await tester.pump();
      await g.moveTo(tester.getCenter(dest));
      await tester.pump();
      await g.up();
      await settle(tester);
    }

    await dragTo('target-nav-folder-${folders[0].id}');
    expect(container.read(navigationPreferencesProvider)!.groupFor('hosts')?.id, folders[0].id);
    await dragTo('target-nav-folder-${folders[1].id}');
    expect(container.read(navigationPreferencesProvider)!.groupFor('hosts')?.id, folders[1].id);
    await tapKey(tester, 'edit-nav-folder-${folders[1].id}');
    await enterKey(tester, 'name-nav-folder', 'Remote');
    await tapKey(tester, 'save-nav-folder');
    expect(container.read(navigationPreferencesProvider)!.groupFor('hosts')?.name, 'Remote');
    await tapKey(tester, 'edit-nav-folder-${folders[1].id}');
    await tapKey(tester, 'delete-nav-folder-${folders[1].id}');
    await tapKey(tester, 'confirm-delete-nav-folder');
    expect(container.read(navigationPreferencesProvider)!.groupFor('hosts'), isNull);
    expect(container.read(navigationPreferencesProvider)!.visible('hosts'), isTrue);
    expect(tester.takeException(), isNull);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets('a custom folder can be created, populated, collapsed and reopened', (tester) async {
    final (backend, container) = await pumpMinimalTerminal(tester);
    final tabs = container.read(terminalTabsProvider).tabs.toList();
    await openCustomization(tester);
    await tapKey(tester, 'create-nav-folder');
    await enterKey(tester, 'name-nav-folder', 'Production');
    final docker = keyed('icon-nav-folder-docker');
    expect(find.descendant(of: docker, matching: find.byTooltip('Docker')), findsOneWidget);
    await tapKey(tester, 'icon-nav-folder-docker');
    await tapKey(tester, 'save-nav-folder');
    final folder = backend.services.settings.currentVault!.navigationLayout!.groups.single;
    expect(folder.name, 'Production');
    expect(folder.icon, 'docker');
    await tapKey(tester, 'move-nav-hosts');
    await tapKey(tester, 'move-dest-nav-folder-${folder.id}');
    expect(container.read(navigationPreferencesProvider)!.groupFor('hosts')?.id, folder.id);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);

    final header = keyed('nav-folder-${folder.id}');
    expect(header, findsOneWidget);
    final name = find.descendant(of: header, matching: find.text(folder.name));
    final area = find.text(tester.element(header).l10n.navAreaAccess);
    expect(tester.widget<Text>(name).style, tester.widget<Text>(area).style);
    expect(tester.getTopLeft(name).dx, tester.getTopLeft(area).dx);
    expect(tester.getTopLeft(keyed('nav-hosts')).dx, tester.getTopLeft(keyed('nav-credentials')).dx);
    expect(keyed('nav-hosts'), findsOneWidget);
    await tapKey(tester, 'nav-folder-${folder.id}');
    expect(keyed('nav-hosts'), findsNothing);
    expect(backend.services.settings.currentVault!.navigationLayout!.groups.single.collapsed, isTrue);
    await tapKey(tester, 'nav-folder-${folder.id}');
    await tapKey(tester, 'nav-hosts');
    expect(container.read(routerProvider).state.matchedLocation, '/hosts');
    expect(container.read(terminalTabsProvider).tabs, orderedEquals(tabs));
    expect(tester.takeException(), isNull);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS}));

  testWidgets('touch navigation offers the same folder and leaves its section reachable', (tester) async {
    final (_, container) = await pumpMinimalTerminal(tester, size: const Size(390, 844));
    final profile = container.read(activeProfileProvider)!.id.value;
    final prefs = container.read(navigationPreferencesControllerProvider);
    await prefs.createGroup(profile, 'Projects', 'code');
    await settle(tester);
    final folder = container.read(navigationPreferencesProvider)!.groups.single;
    await prefs.moveToGroup(profile, 'hosts', folder.id);
    await settle(tester);
    final more = keyed('mobile-navigation');
    final destinations = find.descendant(of: more, matching: find.byType(NavigationDestination));
    await tester.tap(destinations.last);
    await settle(tester);
    await tapKey(tester, 'mobile-nav-folder-${folder.id}');
    expect(keyed('mobile-nav-hosts'), findsNothing);
    await tapKey(tester, 'mobile-nav-folder-${folder.id}');
    await tapKey(tester, 'mobile-nav-hosts');
    expect(container.read(routerProvider).state.matchedLocation, '/hosts');
    expect(tester.takeException(), isNull);
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));
}
