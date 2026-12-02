import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/app/app.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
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
  final sealedValues = <String>[];
  Uint8List? lastInput;
  String? usedSeal;
  @override
  Future<String> sealAccessKey(Map<String, dynamic> config, Uint8List secret) async {
    final clear = utf8.decode(secret);
    expect(config.toString(), isNot(contains(clear)));
    lastInput = secret;
    sealedValues.add(clear);
    return 'encrypted-${sealedValues.length}';
  }

  @override
  Future<String> connect(Map<String, dynamic> config, Uint8List secret) async {
    expect(config['scope'], isNotEmpty);
    final location = config['connection'] as Map<String, dynamic>;
    expect(location.containsKey('secret'), isFalse);
    if (location['kind'] == 'smb') {
      expect(location['username'], 'tester');
      expect(location['domain'], 'LAB');
      expect(location['share'], 'docs');
      expect(utf8.decode(secret), 'fixture');
    }
    usedSeal = config['sealed_access_key'] as String?;
    if (usedSeal == null) {
      expect(secret, isNotEmpty);
    } else {
      expect(secret, isEmpty);
      expect(usedSeal, startsWith('encrypted-'));
    }
    kind = location['kind'] as String;
    return 'session';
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
    calls.add('disconnect');
  }
}

void main() {
  testWidgets('S3 retains a sealed key on rename and requires a fresh key for a new endpoint', (tester) async {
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
      final row = find.byKey(ValueKey('storage-row-$name'));
      await tester.tap(find.descendant(of: row, matching: find.byType(PopupMenuButton<String>)));
      await settle(tester);
      await tester.tap(find.text('Edit').last);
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
    expect(api.sealedValues, ['  original secret  ']);
    expect(api.lastInput, everyElement(0));
    String metadata() => backend.settings.currentLocal.remoteFileConnections.values.single;
    expect(metadata(), contains('encrypted-1'));
    expect(metadata(), isNot(contains('original secret')));
    await edit('Files');
    await put('Connection name', 'Archive');
    await tapKey(tester, 'storage-save');
    expect(api.sealedValues, hasLength(1));
    await tapKey(tester, 'storage-row-Archive');
    expect(api.usedSeal, 'encrypted-1');
    await tester.tap(find.byTooltip('Back').last);
    await settle(tester);
    await edit('Archive');
    await put('Endpoint URL', 'https://other.example.net');
    await tapKey(tester, 'storage-save');
    expect(find.text('Enter a new key for the changed connection.'), findsOneWidget);
    expect(metadata(), isNot(contains('other.example.net')));
    await tester.enterText(keyField, 'replacement secret');
    await tapKey(tester, 'storage-save');
    expect(metadata(), contains('encrypted-2'));
    expect(metadata(), isNot(contains('replacement secret')));
    await tapKey(tester, 'storage-row-Archive');
    expect(api.usedSeal, 'encrypted-2');
  });

  for (final (label, kind, size) in [
    ('MinIO', 'minio', const Size(390, 844)),
    ('Ceph (RGW)', 'ceph', const Size(1440, 900)),
    ('SMB', 'smb', const Size(900, 750)),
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
      await tapKey(tester, 'storage-row-Project files');
      final secret = find.byType(EditableText).evaluate().singleWhere((e) => (e.widget as EditableText).obscureText);
      await tester.enterText(find.byWidget(secret.widget), 'fixture');
      if (kind == 'ceph') await tester.tap(find.text('Remember the key on this device'));
      await tester.tap(find.text('Connect').last);
      await settle(tester);
      expect(api.kind, kind);
      if (kind != 'smb') {
        expect(api.sealedValues, kind == 'ceph' ? isEmpty : ['fixture']);
        final saved = backend.settings.currentLocal.remoteFileConnections.values.single;
        expect(saved, isNot(contains('fixture')));
        expect(saved.contains('sealed_access_key'), kind != 'ceph');
      }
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
      await tester.tap(find.byTooltip('Back').last);
      await settle(tester);
      expect(api.calls, containsAllInOrder(['list ', 'list reports', 'preview reports/notes.txt', 'disconnect']));
      expect(find.byKey(const ValueKey('storage-row-Project files')), findsOneWidget);
    });
  }
}
