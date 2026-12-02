import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/app/app.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/native_drag_drop.dart';
import 'package:consolecrypt/remote_files/remote_files_screen.dart';
import 'package:consolecrypt/src/rust/api/error.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

class _Storage extends RemoteFileBridge {
  String? kind;
  final calls = <String>[];
  final opened = <String>[];
  final closed = <String>[];
  Completer<void>? pendingUpload;
  Uint8List? lastInput;
  String? usedId;
  @override
  Future<String> connect(Map<String, dynamic> config, Uint8List secret) async {
    expect(config['scope'], isNotEmpty);
    usedId = config['credential_id'] as String;
    final location = config['connection'] as Map<String, dynamic>;
    expect(usedId, isNotEmpty);
    expect(config.keys, unorderedEquals(['scope', 'connection', 'credential_id']));
    expect(location.keys, isNot(contains(anyOf('name', 'id', 'sealed_access_key', 'secret', 'password'))));
    if (location['kind'] == 'smb') {
      expect(location['username'], 'tester');
      expect(location['domain'], 'LAB');
      expect(location['share'], 'docs');
    }
    if (secret.isNotEmpty) expect(utf8.decode(secret), 'fixture');
    lastInput = secret;
    kind = location['kind'] as String;
    final id = 'session${opened.length + 1}';
    opened.add(id);
    return id;
  }

  @override
  Future<dynamic> execute(String session, Map<String, dynamic> request) async {
    calls.add("${request['op']} ${request['path']}");
    if (request['op'] == 'list') {
      return {
        'entries': [
          if (request['path'] == '')
            {'kind': 'folder', 'name': 'reports'}
          else
            {'kind': 'file', 'name': 'notes.txt', 'size': 7},
        ],
        'next': null,
      };
    }
    if (request['op'] == 'preview') return 'example';
    if (request['op'] == 'upload') {
      if (pendingUpload case final pending?) await pending.future;
      if (request['replace'] == true) {
        calls.add('confirmed overwrite');
        return null;
      }
      throw const BridgeError(code: 'invalid_input', message: '', details: {'rule': 'exists'});
    }
    throw StateError('Unexpected operation');
  }

  @override
  Future<void> disconnect(String session) async {
    closed.add(session);
    calls.add('disconnect');
  }
}

