import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

const _macContainerSuffix = '/Library/Containers/io.consolecrypt.consolecrypt/Data';

/// Resolved before the Rust core or the local model manager can create files.
final class AppStoragePaths {
  const AppStoragePaths({this.coreRoot, this.localAiRoot, this.coreMigrationSource, this.localAiMigrationSource});

  final Directory? coreRoot;
  final Directory? localAiRoot;
  final Directory? coreMigrationSource;
  final Directory? localAiMigrationSource;
  bool get needsMigration => coreMigrationSource != null || localAiMigrationSource != null;

  /// Explicit application roots are also used by native integration tests.
  factory AppStoragePaths.explicit(String coreRoot) =>
      AppStoragePaths(coreRoot: Directory(coreRoot), localAiRoot: Directory('$coreRoot/local-ai'));

  /// The home-directory layout is permanent. Legacy discovery remains here so
  /// every future version can migrate installations that skip several releases.
  static Future<AppStoragePaths> resolve({
    String? platform,
    Map<String, String>? environment,
    bool migrate = true,
  }) async {
    final os = platform ?? Platform.operatingSystem;
    if (os == 'android' || os == 'ios') return const AppStoragePaths();
    final env = environment ?? Platform.environment;
    var home = (os == 'windows' ? env['USERPROFILE'] ?? env['HOME'] : env['HOME']) ?? '';
    if (home.isEmpty || !Directory(home).isAbsolute) {
      throw const AppStorageException(AppStorageFailure.homeUnavailable);
    }
    while (home.endsWith('/') && home.length > 1) {
      home = home.substring(0, home.length - 1);
    }
    if (os == 'macos' && home.endsWith(_macContainerSuffix)) {
      home = home.substring(0, home.length - _macContainerSuffix.length);
    }
    if (home.isEmpty) throw const AppStorageException(AppStorageFailure.homeUnavailable);
    final target = Directory('$home/.consolecrypt');
    final explicitCore = env['CONSOLECRYPT_DATA_DIR'];
    final core = explicitCore != null && explicitCore.trim().isNotEmpty
        ? _StorageChoice(Directory(explicitCore).absolute)
        : await _select(target, _legacyCoreRoots(os, home, env), AppStorageFailure.coreConflict);
    final ai = await _select(
      Directory('${target.path}/local-ai'),
      _legacyAiRoots(os, home, env),
      AppStorageFailure.localAiConflict,
    );
    final paths = AppStoragePaths(
      coreRoot: core.target,
      localAiRoot: ai.target,
      coreMigrationSource: core.source,
      localAiMigrationSource: ai.source,
    );
    if (migrate && paths.needsMigration) {
      final migrated = await paths.migrateLegacyStorage();
      await _checkReadableFile(File('${migrated.coreRoot!.path}/ui-state.json'));
      await _checkReadableFile(File('${migrated.coreRoot!.path}/profiles.json'));
      return migrated;
    }
    await _checkReadableFile(File('${core.readRoot.path}/ui-state.json'));
    await _checkReadableFile(File('${core.readRoot.path}/profiles.json'));
    return paths;
  }

  Future<AppStoragePaths> migrateLegacyStorage() async {
    final core = coreMigrationSource;
    final ai = localAiMigrationSource;
    if (core != null) await _moveDirectory(core, coreRoot!);
    if (ai != null) await _moveDirectory(ai, localAiRoot!);
    return AppStoragePaths(coreRoot: coreRoot, localAiRoot: localAiRoot);
  }

  static List<Directory> _legacyCoreRoots(String os, String home, Map<String, String> env) {
    if (os == 'macos') {
      final container = '$home$_macContainerSuffix';
      return [
        Directory(
          '$home/Library/Application Support/io.consolecrypt.ConsoleCrypt',
        ), // l10n-ignore: platform filesystem path
        Directory(
          '$container/Library/Application Support/io.consolecrypt.ConsoleCrypt',
        ), // l10n-ignore: platform filesystem path
      ];
    }
    if (os == 'windows') {
      final local = env['LOCALAPPDATA'];
      return [if (local != null && local.isNotEmpty) Directory('$local/consolecrypt/ConsoleCrypt/data')];
    }
    final xdg = env['XDG_DATA_HOME'];
    return [Directory(xdg != null && xdg.isNotEmpty ? '$xdg/consolecrypt' : '$home/.local/share/consolecrypt')];
  }

