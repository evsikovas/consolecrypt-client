import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/navigation_customization.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';
import 'terminal_minimal_mode_test.dart' show pumpMinimalTerminal;

void main() {
  testWidgets('a compact navigation folder keeps the current route and reveals its children', (tester) async {
    final (backend, container) = await pumpMinimalTerminal(tester, size: const Size(780, 750));
    final profileId = container.read(activeProfileProvider)!.id.value;
    final controller = container.read(navigationPreferencesControllerProvider);
    final settings = backend.services.settings;
    await controller.createGroup(profileId, 'Operations', 'server');
    final folderId = settings.currentLocal.navigationByProfile[profileId]!.groups.single.id;
    await controller.moveToGroup(profileId, 'terminal', folderId);
    await controller.moveToGroup(profileId, 'hosts', folderId);
    await settle(tester);

    final folderKey = 'nav-folder-$folderId';
    final folder = find.byKey(ValueKey(folderKey));
    GlassSidebarItem header() =>
        tester.widget<GlassSidebarItem>(find.descendant(of: folder, matching: find.byType(GlassSidebarItem)));
    final tabs = container.read(terminalTabsProvider).tabs.toList();
    expect(header().compact, isTrue);
    expect(find.descendant(of: folder, matching: find.byTooltip('Operations')), findsOneWidget);
    expect(tester.widget<GlassSidebarItem>(find.byKey(const ValueKey('nav-terminal'))).badge, '${tabs.length}');
    expect(header().selected, isFalse);
    await tapKey(tester, folderKey);
    expect(find.byKey(const ValueKey('nav-terminal')), findsNothing);
    expect(header().selected, isTrue);
    expect(container.read(routerProvider).state.matchedLocation, AppRoutes.terminal);
    expect(container.read(terminalTabsProvider).tabs, orderedEquals(tabs));
    await tapKey(tester, folderKey);
    await tapKey(tester, 'nav-hosts');
    expect(container.read(routerProvider).state.matchedLocation, AppRoutes.hosts);
    await controller.setVisible(profileId, 'hosts', false);
    await controller.setVisible(profileId, 'terminal', false);
    await settle(tester);
    expect(folder, findsNothing);
    await tapKey(tester, 'nav-all-sections');
    expect(find.byKey(const ValueKey('all-nav-hosts')), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
