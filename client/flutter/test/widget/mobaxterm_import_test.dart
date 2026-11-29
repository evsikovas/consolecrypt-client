import 'dart:convert';

import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/hosts/mobaxterm_import.dart';
import 'package:consolecrypt/hosts/mobaxterm_import_dialog.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

const sessions = r'''[Bookmarks]
SubRep=
ImgNum=42
Old SSH= #109#0%server.example%2222%ops%%-1%-1%ignored command%bastion%22%jump%0%0%0%C:\Keys\server.ppk#Terminal options
[Bookmarks_1]
Desktop=; logout#91#4%desk.example%3390%LAB\alex%%%%%
Alias= #38#0%SERVER.example%2222%ops
Distro=#105#14%Ubuntu%
Damaged=#109#0%server.example%65536%ops
SubRep=Lab\Desktops
[Passwords]
Private=#109#0%sensitive.example%22%never
[Tunnels]
Hidden=#0#0%15432%localhost%5432
''';

void main() {
  test('bookmarks decode without importing macros, secrets or unrelated sections', () {
    final rows = parseMobaSessions(decodeMobaFile(utf8.encode('\uFEFF$sessions')));
    expect(rows.map((r) => r.name), ['Old SSH', 'Desktop', 'Alias', 'Distro', 'Damaged']);
    final old = rows.first;
    expect(old.host!.address, 'server.example');
    expect(old.keyPath, r'C:\Keys\server.ppk');
    expect(old.options, containsAll([MobaOption.gateway, MobaOption.command, MobaOption.x11, MobaOption.compression]));
    expect(old.host!.metadata, isEmpty);
    final desk = rows[1];
    expect(desk.folders, ['Lab', 'Desktops']);
    expect(desk.host!.protocol, HostProtocol.rdp);
    expect((desk.host!.rdpDomain, desk.host!.username, desk.host!.port), ('LAB', 'alex', 3390));
    expect(mobaEndpoint(old.host!), mobaEndpoint(rows[2].host!));
    expect(rows[3].issue, MobaIssue.unsupported);
    expect(rows[4].issue, MobaIssue.malformed);
    const wide = '[Bookmarks]\r\n東京= #201#0%lab.example%22%<default>%%';
    final bytes = [
      255,
      254,
      for (final c in wide.codeUnits) ...[c & 255, c >> 8],
    ];
    final extra = parseMobaSessions(decodeMobaFile(bytes)).single;
    expect(extra.name, '東京');
    expect(extra.host!.username, isNull);
  });

  testWidgets('configuration backups explain how to export, then allow choosing a sessions file', (tester) async {
    final backend = testBackend(seed: false);
    addTearDown(backend.dispose);
    await backend.debugCreateUnlockedLocalProfile();
    var first = true;
    await pumpApp(
      tester,
      backend,
      overrides: [
        mobaFilePickerProvider.overrideWithValue(() async {
          if (first) {
            first = false;
            return XFile.fromData(utf8.encode('_@protected'), path: 'backup.mobaconf');
          }
          return XFile.fromData(utf8.encode(sessions), path: 'MobaXterm.ini');
        }),
      ],
    );
    await tapKey(tester, 'hosts-import');
    await tapKey(tester, 'import-mobaxterm');
    expect(find.textContaining('Open the .mobaconf backup'), findsOneWidget);
    expect(backend.inventory.currentHosts, isEmpty);
    await tester.tap(find.text('Retry'));
    await settle(tester);
    expect(find.text('Desktop'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(backend.inventory.currentHosts, isEmpty);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS}));

  testWidgets('Desktop Hosts import previews, skips duplicates and imports only checked rows into nested groups', (
    tester,
  ) async {
    final backend = testBackend(seed: false);
    addTearDown(backend.dispose);
    await backend.debugCreateUnlockedLocalProfile();
    await pumpApp(
      tester,
      backend,
      overrides: [
        mobaFilePickerProvider.overrideWithValue(
          () async => XFile.fromData(utf8.encode(sessions), path: 'test.mxtsessions'),
        ),
      ],
    );
    Future<void> preview() async {
      await tapKey(tester, 'hosts-import');
      await tapKey(tester, 'import-mobaxterm');
      await settle(tester);
    }

    await preview();
    expect(backend.inventory.currentHosts, isEmpty);
    CheckboxListTile row(int i) => tester.widget(find.byKey(ValueKey('moba-row-$i')));
    expect(row(0).value, isTrue);
    expect(row(1).value, isTrue);
    expect(row(2).value, isFalse);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('moba-row-3')),
      140,
      scrollable: find.descendant(of: find.byType(MobaImportDialog), matching: find.byType(Scrollable)).last,
    );
    expect(row(3).onChanged, isNull);
    await tapKey(tester, 'moba-apply');
    final first = backend.inventory.currentHosts;
    expect(first.map((h) => h.name), unorderedEquals(['Old SSH', 'Desktop']));
    final container = ProviderScope.containerOf(tester.element(find.byKey(const ValueKey('hosts-import'))));
    final groups = container.read(groupsProvider).requireValue;
    final parent = groups.singleWhere((g) => g.name == 'Lab');
    final child = groups.singleWhere((g) => g.parentId == parent.id);
    expect(child.name, 'Desktops');
    final desktop = first.singleWhere((h) => h.isRdp);
    expect(desktop.groupId, child.id);
    expect((desktop.address, desktop.port, desktop.rdpDomain, desktop.username), ('desk.example', 3390, 'LAB', 'alex'));
    await preview();
    expect(row(0).value, isFalse);
    expect(row(1).value, isFalse);
    await tapKey(tester, 'moba-row-2');
    await tapKey(tester, 'moba-apply');
    expect(backend.inventory.currentHosts.map((h) => h.name), unorderedEquals(['Old SSH', 'Desktop', 'Alias']));
    expect(container.read(groupsProvider).requireValue.length, 2);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS}));
}