  static List<Directory> _legacyAiRoots(String os, String home, Map<String, String> env) {
    if (os == 'macos') {
      final container = '$home$_macContainerSuffix';
      return [
        Directory('$home/Library/Application Support/ConsoleCrypt/local-ai'), // l10n-ignore: platform filesystem path
        Directory(
          '$container/Library/Application Support/ConsoleCrypt/local-ai',
        ), // l10n-ignore: platform filesystem path
      ];
    }
    if (os == 'windows') {
      final local = env['LOCALAPPDATA'];
      return [if (local != null && local.isNotEmpty) Directory('$local/ConsoleCrypt/local-ai')];
    }
    final xdg = env['XDG_DATA_HOME'];
    return [
      Directory(
        xdg != null && xdg.isNotEmpty ? '$xdg/ConsoleCrypt/local-ai' : '$home/.local/share/ConsoleCrypt/local-ai',
      ),
    ];
  }

  static Future<_StorageChoice> _select(Directory target, List<Directory> legacy, AppStorageFailure conflict) async {
    final targetHasData = await _hasData(target);
    final populated = <Directory>[];
    for (final source in legacy) {
      if (await _hasData(source)) populated.add(source);
    }
    if (targetHasData) {
      for (final source in populated) {
        if (!await _sameDirectory(target, source)) throw AppStorageException(conflict);
      }
      return _StorageChoice(target);
    }
    if (populated.length > 1) {
      if (populated.length == 2 && await _sameDirectory(populated[0], populated[1])) {
        return _StorageChoice(target, populated[0]);
      }
      throw AppStorageException(conflict);
    }
    return _StorageChoice(target, populated.singleOrNull);
  }

  static Future<bool> _sameDirectory(Directory a, Directory b) async {
    try {
      return await a.resolveSymbolicLinks() == await b.resolveSymbolicLinks();
    } on FileSystemException {
      return false;
    }
  }

