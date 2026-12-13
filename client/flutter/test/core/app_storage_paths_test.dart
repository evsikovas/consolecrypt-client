import 'dart:convert';
import 'dart:io';

import 'package:consolecrypt/core/storage/app_storage_paths.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory home, targetCore, targetAi, currentCore, legacyCore, currentAi, legacyAi;

  setUp(() {
    home = Directory.systemTemp.createTempSync('cc-storage-paths-');
    targetCore = Directory('${home.path}/.consolecrypt');
    targetAi = Directory('${targetCore.path}/local-ai');
    currentCore = Directory('${home.path}/Library/Application Support/io.consolecrypt.ConsoleCrypt');
    currentAi = Directory('${home.path}/Library/Application Support/ConsoleCrypt/local-ai');
    final legacyHome = '${home.path}/Library/Containers/io.consolecrypt.consolecrypt/Data';
    legacyCore = Directory('$legacyHome/Library/Application Support/io.consolecrypt.ConsoleCrypt');
    legacyAi = Directory('$legacyHome/Library/Application Support/ConsoleCrypt/local-ai');
  });
  tearDown(() => home.deleteSync(recursive: true));

  Future<AppStoragePaths> resolve({Map<String, String> extra = const {}, bool migrate = true}) =>
      AppStoragePaths.resolve(platform: 'macos', environment: {'HOME': home.path, ...extra}, migrate: migrate);

  File fixture(Directory root, String name, String contents) {
    final file = File('${root.path}/$name');
    file.parent.createSync(recursive: true);
    return file..writeAsStringSync(contents);
  }

  Matcher failure(AppStorageFailure value) =>
      throwsA(isA<AppStorageException>().having((error) => error.failure, 'failure', value));

  void posixTest(String description, Future<void> Function() body) =>
      test(description, body, skip: Platform.isWindows ? 'POSIX filesystem fixture' : false);

  posixTest('new install resolves ~/.consolecrypt without creating it', () async {
    final paths = await resolve();
    expect(paths.coreRoot!.path, targetCore.path);
    expect(paths.localAiRoot!.path, targetAi.path);
    expect(paths.needsMigration, isFalse);
    expect(home.listSync(), isEmpty);
  });

  posixTest('standard and sandbox storage migrate once and remain stable on restart', () async {
    fixture(currentCore, 'profiles/fixture/vault.db', 'standard encrypted vault');
    fixture(legacyAi, 'models/legacy.gguf', 'synthetic GGUF');
    var paths = await resolve();
    expect(paths.coreRoot!.path, targetCore.path);
    expect(paths.localAiRoot!.path, targetAi.path);
    expect(File('${targetCore.path}/profiles/fixture/vault.db').readAsStringSync(), 'standard encrypted vault');
    expect(File('${targetAi.path}/models/legacy.gguf').readAsStringSync(), 'synthetic GGUF');
    expect(currentCore.existsSync(), isFalse);
    expect(legacyAi.existsSync(), isFalse);
    paths = await resolve();
    expect(paths.needsMigration, isFalse);
    expect(paths.coreRoot!.path, targetCore.path);
  });

  posixTest('migration plan is visible before any data moves', () async {
    final vault = fixture(legacyCore, 'profiles/fixture/vault.db', 'encrypted vault');
    final planned = await resolve(migrate: false);
    expect(planned.needsMigration, isTrue);
    expect(planned.coreMigrationSource!.path, legacyCore.path);
    expect(vault.readAsStringSync(), 'encrypted vault');
    expect(targetCore.existsSync(), isFalse);
    final migrated = await planned.migrateLegacyStorage();
    expect(migrated.needsMigration, isFalse);
    expect(File('${targetCore.path}/profiles/fixture/vault.db').readAsStringSync(), 'encrypted vault');
  });

  posixTest('explicit false preference and profile index survive sandbox migration', () async {
    fixture(legacyCore, 'profiles.json', '{}');
    final settings = fixture(
      legacyCore,
      'ui-state.json',
      jsonEncode({
        'local_settings': jsonEncode({'prefer_device_local_ai': false}),
      }),
    );
    final original = settings.readAsStringSync();
    await resolve();
    final store = jsonDecode(File('${targetCore.path}/ui-state.json').readAsStringSync()) as Map<String, dynamic>;
    expect((jsonDecode(store['local_settings'] as String) as Map<String, dynamic>)['prefer_device_local_ai'], false);
    expect(File('${targetCore.path}/ui-state.json').readAsStringSync(), original);
    expect(File('${targetCore.path}/profiles.json').readAsStringSync(), '{}');
  });

  for (final component in ['core', 'AI']) {
    posixTest('two populated legacy $component roots fail without moving either', () async {
      final current = component == 'core' ? currentCore : currentAi;
      final legacy = component == 'core' ? legacyCore : legacyAi;
      final a = fixture(current, 'owned.txt', 'current');
      final b = fixture(legacy, 'owned.txt', 'legacy');
      await expectLater(
        resolve(),
        failure(component == 'core' ? AppStorageFailure.coreConflict : AppStorageFailure.localAiConflict),
      );
      expect(a.readAsStringSync(), 'current');
      expect(b.readAsStringSync(), 'legacy');
      expect(targetCore.existsSync(), isFalse);
    });
  }

  posixTest('populated target and legacy source conflict without overwriting either', () async {
    final target = fixture(targetCore, 'profiles.json', 'target');
    final legacy = fixture(currentCore, 'profiles.json', 'legacy');
    await expectLater(resolve(), failure(AppStorageFailure.coreConflict));
    expect(target.readAsStringSync(), 'target');
    expect(legacy.readAsStringSync(), 'legacy');
  });

  posixTest('empty target directories do not hide populated legacy storage', () async {
    targetCore.createSync(recursive: true);
    targetAi.createSync(recursive: true);
    fixture(currentCore, 'ui-state.json', '{}');
    fixture(currentAi, 'selection.json', '{}');
    final paths = await resolve();
    expect(paths.coreRoot!.path, targetCore.path);
    expect(File('${targetCore.path}/ui-state.json').readAsStringSync(), '{}');
    expect(File('${targetAi.path}/selection.json').readAsStringSync(), '{}');
  });

  posixTest('explicit portable core is respected while AI still migrates', () async {
    fixture(currentCore, 'ui-state.json', '{}');
    fixture(legacyAi, 'models/model.gguf', 'synthetic model');
    final portable = Directory('${home.path}/portable');
    final paths = await resolve(extra: {'CONSOLECRYPT_DATA_DIR': portable.path});
    expect(paths.coreRoot!.path, portable.path);
    expect(paths.localAiRoot!.path, targetAi.path);
    expect(File('${targetAi.path}/models/model.gguf').readAsStringSync(), 'synthetic model');
    expect(portable.existsSync(), isFalse);
  });

  test('Linux and Windows legacy roots migrate to the same home layout', () async {
    for (final os in ['linux', 'windows']) {
      final root = Directory('${home.path}/$os');
      final legacy = Directory('${root.path}/legacy');
      final old = os == 'linux'
          ? Directory('${legacy.path}/consolecrypt')
          : Directory('${legacy.path}/consolecrypt/ConsoleCrypt/data');
      final env = os == 'linux'
          ? {'HOME': root.path, 'XDG_DATA_HOME': legacy.path}
          : {'USERPROFILE': root.path, 'LOCALAPPDATA': legacy.path};
      final fresh = await AppStoragePaths.resolve(platform: os, environment: env);
      expect(fresh.coreRoot!.path, '${root.path}/.consolecrypt');
      fixture(old, 'profiles.json', os);
      final paths = await AppStoragePaths.resolve(platform: os, environment: env);
      expect(paths.coreRoot!.path, '${root.path}/.consolecrypt');
      expect(File('${paths.coreRoot!.path}/profiles.json').readAsStringSync(), os);
    }
  });

  test('missing home fails and mobile private storage stays native', () async {
    await expectLater(
      AppStoragePaths.resolve(platform: 'macos', environment: {}),
      failure(AppStorageFailure.homeUnavailable),
    );
    final paths = await AppStoragePaths.resolve(platform: 'android', environment: {});
    expect(paths.coreRoot, isNull);
    expect(paths.localAiRoot, isNull);
  });

  posixTest('non-directory target is an error, not a new empty profile', () async {
    File(targetCore.path).writeAsStringSync('unexpected file');
    await expectLater(resolve(), failure(AppStorageFailure.unavailable));
    expect(File(targetCore.path).readAsStringSync(), 'unexpected file');
  });
}
