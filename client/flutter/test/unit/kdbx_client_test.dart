import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/keepass/kdbx_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kdbx/kdbx.dart';

void main() {
  const fixtures = 'test/fixtures/keepass';
  late Directory temp;
  late KdbxClient client;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('consolecrypt-kdbx-test-');
    client = await KdbxClient.start();
  });
  tearDown(() async {
    client.close();
    await temp.delete(recursive: true);
  });
  List<KdbxData> rows(KdbxData data, String key) => [for (final row in data[key]! as List<Object?>) row! as KdbxData];

  test('standard entry icon persists across reopen and can be reset', () async {
    final path = await File('$fixtures/argon2id.kdbx').copy('${temp.path}/icons.kdbx');
    final before = await client.open(path.path, SecretText('fixture-password'));
    final entry = rows(before, 'entries').first;
    final id = entry['id'], group = entry['group'];
    final edit = (await client.request('get', {'id': id}))! as KdbxData;
    await client.request('put', {...edit, 'id': id, 'group': group, 'icon': KdbxIcon.NetworkServer.index});
    await client.request('save');
    final reopened = await client.open(path.path, SecretText('fixture-password'));
    expect(rows(reopened, 'entries').singleWhere((row) => row['id'] == id)['icon'], KdbxIcon.NetworkServer.index);
    final reset =
        (await client.request('put', {...edit, 'id': id, 'group': group, 'icon': KdbxIcon.Key.index}))! as KdbxData;
    expect(rows(reset, 'entries').singleWhere((row) => row['id'] == id)['icon'], KdbxIcon.Key.index);
  });

  test('shared custom icon persists on a record and a group', () async {
    final path = await File('$fixtures/argon2id.kdbx').copy('${temp.path}/custom-icon.kdbx');
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jc5sAAAAASUVORK5CYII=',
    );
    final before = await client.open(path.path, SecretText('fixture-password'));
    final entry = rows(before, 'entries').first;
    final id = entry['id'];
    final fields = (await client.request('get', {'id': id}))! as KdbxData;
    await client.request('put', {...fields, 'id': id, 'group': entry['group'], 'customIcon': png});
    await client.request('group', {'name': 'Icon fixture', 'customIcon': png});
    await client.request('save');

    final reopened = await client.open(path.path, SecretText('fixture-password'));
    final entryIcon = rows(reopened, 'entries').singleWhere((row) => row['id'] == id)['iconId'];
    final group = rows(reopened, 'groups').singleWhere((row) => row['label'] == 'Icon fixture');
    expect(entryIcon, isNotNull);
    expect(group['iconId'], entryIcon);
    expect((reopened['icons']! as Map)[entryIcon], png);
    final changed =
        (await client.request('renameGroup', {
              'id': group['id'],
              'name': 'Icon fixture',
              'icon': KdbxIcon.Folder.index,
            }))!
            as KdbxData;
    expect(rows(changed, 'groups').singleWhere((row) => row['id'] == group['id'])['iconId'], isNull);
    expect(rows(changed, 'entries').singleWhere((row) => row['id'] == id)['iconId'], entryIcon);
  });

  test('remote bytes, custom API fields and composite-key reopening preserve KDBX encryption', () async {
    final encrypted = await File('$fixtures/argon2id.kdbx').readAsBytes();
    var data = await client.openSource(
      'https://dav.example/vault.kdbx',
      password: SecretText('fixture-password'),
      encrypted: encrypted,
    );
    final hash = (await client.request('compositeKey'))! as Uint8List;
    data =
        (await client.request('put', {
              'Title': 'API service',
              'UserName': 'service-user',
              'Password': 'service-secret',
              'URL': '',
              'Notes': 'Visible note\nSecond line',
              'custom': {'API Key': 'api-secret', 'Token': 'api-token'},
            }))!
            as KdbxData;
    final entry = rows(data, 'entries').singleWhere((e) => e['title'] == 'API service');
    expect(entry['fields'], containsAll(['API Key', 'Token']));
    expect(entry['notes'], 'Visible note\nSecond line');
    expect(jsonEncode(data), isNot(contains('service-secret')));
    expect(jsonEncode(data), isNot(contains('api-secret')));
    expect(await client.request('field', {'id': entry['id'], 'key': 'API Key'}), 'api-secret');
    final saved = (await client.request('export'))! as Uint8List;
    expect(utf8.decode(saved, allowMalformed: true), isNot(contains('Visible note')));
    final exported = Directory('build/kdbx-interoperability');
    await exported.create(recursive: true);
    await File('${exported.path}/webdav-export.kdbx').writeAsBytes(saved);
    expect(utf8.decode(saved, allowMalformed: true), isNot(contains('api-secret')));
    final second = await KdbxClient.start();
    addTearDown(second.close);
    final reopened = await second.openSource('https://dav.example/vault.kdbx', encrypted: saved, compositeKey: hash);
    hash.fillRange(0, hash.length, 0);
    final same = rows(reopened, 'entries').singleWhere((e) => e['title'] == 'API service');
    expect(await second.request('field', {'id': same['id'], 'key': 'API Key'}), 'api-secret');
    expect(await second.request('field', {'id': same['id'], 'key': 'Password'}), 'service-secret');
    expect(reopened['dirty'], false);
    await expectLater(second.request('save'), throwsA(isA<KdbxFailure>().having((e) => e.code, 'code', 'unsupported')));
  });

  for (final name in [
    'v3.kdbx',
    'aes4.kdbx',
    'chacha20.kdbx',
    'argon2d.kdbx',
    'argon2id.kdbx',
    'keyfile.kdbx',
    'xmlkey.kdbx',
    'keyonly.kdbx',
  ]) {
    test('opens, edits and saves $name while preserving encryption and metadata', () async {
      final target = await File('$fixtures/$name').copy('${temp.path}/$name');
      final original = await target.readAsBytes();
      final password = name == 'v3.kdbx'
          ? 'FooBar'
          : name == 'keyonly.kdbx'
          ? ''
          : 'fixture-password';
      String? keyFile;
      if (name == 'keyfile.kdbx' || name == 'keyonly.kdbx') {
        final syntheticKey = File('${temp.path}/binary.key');
        await syntheticKey.writeAsBytes(List<int>.generate(32, (index) => index));
        keyFile = syntheticKey.path;
      } else if (name == 'xmlkey.kdbx') {
        keyFile = '$fixtures/keyfile.keyx';
      }
      final secret = SecretText(password);
      final data = await client.open(target.path, secret, keyFile: keyFile);
      expect(secret.isWiped, isTrue);
      expect(jsonEncode(data), isNot(contains('updated-password')));
      final entry = rows(data, 'entries').first;
      final fields = (await client.request('get', {'id': entry['id']}))! as KdbxData;
      final update = {
        ...fields,
        'id': entry['id'],
        'group': entry['group'],
        'Title': 'Edited title',
        'Password': 'new-password',
      };
      await client.request('put', update);
      final saved = (await client.request('save'))! as KdbxData;
      expect(saved['dirty'], isFalse);
      final backups = await temp.list().where((e) => e.path.endsWith('.bak')).toList();
      expect(backups, hasLength(1));
      expect(await File(backups.single.path).readAsBytes(), original);
      final bytes = await target.readAsBytes();
      expect(bytes, isNot(original));
      expect(utf8.decode(bytes, allowMalformed: true), isNot(contains('new-password')));
      final credentials = Credentials.composite(
        password.isEmpty && keyFile != null ? null : ProtectedValue.fromString(password),
        keyFile == null ? null : await File(keyFile).readAsBytes(),
      );
      final opened = await KdbxFormat().read(bytes, credentials);
      addTearDown(opened.dispose);
      final changed = opened.body.rootGroup.getAllEntries().firstWhere((e) => e.label == 'Edited title');
      expect(changed.getString(KdbxKeyCommon.PASSWORD)!.getText(), 'new-password');
      if (name != 'v3.kdbx') {
        expect(changed.getString(KdbxKey('Custom protected'))!.getText(), 'custom-secret');
        expect(changed.getString(KdbxKey('Custom protected')), isA<ProtectedValue>());
        expect(changed.binaryEntries.single.value.value, utf8.encode('attachment bytes'));
        expect(changed.history.length, greaterThanOrEqualTo(2));
      }
      // An independent Python oracle can read the retained test output too.
      final oracleOutput = Directory('build/kdbx-interoperability');
      await oracleOutput.create(recursive: true);
      await target.copy('${oracleOutput.path}/$name');
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  for (final fixture in ['v3.kdbx', 'aes4.kdbx', 'argon2id.kdbx']) {
    test('group rename and recycle preserve nested records and reopen in $fixture', () async {
      final password = fixture == 'v3.kdbx' ? 'FooBar' : 'fixture-password';
      final target = await File('$fixtures/$fixture').copy('${temp.path}/groups.kdbx');
      var data = await client.open(target.path, SecretText(password));
      final root = data['root'];
      final entry = rows(data, 'entries').first;
      final originalSecret = await client.request('field', {'id': entry['id'], 'key': 'Password'});
      data = (await client.request('group', {'name': 'Parent'}))! as KdbxData;
      final parent = rows(data, 'groups').singleWhere((g) => g['label'] == 'Parent')['id'];
      data = (await client.request('group', {'name': 'Child', 'parent': parent}))! as KdbxData;
      final child = rows(data, 'groups').singleWhere((g) => g['label'] == 'Child')['id'];
      await client.request('move', {'id': entry['id'], 'group': child});
      data = (await client.request('renameGroup', {'id': parent, 'name': '  Renamed parent  '}))! as KdbxData;
      expect(rows(data, 'groups').singleWhere((g) => g['id'] == parent)['label'], 'Renamed parent');
      expect(rows(data, 'groups').singleWhere((g) => g['id'] == child)['name'], contains('Renamed parent / Child'));
      expect(rows(data, 'entries').singleWhere((e) => e['id'] == entry['id'])['group'], child);
      await expectLater(
        client.request('renameGroup', {'id': parent, 'name': '   '}),
        throwsA(isA<KdbxFailure>().having((e) => e.code, 'code', 'name')),
      );
      for (final action in ['renameGroup', 'deleteGroup']) {
        for (final id in [root, 'missing-group']) {
          await expectLater(
            client.request(action, {'id': id, 'name': 'Forbidden'}),
            throwsA(isA<KdbxFailure>().having((e) => e.code, 'code', 'group')),
          );
        }
      }
      data = (await client.request('deleteGroup', {'id': parent}))! as KdbxData;
      for (final id in [parent, child]) {
        expect(rows(data, 'groups').singleWhere((g) => g['id'] == id)['recycled'], isTrue);
      }
      expect(rows(data, 'entries').singleWhere((e) => e['id'] == entry['id'])['recycled'], isTrue);
      final bin = rows(data, 'groups').singleWhere((g) => g['id'] == parent)['parent'];
      for (final id in [bin, parent, child]) {
        for (final action in ['renameGroup', 'deleteGroup']) {
          await expectLater(
            client.request(action, {'id': id, 'name': 'Forbidden'}),
            throwsA(isA<KdbxFailure>().having((e) => e.code, 'code', 'group')),
          );
        }
      }
      await client.request('save');
      expect(utf8.decode(await target.readAsBytes(), allowMalformed: true), isNot(contains('Renamed parent')));
      final reopened = await KdbxClient.start();
      addTearDown(reopened.close);
      data = await reopened.open(target.path, SecretText(password));
      expect(data['root'], root);
      expect(rows(data, 'groups').singleWhere((g) => g['id'] == child)['parent'], parent);
      expect(rows(data, 'groups').singleWhere((g) => g['id'] == parent)['label'], 'Renamed parent');
      expect(rows(data, 'entries').singleWhere((e) => e['id'] == entry['id'])['recycled'], isTrue);
      expect(await reopened.request('field', {'id': entry['id'], 'key': 'Password'}), originalSecret);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  for (final fixture in ['v3.kdbx', 'aes4.kdbx', 'argon2id.kdbx']) {
    test('permanent deletion and empty trash remove groups AND entries and persist in $fixture', () async {
      final password = fixture == 'v3.kdbx' ? 'FooBar' : 'fixture-password';
      final target = await File('$fixtures/$fixture').copy('${temp.path}/purge.kdbx');
      var data = await client.open(target.path, SecretText(password));
      final root = data['root'];
      final liveIds = rows(data, 'entries').where((row) => row['recycled'] != true).map((row) => row['id']).toSet();
      Future<Object?> group(String name, Object? parent) async {
        final before = rows(data, 'groups').map((row) => row['id']).toSet();
        data = (await client.request('group', {'name': name, 'parent': parent}))! as KdbxData;
        return rows(data, 'groups').singleWhere((row) => !before.contains(row['id']))['id'];
      }

      Future<Object?> entry(String name, Object? parent) async {
        data =
            (await client.request('put', {
                  'Title': name,
                  'UserName': '',
                  'Password': 'secret-$name',
                  'URL': '',
                  'Notes': '',
                  'group': parent,
                }))!
                as KdbxData;
        return rows(data, 'entries').singleWhere((row) => row['title'] == name)['id'];
      }

      final ordinaryTrash = await group('Trash', root);
      final kept = await entry('Keep outside trash', ordinaryTrash);
      final parent = await group('Discard parent', root);
      final child = await group('Discard child', parent);
      final nested = await entry('Nested discarded record', child);
      final direct = await entry('Direct discarded record', root);
      await client.request('deleteGroup', {'id': parent});
      data = (await client.request('delete', {'id': direct}))! as KdbxData;
      final bin = data['recycleBin'];
      expect(bin, isNotNull);
      expect(bin, isNot(ordinaryTrash));
      for (final id in [root, ordinaryTrash, bin, 'missing']) {
        await expectLater(client.request('purgeGroup', {'id': id}), throwsA(isA<KdbxFailure>()));
      }
      await expectLater(client.request('purgeEntry', {'id': kept}), throwsA(isA<KdbxFailure>()));
      await expectLater(client.request('emptyTrash', {'id': ordinaryTrash}), throwsA(isA<KdbxFailure>()));
      data = (await client.request('purgeGroup', {'id': child}))! as KdbxData;
      expect(rows(data, 'groups').any((row) => row['id'] == child), isFalse);
      expect(rows(data, 'entries').any((row) => row['id'] == nested), isFalse);
      expect(rows(data, 'entries').any((row) => row['id'] == direct), isTrue);
      data = (await client.request('purgeEntry', {'id': direct}))! as KdbxData;
      expect(rows(data, 'entries').any((row) => row['id'] == direct), isFalse);
      final otherChild = await group('Other discarded child', parent);
      final otherNested = await entry('Other nested record', otherChild);
      final otherDirect = await entry('Other direct record', bin);
      final removed = {parent, child, nested, direct, otherChild, otherNested, otherDirect};
      data = (await client.request('emptyTrash', {'id': bin}))! as KdbxData;
      expect(data['recycleBin'], bin);
      expect(rows(data, 'groups').where((row) => row['recycled'] == true).map((row) => row['id']), [bin]);
      expect(rows(data, 'entries').any((row) => row['recycled'] == true), isFalse);
      expect(rows(data, 'entries').map((row) => row['id']).toSet(), {...liveIds, kept});
      expect(await client.request('field', {'id': kept, 'key': 'Password'}), 'secret-Keep outside trash');
      await client.request('save');
      final check = await KdbxClient.start();
      addTearDown(check.close);
      data = await check.open(target.path, SecretText(password));
      expect(data['recycleBin'], bin);
      expect(rows(data, 'groups').any((row) => removed.contains(row['id'])), isFalse);
      expect(rows(data, 'entries').any((row) => removed.contains(row['id'])), isFalse);
      expect(rows(data, 'entries').map((row) => row['id']).toSet(), {...liveIds, kept});
      final decoded = await KdbxFormat().read(
        await target.readAsBytes(),
        Credentials(ProtectedValue.fromString(password)),
      );
      addTearDown(decoded.dispose);
      expect(decoded.body.deletedObjects.map((obj) => obj.uuid.toString()).toSet(), containsAll(removed));
      final empty = (await check.request('emptyTrash', {'id': bin}))! as KdbxData;
      expect(empty['dirty'], isFalse);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  test('clearing an absent bin never creates one or deletes live objects', () async {
    final data = await client.open('${temp.path}/absent.kdbx', SecretText('demo'), create: true);
    expect(data['recycleBin'], isNull);
    await expectLater(client.request('emptyTrash', {'id': data['root']}), throwsA(isA<KdbxFailure>()));
    final after = (await client.request('snapshot'))! as KdbxData;
    expect(after['recycleBin'], isNull);
    expect(after['dirty'], isFalse);
  });

  test('invalid metadata pointing the recycle bin at the root cannot authorize purging live data', () async {
    final file = KdbxFormat().create(Credentials(ProtectedValue.fromString('demo')), 'Invalid bin');
    addTearDown(file.dispose);
    final child = file.createGroup(parent: file.body.rootGroup, name: 'Keep this folder');
    final entry = KdbxEntry.create(file, child);
    entry.setString(KdbxKeyCommon.TITLE, PlainValue('Keep this entry'));
    child.addEntry(entry);
    file.body.meta.recycleBinUUID.set(file.body.rootGroup.uuid);
    final path = '${temp.path}/invalid-bin.kdbx';
    final bytes = await file.save();
    await File(path).writeAsBytes(bytes);
    await client.open(path, SecretText('demo'));
    for (final (action, id) in [
      ('emptyTrash', file.body.rootGroup.uuid.toString()),
      ('purgeGroup', child.uuid.toString()),
      ('purgeEntry', entry.uuid.toString()),
    ]) {
      await expectLater(client.request(action, {'id': id}), throwsA(isA<KdbxFailure>()));
    }
    final data = (await client.request('snapshot'))! as KdbxData;
    expect(data['dirty'], isFalse);
    expect(rows(data, 'entries').single['id'], entry.uuid.toString());
    expect(await File(path).readAsBytes(), bytes);
  });

  test('cleared remote KDBX export excludes every trashed group and entry', () async {
    final bytes = await File('$fixtures/argon2id.kdbx').readAsBytes();
    var data = await client.openSource(
      'https://dav.example/Vault.kdbx',
      password: SecretText('fixture-password'),
      encrypted: bytes,
    );
    final entry = rows(data, 'entries').single['id'];
    data = (await client.request('delete', {'id': entry}))! as KdbxData;
    data = (await client.request('emptyTrash', {'id': data['recycleBin']}))! as KdbxData;
    final encrypted = (await client.request('export'))! as Uint8List;
    final check = await KdbxClient.start();
    addTearDown(check.close);
    final reopened = await check.openSource(
      'https://dav.example/Vault.kdbx',
      password: SecretText('fixture-password'),
      encrypted: encrypted,
    );
    expect(rows(reopened, 'entries'), isEmpty);
    expect(rows(reopened, 'groups').where((row) => row['recycled'] == true).map((row) => row['id']), [
      data['recycleBin'],
    ]);
  });

  test('a parent of the recycle bin cannot be recycled into its own descendant', () async {
    final file = KdbxFormat().create(Credentials(ProtectedValue.fromString('demo-only')), 'Nested bin');
    addTearDown(file.dispose);
    final parent = file.createGroup(parent: file.body.rootGroup, name: 'Contains recycle bin');
    final bin = file.createGroup(parent: parent, name: 'Recycle bin');
    file.body.meta.recycleBinUUID.set(bin.uuid);
    file.body.meta.recycleBinEnabled.set(true);
    final entry = KdbxEntry.create(file, parent);
    entry.setString(KdbxKeyCommon.TITLE, PlainValue('Retain this record'));
    entry.setString(KdbxKeyCommon.PASSWORD, ProtectedValue.fromString('retain-this-secret'));
    parent.addEntry(entry);
    final path = '${temp.path}/nested-bin.kdbx';
    await File(path).writeAsBytes(await file.save());
    final original = await File(path).readAsBytes();
    await client.open(path, SecretText('demo-only'));
    await expectLater(
      client.request('deleteGroup', {'id': parent.uuid.toString()}),
      throwsA(isA<KdbxFailure>().having((e) => e.code, 'code', 'group')),
    );
    final data = (await client.request('snapshot'))! as KdbxData;
    expect(rows(data, 'groups').singleWhere((g) => g['id'] == parent.uuid.toString())['containsRecycleBin'], isTrue);
    expect(rows(data, 'groups').any((g) => g['id'] == parent.uuid.toString()), isTrue);
    expect(await client.request('field', {'id': entry.uuid.toString(), 'key': 'Password'}), 'retain-this-secret');
    expect(data['dirty'], isFalse);
    expect(await File(path).readAsBytes(), original);
    await client.request('renameGroup', {'id': parent.uuid.toString(), 'name': 'Safely renamed'});
    await client.request('save');
    final reopened = await KdbxClient.start();
    addTearDown(reopened.close);
    await reopened.open(path, SecretText('demo-only'));
    expect(await reopened.request('field', {'id': entry.uuid.toString(), 'key': 'Password'}), 'retain-this-secret');
  });

  test('wrong password and externally modified files never overwrite the source', () async {
    final file = await File('$fixtures/argon2id.kdbx').copy('${temp.path}/conflict.kdbx');
    final original = await file.readAsBytes();
    await expectLater(
      client.open(file.path, SecretText('wrong')),
      throwsA(isA<KdbxFailure>().having((e) => e.code, 'code', 'key')),
    );
    expect(await file.readAsBytes(), original);
    await client.open(file.path, SecretText('fixture-password'));
    await file.writeAsBytes([...original, 42]);
    await expectLater(client.request('save'), throwsA(isA<KdbxFailure>().having((e) => e.code, 'code', 'changed')));
    expect(await file.readAsBytes(), [...original, 42]);
  });

  test('creates a database, group and entry; deletion moves the entry to recycle bin', () async {
    final file = '${temp.path}/created.kdbx';
    final created = await client.open(file, SecretText('new-master-password'), create: true);
    final root = rows(created, 'groups').single['id'];
    final grouped = (await client.request('group', {'name': 'Operations', 'parent': root}))! as KdbxData;
    final group = rows(grouped, 'groups').firstWhere((g) => (g['name']! as String).endsWith('Operations'))['id'];
    final withEntry =
        (await client.request('put', {
              'group': group,
              'Title': 'New entry',
              'UserName': 'bob',
              'Password': 'entry-secret',
              'URL': '',
              'Notes': '',
            }))!
            as KdbxData;
    final id = rows(withEntry, 'entries').single['id'];
    final deleted = (await client.request('delete', {'id': id}))! as KdbxData;
    expect(rows(deleted, 'entries').single['group'], isNot(group));
    await client.request('save');
    client.close();
    client = await KdbxClient.start();
    final reopened = await client.open(file, SecretText('new-master-password'));
    expect(rows(reopened, 'entries'), hasLength(1));
    final output = Directory('build/kdbx-interoperability');
    await output.create(recursive: true);
    await File(file).copy('${output.path}/created.kdbx');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('closing cancels pending work and rejects subsequent requests', () async {
    final pending = client.open('$fixtures/argon2id.kdbx', SecretText('fixture-password'));
    final check = expectLater(pending, throwsA(isA<KdbxFailure>().having((e) => e.code, 'code', 'closed')));
    client.close();
    await check;
    await expectLater(client.request('snapshot'), throwsA(isA<KdbxFailure>()));
  });

  test('unsafe Argon2 parameters are rejected before key derivation', () async {
    for (final parameters in [(512 * 1024 * 1024, 3), (64 * 1024 * 1024, 0), (1024, 3)]) {
      final file = KdbxFormat().create(Credentials(ProtectedValue.fromString('test-only')), 'Limits');
      addTearDown(file.dispose);
      final kdf = file.header.readKdfParameters;
      KdfField.memory.write(kdf, parameters.$1);
      KdfField.iterations.write(kdf, parameters.$2);
      KdfField.parallelism.write(kdf, 16);
      file.header.writeKdfParameters(kdf);
      await expectLater(file.save(), throwsA(isA<KdbxUnsupportedException>()));
    }
  });

  test('case-colliding custom fields are refused without changing the original', () async {
    for (final name in ['case-collision.kdbx', 'binary-collision.kdbx']) {
      final file = await File('$fixtures/$name').copy('${temp.path}/$name');
      final before = await file.readAsBytes();
      await expectLater(
        client.open(file.path, SecretText('fixture-password')),
        throwsA(isA<KdbxFailure>().having((e) => e.code, 'code', 'unsupported')),
      );
      expect(await file.readAsBytes(), before);
    }
  });

  test('XML v2 key files with an invalid integrity hash are refused', () async {
    final text = await File('$fixtures/keyfile.keyx').readAsString();
    final broken = text.replaceFirst(RegExp('Hash="[A-F0-9]+"'), 'Hash="00000000"');
    expect(() => KeyFileCredentials(Uint8List.fromList(utf8.encode(broken))), throwsA(isA<KdbxInvalidKeyException>()));
  });
}
