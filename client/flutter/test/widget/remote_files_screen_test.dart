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
    expect(secret, isNotEmpty);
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
      await tester.tap(find.text('Connect').last);
      await settle(tester);
      expect(api.kind, kind);
      final folder = find.text('reports');
      final row = find.ancestor(of: folder, matching: find.byType(InkWell)).first;
      expect(tester.getSize(row).height, lessThanOrEqualTo(36));
      await tapKey(tester, 'storage-files-view-cards');
      expect(find.byType(GridView), findsWidgets);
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