void main() {
  for (final width in [390.0, 1440.0]) {
    testWidgets('storage tabs retain their folder and search independently at $width', (tester) async {
      final backend = testBackend(seed: false);
      addTearDown(backend.dispose);
      await backend.debugCreateUnlockedLocalProfile();
      final scope = '${backend.profiles.currentProfiles.activeId!.value}/${backend.vault.currentStatus.vaultId!.value}';
      for (final name in ['Archive', 'Projects']) {
        await backend.inventory.saveStorageCredential(
          scope: scope,
          name: name,
          storage: {'kind': 'nfs', 'host': 'nas', 'export': '/$name', 'uid': 1000, 'gid': 1000},
        );
      }
      final api = _Storage();
      await pumpApp(
        tester,
        backend,
        size: Size(width, 844),
        overrides: [remoteFileBridgeProvider.overrideWithValue(api)],
      );
      final router = ProviderScope.containerOf(tester.element(find.byType(ConsoleCryptApp))).read(routerProvider);
      router.go(AppRoutes.remoteFiles);
      await settle(tester);
      await tapKey(tester, 'storage-row-Archive');
      await tester.tap(find.text('reports'));
      await settle(tester);
      await tester.enterText(find.byType(TextField), 'notes');
      await settle(tester);
      final previousDrop = tester.widget<OsFileDropTarget>(find.byType(OsFileDropTarget).last);
      await tester.tap(find.byTooltip('New tab'));
      await settle(tester);
      await tapKey(tester, 'storage-row-Projects');
      expect(find.text('reports'), findsOneWidget);
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
      final header = tester.getRect(find.byKey(const ValueKey('storage-browser-header')));
      final tabStrip = tester.getRect(find.byType(GlassTabStrip));
      expect(tabStrip.intersect(header), tabStrip);
      for (final key in ['storage-browser-path', 'storage-browser-search', 'storage-files-view']) {
        final item = tester.getRect(find.byKey(ValueKey(key)));
        expect(item.intersect(header), item, reason: '$key must fit inside the storage header at $width');
      }
      expect(tester.getRect(find.byKey(const ValueKey('storage-file-panel'))).top, greaterThan(header.bottom));
      previousDrop.onDrop(['/local/ignored.txt'], Offset.zero);
      await settle(tester);
      expect(api.calls.any((call) => call.startsWith('upload ')), isFalse);
      await tapKey(tester, 'storage-tab-session1');
      expect(find.text('notes.txt'), findsOneWidget);
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'notes');
      api.pendingUpload = Completer<void>();
      previousDrop.onDrop(['/local/collision.txt'], Offset.zero);
      await settle(tester);
      expect(api.calls, contains('upload reports/collision.txt'));
      await tapKey(tester, 'storage-tab-session2');
      api.pendingUpload!.complete();
      await settle(tester);
      expect(find.text('Replace'), findsNothing);
      expect(api.calls, isNot(contains('confirmed overwrite')));
      await tapKey(tester, 'storage-tab-session1');
      await tester.tap(find.byTooltip('Back').last);
      await settle(tester);
      expect(api.closed, isEmpty);
      await tapKey(tester, 'storage-row-Archive');
      expect(api.opened, ['session1', 'session2']);
      expect(find.text('notes.txt'), findsOneWidget);
      router.go(AppRoutes.monitoring);
      await settle(tester);
      router.go(AppRoutes.remoteFiles);
      await settle(tester);
      expect(find.text('notes.txt'), findsOneWidget);
      final tab = find.byKey(const ValueKey('storage-tab-session1'));
      await tester.tap(find.descendant(of: tab, matching: find.byIcon(Icons.close_rounded)));
      await settle(tester);
      expect(api.closed, ['session1']);
      expect(find.text('reports'), findsOneWidget);
      expect(api.calls.where((call) => call == 'list '), hasLength(2));
      await backend.vault.lock();
      await settle(tester);
      expect(api.closed, ['session1', 'session2']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('S3 keeps its vault key on rename, replaces it on retarget, and forgets the credential on confirmation', (
    tester,
  ) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final api = _Storage();
    await pumpApp(
      tester,
      backend,
      size: const Size(1100, 900),
      overrides: [remoteFileBridgeProvider.overrideWithValue(api)],
    );
    final container = ProviderScope.containerOf(tester.element(find.byType(ConsoleCryptApp)));
    container.read(routerProvider).go(AppRoutes.remoteFiles);
    await settle(tester);
    await tapKey(tester, 'storage-new');
    final keyField = find.byKey(const ValueKey('storage-access-secret'));
    Future<void> put(String label, String value) => tester.enterText(find.widgetWithText(TextField, label), value);
    Future<void> edit(String name) async {
      await tapKey(tester, 'storage-menu-$name');
      final edit = find.byKey(const ValueKey('saved-connection-edit'));
      final remove = find.byKey(const ValueKey('saved-connection-remove'));
      final editRect = tester.getRect(edit), removeRect = tester.getRect(remove);
      expect(editRect.height, 28);
      expect(removeRect.height, 28);
      expect(removeRect.top, greaterThanOrEqualTo(editRect.bottom));
      await tester.tap(edit);
      await settle(tester);
      expect(tester.widget<TextField>(keyField).controller!.text, isEmpty);
    }

    await put('Connection name', 'Files');
    await put('Endpoint URL', 'https://storage.example.net');
    await put('Bucket', 'orders');
    await put('Access key ID', 'reader');
    expect(tester.widget<TextField>(keyField).obscureText, isTrue);
    await tester.enterText(keyField, '  original secret  ');
    await tapKey(tester, 'storage-save');
    Credential credential() => container.read(credentialsProvider).requireValue.singleWhere((c) => c.storage != null);
    final original = credential();
    expect(original.name, 'Files');
    expect(original.secretId, isNotNull);
    expect(backend.inventory.data.secrets[original.id]!.expose(), '  original secret  ');
    expect(jsonEncode(original.storage), isNot(contains('original secret')));
    expect(backend.settings.currentLocal.remoteFileConnections, isEmpty);
    await edit('Files');
    await put('Connection name', 'Archive');
    await tapKey(tester, 'storage-save');
    expect(credential().id, original.id);
    expect(credential().secretId, original.secretId);
    await tapKey(tester, 'storage-row-Archive');
    expect(api.usedId, original.id.value);
    expect(api.lastInput, isEmpty);
    await tester.tap(find.byTooltip('Back').last);
    await settle(tester);
    await edit('Archive');
    await put('Endpoint URL', 'https://other.example.net');
    await tapKey(tester, 'storage-save');
    expect(find.text('Enter a new key for the changed connection.'), findsOneWidget);
    expect(credential().storage!['endpoint'], 'https://storage.example.net');
    await tester.enterText(keyField, 'replacement secret');
    await tapKey(tester, 'storage-save');
    expect(credential().storage!['endpoint'], 'https://other.example.net');
    expect(backend.inventory.data.secrets[original.id]!.expose(), 'replacement secret');
    await tapKey(tester, 'storage-row-Archive');
    expect(api.usedId, original.id.value);
    expect(api.lastInput, isEmpty);
    await tester.tap(find.byTooltip('Back').last);
    await settle(tester);
    await tapKey(tester, 'storage-menu-Archive');
    await tapKey(tester, 'saved-connection-remove');
    await tester.tap(find.text('Cancel').last);
    await settle(tester);
    expect(credential().id, original.id);
    await tapKey(tester, 'storage-menu-Archive');
    await tapKey(tester, 'saved-connection-remove');
    await tester.tap(find.text('Delete').last);
    await settle(tester);
    expect(container.read(credentialsProvider).requireValue.any((c) => c.id == original.id), isFalse);
    expect(backend.inventory.data.secrets.containsKey(original.id), isFalse);
  });

  for (final (label, kind, size) in [
    ('MinIO', 'minio', const Size(390, 844)),
    ('Ceph (RGW)', 'ceph', const Size(1440, 900)),
    ('SMB', 'smb', const Size(900, 750)),
    ('NFSv3', 'nfs', const Size(900, 750)),
  ]) {
    testWidgets('$label opens a folder and previews a file from its menu', (tester) async {
      final backend = testBackend();
      addTearDown(backend.dispose);
      await backend.debugSignInDemoAndUnlock();
      final api = _Storage();
      await pumpApp(tester, backend, size: size, overrides: [remoteFileBridgeProvider.overrideWithValue(api)]);
      final container = ProviderScope.containerOf(tester.element(find.byType(ConsoleCryptApp)));
      container.read(routerProvider).go(AppRoutes.remoteFiles);
      await settle(tester);
      expect(find.text('Amazon S3'), findsNothing);
      await tapKey(tester, 'storage-new');
      await tester.tap(find.text('Amazon S3').last);
      await settle(tester);
      await tester.tap(find.text(label).last);
      await settle(tester);
      for (final e in {
        if (kind == 'smb') ...{
          'Host': 'nas.test',
          'Share name': 'docs',
          'Username': 'tester',
          'Domain (optional)': 'LAB',
        } else if (kind == 'nfs') ...{
          'Host': 'nas.test',
          'Export path': '/docs',
        } else ...{
          'Endpoint URL': 'https://storage.example.net',
          'Bucket': 'example',
          'Access key ID': 'tester',
        },
        'Connection name': 'Project files',
      }.entries) {
        final field = find.widgetWithText(TextField, e.key);
        await tester.ensureVisible(field);
        await tester.enterText(field, e.value);
      }
      await tapKey(tester, 'storage-save');
      expect(api.kind, isNull);
      final savedRow = find.byKey(const ValueKey('storage-row-Project files'));
      final play = find.descendant(of: savedRow, matching: find.byIcon(Icons.play_arrow_rounded));
      final connectButton = find
          .ancestor(of: play, matching: find.byWidgetPredicate((w) => w is GlassButton || w is GlassIconButton))
          .first;
      final more = find.byKey(const ValueKey('storage-menu-Project files'));
      expect(tester.getRect(more).left - tester.getRect(connectButton).right, 8);
      await tapKey(tester, 'storage-row-Project files');
      if (kind != 'nfs') {
        final secret = find.byType(EditableText).evaluate().singleWhere((e) => (e.widget as EditableText).obscureText);
        await tester.enterText(find.byWidget(secret.widget), 'fixture');
        if (kind == 'ceph') await tester.tap(find.byType(CheckboxListTile));
        await tester.tap(find.text('Connect').last);
        await settle(tester);
      }
      expect(api.kind, kind);
      final saved = container.read(credentialsProvider).requireValue.singleWhere((c) => c.storage != null);
      expect(api.usedId, saved.id.value);
      expect(api.lastInput, everyElement(0));
      expect(saved.secretId != null, kind != 'nfs' && kind != 'ceph');
      expect(saved.storage, isNot(contains('fixture')));
      expect(backend.settings.currentLocal.remoteFileConnections, isEmpty);
      final folder = find.text('reports');
      final panel = find.byKey(const ValueKey('storage-file-panel'));
      expect(find.descendant(of: panel, matching: folder), findsOneWidget);
      final panelBounds = tester.getRect(panel);
      expect(panelBounds.top, greaterThan(tester.getRect(find.byKey(const ValueKey('storage-files-view'))).bottom));

      final row = find.ancestor(of: folder, matching: find.byType(InkWell)).first;
      expect(tester.getSize(row).height, lessThanOrEqualTo(36));
      await tapKey(tester, 'storage-files-view');
      expect(find.descendant(of: panel, matching: find.byType(GridView)), findsOneWidget);
      await tester.tap(find.text('reports'));
      await settle(tester);
      final file = find.text('notes.txt');
      if (size.width > 600) {
        final mouse = await tester.startGesture(
          tester.getCenter(file),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await mouse.up();
      } else {
        await tester.longPress(file);
      }
      await settle(tester);
      expect(find.text('Download'), findsOneWidget);
      await tester.tap(find.text('Preview').last);
      await settle(tester);
      expect(find.text('example'), findsOneWidget);
      await tester.tap(find.text('Close').last);
      await settle(tester);
      if (size.width > 600) {
        final drop = tester.widget<OsFileDropTarget>(find.byType(OsFileDropTarget).last);
        drop.onDrop(['/local/notes.txt'], Offset.zero);
        await settle(tester);
        await tester.tap(find.text('Cancel').last);
        await settle(tester);
        expect(api.calls, isNot(contains('confirmed overwrite')));
        drop.onDrop(['/local/notes.txt'], Offset.zero);
        await settle(tester);
        await tester.tap(find.text('Replace').last);
        await settle(tester);
        expect(api.calls, containsAllInOrder(['upload reports/notes.txt', 'confirmed overwrite']));
      }
      final tab = find.byKey(const ValueKey('storage-tab-session1'));
      await tester.tap(find.descendant(of: tab, matching: find.byIcon(Icons.close_rounded)));
      await settle(tester);
      expect(api.calls, containsAllInOrder(['list ', 'list reports', 'preview reports/notes.txt', 'disconnect']));
      await tapKey(tester, 'storage-row-Project files');
      if (kind == 'ceph') {
        expect(find.byType(CheckboxListTile), findsOneWidget);
        await tester.tap(find.text('Cancel').last);
        await settle(tester);
      } else {
        expect(find.byType(CheckboxListTile), findsNothing);
        expect(api.lastInput, isEmpty);
        expect(find.byKey(const ValueKey('storage-file-panel')), findsOneWidget);
      }
    });
  }
}