  static Future<bool> _hasData(Directory root) async {
    try {
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory || await _hasData(entity)) return true;
      }
      return false;
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == 2 || Platform.isWindows && error.osError?.errorCode == 3) return false;
      throw const AppStorageException(AppStorageFailure.unavailable);
    }
  }

  static Future<void> _moveDirectory(Directory source, Directory target) async {
    if (FileSystemEntity.isLinkSync(source.path) || !source.existsSync()) {
      throw const AppStorageException(AppStorageFailure.migrationFailed);
    }
    if (target.existsSync()) {
      if (FileSystemEntity.isLinkSync(target.path) || await _hasData(target)) {
        throw const AppStorageException(AppStorageFailure.migrationFailed);
      }
      target.deleteSync(recursive: true);
    }
    final snapshot = _snapshot(source);
    target.parent.createSync(recursive: true);
    try {
      source.renameSync(target.path);
      _verifyShape(target, snapshot);
      return;
    } on FileSystemException {
      if (target.existsSync() && target.listSync().isEmpty) target.deleteSync();
    }
    try {
      await _copyAndVerify(source, target, snapshot);
      source.deleteSync(recursive: true);
    } on Object {
      if (target.existsSync()) target.deleteSync(recursive: true);
      throw const AppStorageException(AppStorageFailure.migrationFailed);
    }
  }

  static Future<void> _copyAndVerify(Directory source, Directory target, List<_EntrySnapshot> snapshot) async {
    target.createSync(recursive: true);
    for (final entry in snapshot.where((item) => item.directory)) {
      Directory('${target.path}${Platform.pathSeparator}${entry.path}').createSync(recursive: true);
    }
    for (final entry in snapshot.where((item) => !item.directory)) {
      final from = File('${source.path}${Platform.pathSeparator}${entry.path}');
      final to = File('${target.path}${Platform.pathSeparator}${entry.path}');
      to.parent.createSync(recursive: true);
      from.copySync(to.path);
      if (await _digest(from) != await _digest(to)) throw const FileSystemException('Migration verification failed');
    }
    _verifyShape(target, snapshot);
  }

  static Future<String> _digest(File file) async {
    final sink = _DigestSink();
    final output = crypto.sha256.startChunkedConversion(sink);
    await for (final chunk in file.openRead()) {
      output.add(chunk);
    }
    output.close();
    return sink.digest.toString();
  }

  static List<_EntrySnapshot> _snapshot(Directory root) {
    final result = <_EntrySnapshot>[];
    void visit(Directory directory, String prefix) {
      for (final entity in directory.listSync(followLinks: false)) {
        if (entity is Link) throw const AppStorageException(AppStorageFailure.migrationFailed);
        final name = prefix.isEmpty
            ? entity.uri.pathSegments.lastWhere((part) => part.isNotEmpty)
            : '$prefix/${entity.uri.pathSegments.lastWhere((part) => part.isNotEmpty)}';
        if (entity is Directory) {
          result.add(_EntrySnapshot(name, true, 0));
          visit(entity, name);
        } else if (entity is File) {
          result.add(_EntrySnapshot(name, false, entity.lengthSync()));
        } else {
          throw const AppStorageException(AppStorageFailure.migrationFailed);
        }
      }
    }

    visit(root, '');
    result.sort((a, b) => a.path.compareTo(b.path));
    return result;
  }

  static void _verifyShape(Directory root, List<_EntrySnapshot> expected) {
    final actual = _snapshot(root);
    if (actual.length != expected.length) throw const AppStorageException(AppStorageFailure.migrationFailed);
    for (var i = 0; i < actual.length; i++) {
      if (actual[i].path != expected[i].path ||
          actual[i].directory != expected[i].directory ||
          actual[i].bytes != expected[i].bytes) {
        throw const AppStorageException(AppStorageFailure.migrationFailed);
      }
    }
  }

  static Future<void> _checkReadableFile(File file) async {
    try {
      final handle = await file.open();
      await handle.close();
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != 2 && !(Platform.isWindows && error.osError?.errorCode == 3)) {
        throw const AppStorageException(AppStorageFailure.unavailable);
      }
    }
  }
}

final class _StorageChoice {
  const _StorageChoice(this.target, [this.source]);
  final Directory target;
  final Directory? source;
  Directory get readRoot => source ?? target;
}

final class _EntrySnapshot {
  const _EntrySnapshot(this.path, this.directory, this.bytes);
  final String path;
  final bool directory;
  final int bytes;
}

final class _DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? digest;
  @override
  void add(crypto.Digest value) => digest = value;
  @override
  void close() {}
}

enum AppStorageFailure { homeUnavailable, unavailable, coreConflict, localAiConflict, migrationFailed }

/// Safe startup diagnostics contain no usernames, vault contents, or raw OS errors.
final class AppStorageException implements Exception {
  const AppStorageException(this.failure);
  final AppStorageFailure failure;

  String get message => switch (failure) {
    AppStorageFailure.homeUnavailable =>
      'The user home directory could not be determined.', // l10n-ignore: shown before localization loads
    AppStorageFailure.unavailable => 'Existing ConsoleCrypt storage cannot be read. Check filesystem permissions and retry. No data was moved or deleted.', // l10n-ignore: shown before localization loads
    AppStorageFailure.coreConflict => 'More than one ConsoleCrypt profile storage contains data. Resolve the duplicate locations before starting; no data was merged, moved or deleted.', // l10n-ignore: shown before localization loads
    AppStorageFailure.localAiConflict => 'More than one local AI storage contains data. Resolve the duplicate locations before starting; no models were merged, moved or deleted.', // l10n-ignore: shown before localization loads
    AppStorageFailure.migrationFailed => 'ConsoleCrypt could not verify the storage migration. The original data was preserved; no new storage will be used until the migration succeeds.', // l10n-ignore: shown before localization loads
  };

  @override
  String toString() => 'AppStorageException(${failure.name})';
}
