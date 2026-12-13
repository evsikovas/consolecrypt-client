import 'dart:convert';
import 'dart:io';

import 'package:consolecrypt/updates/update_service.dart' show UpdateException, newerVersion;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

part 'cli_shell_path.dart';

/// The command the desktop packages carry (`consolecrypt` itself starts the
/// app on Linux).
const cliCommand = 'consolecrypt-cli';

enum SkillClient {
  claude('Claude Code', 'https://code.claude.com/docs/en/skills'),
  codex('Codex', 'https://developers.openai.com/codex/skills/'),
  antigravity('Antigravity', 'https://antigravity.google/docs/skills/'),
  kimi('Kimi Code', 'https://code.kimi.com/'),
  opencode('OpenCode', 'https://opencode.ai/docs/skills/');

  const SkillClient(this.label, this.guide);
  final String label, guide;
}

enum SkillInstallState { missing, current, outdated, legacy, modified, failed }

@immutable
final class SkillInstallation {
  const SkillInstallation(this.state, {this.installedVersion, this.bundledVersion, this.preservedLegacy = const []});

  final SkillInstallState state;
  final String? installedVersion, bundledVersion;
  final List<String> preservedLegacy;
}

@immutable
final class CliCommandState {
  const CliCommandState({
    required this.bundled,
    required this.installed,
    this.location,
    this.onPath = true,
    this.pathProfile,
    this.canRepairPath = false,
    this.installedVersion,
    this.bundledVersion,
    this.needsUpdate = false,
    this.conflict,
    this.canRemove = true,
  });

  final String? bundled, location, installedVersion, bundledVersion;
  final bool installed, onPath, needsUpdate, canRemove, canRepairPath;

  /// Startup file used by the current shell for an explicit, per-user PATH fix.
  final String? pathProfile;

  /// Another executable takes precedence or occupies the installation path.
  final String? conflict;
}

final class CliInstallException implements Exception {
  const CliInstallException(this.code, [this.detail]);

  /// `cancelled` (password dialog closed), `conflict` (a foreign file is in
  /// the way), `failed`.
  final String code;
  final String? detail;
  @override
  String toString() => 'CliInstallException($code${detail == null ? '' : ', $detail'})';
}

typedef CliProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  Map<String, String>? environment,
});

Future<ProcessResult> _run(String executable, List<String> arguments, {Map<String, String>? environment}) =>
    Process.run(executable, arguments, environment: environment);

/// Puts the bundled `consolecrypt-cli` on the user's command line:
/// * macOS: a link in /usr/local/bin (asks for the administrator password
///   when that folder is not writable);
/// * Linux: a link in ~/.local/bin;
/// * Windows: the installation's `bin` folder in the user's PATH.
/// Removing only touches what points at this installation.
class CliInstaller {
  CliInstaller({
    String? executable,
    String? home,
    String? systemBin,
    this._macPathsRoot = '/etc',
    Map<String, String>? environment,
    CliProcessRunner? run,
    TargetPlatform? platform,
  }) : _executable = executable ?? Platform.resolvedExecutable,
       _home = home ?? (environment ?? Platform.environment)['HOME'] ?? '',
       _systemBin = systemBin ?? '/usr/local/bin',
       _environment = environment ?? Platform.environment,
       _runProcess = run ?? _run,
       _platform = platform ?? defaultTargetPlatform;

  final String _executable, _home, _systemBin, _macPathsRoot;
  final Map<String, String> _environment;
  final CliProcessRunner _runProcess;
  final TargetPlatform _platform;

  bool get supported => const {TargetPlatform.macOS, TargetPlatform.windows, TargetPlatform.linux}.contains(_platform);

  String get _appFolder => File(_executable).parent.path;

  String? get _bundled {
    final path = switch (_platform) {
      TargetPlatform.macOS => '${File(_executable).parent.parent.path}/Helpers/$cliCommand',
      TargetPlatform.windows => '$_appFolder\\bin\\$cliCommand.exe',
      TargetPlatform.linux => '$_appFolder/$cliCommand',
      _ => null,
    };
    return path != null && File(path).existsSync() ? path : null;
  }

  String get _windowsFolder => '$_appFolder\\bin';

  Future<SkillInstallation> skillStatus(SkillClient client) => _skill(client, ['status']);

  Future<SkillInstallation> installSkill(SkillClient client, {bool reinstall = false}) =>
      _skill(client, ['setup', if (reinstall) '--reinstall']);

  Future<SkillInstallation> _skill(SkillClient client, List<String> action) async {
    final bundled = _bundled;
    if (bundled == null) return const SkillInstallation(SkillInstallState.failed);
    try {
      final result = await _runProcess(bundled, ['skill', ...action, '--agent', client.name]);
      if (result.exitCode != 0) return const SkillInstallation(SkillInstallState.failed);
      final data = jsonDecode(result.stdout as String);
      if (data is! Map ||
          (data['installed_version'] != null && data['installed_version'] is! String) ||
          (data['bundled_version'] != null && data['bundled_version'] is! String) ||
          (data['preserved_legacy'] != null && data['preserved_legacy'] is! List)) {
        return const SkillInstallation(SkillInstallState.failed);
      }
      final state = switch (data['state']) {
        'installed' || 'current' => SkillInstallState.current,
        'outdated' => SkillInstallState.outdated,
        'legacy' => SkillInstallState.legacy,
        'modified' => SkillInstallState.modified,
        'missing' => SkillInstallState.missing,
        _ => SkillInstallState.failed,
      };
      return SkillInstallation(
        state,
        installedVersion: data['installed_version'] as String?,
        bundledVersion: data['bundled_version'] as String?,
        preservedLegacy: (data['preserved_legacy'] as List?)?.whereType<String>().toList() ?? const [],
      );
    } on FormatException {
      return const SkillInstallation(SkillInstallState.failed);
    } on ProcessException {
      return const SkillInstallation(SkillInstallState.failed);
    }
  }

  String get _link => _platform == TargetPlatform.macOS ? '$_systemBin/$cliCommand' : '$_home/.local/bin/$cliCommand';

  static final _versionFormat = RegExp(r'^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.+-]+)?$');
  String? _parseVersion(String output) {
    final version = output.trim().split(RegExp(r'\s+')).last;
    return _versionFormat.hasMatch(version) ? version : null;
  }

  bool _isUpgrade(String? bundled, String? installed) {
    if (bundled == null || installed == null) return false;
    final a = bundled.split('+'), b = installed.split('+');
    try {
      return newerVersion(
        a.first,
        b.first,
        candidateBuild: a.length == 2 && b.length == 2 ? int.tryParse(a.last) ?? 0 : 0,
        currentBuild: b.length == 2 ? int.tryParse(b.last) ?? 0 : 0,
      );
    } on UpdateException {
      return false;
    }
  }

  Future<String?> _bundledVersion(String bundled) async {
    try {
      // Only execute the binary shipped next to this desktop application.
      final answer = await _runProcess(bundled, ['--version']);
      return answer.exitCode == 0 ? _parseVersion(answer.stdout as String) : null;
    } on ProcessException {
      return null;
    }
  }

  String? _packageBuild(String release, Object? build) {
    final version = _parseVersion(release);
    final number = build?.toString().trim();
    if (version == null || version.contains('+') || number == null || !RegExp(r'^\d+$').hasMatch(number)) {
      return version;
    }
    return '$version+$number';
  }

  Future<String?> _packageVersion(String file) async {
    try {
      final target = File(file).resolveSymbolicLinksSync();
      if (_platform == TargetPlatform.windows) {
        final app = File(File(target).parent.parent.path + r'\ConsoleCrypt.exe');
        final binary = app.existsSync() && File(target).parent.path.toLowerCase().endsWith(r'\bin') ? app.path : target;
        final result = await _runProcess(
          _powershell,
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r'[System.Diagnostics.FileVersionInfo]::GetVersionInfo($env:CC_CLI_FILE).ProductVersion',
          ],
          environment: {'CC_CLI_FILE': binary},
        );
        if (result.exitCode == 0) return _parseVersion(result.stdout as String);
      } else if (_platform == TargetPlatform.macOS && target.contains('.app/Contents/Helpers/')) {
        final info = '${File(target).parent.parent.path}/Info.plist';
        Future<String?> readKey(String key) async {
          final result = await _runProcess('/usr/bin/plutil', ['-extract', key, 'raw', '-o', '-', info]);
          return result.exitCode == 0 ? (result.stdout as String).trim() : null;
        }

        final release = await readKey('CFBundleShortVersionString');
        if (release != null) return _packageBuild(release, await readKey('CFBundleVersion'));
      } else {
        final manifest = File('${File(target).parent.path}/data/flutter_assets/version.json');
        if (manifest.existsSync() && manifest.lengthSync() < 4096) {
          final data = jsonDecode(await manifest.readAsString());
          if (data is Map && data['version'] is String) {
            return _packageBuild(data['version'] as String, data['build_number']);
          }
        }
      }
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    } on ProcessException {
      return null;
    }
    return null;
  }

  bool _isBundled(String candidate, String bundled) {
    try {
      return FileSystemEntity.identicalSync(candidate, bundled) ||
          File(candidate).resolveSymbolicLinksSync() == File(bundled).resolveSymbolicLinksSync();
    } on FileSystemException {
      return false;
    }
  }

  Future<CliCommandState> state() async {
    final bundled = _bundled;
    if (!supported || bundled == null) return const CliCommandState(bundled: null, installed: false);
    final version = await _bundledVersion(bundled);
    if (_platform == TargetPlatform.windows) {
      final paths = await _windowsPaths();
      final user = paths.user;
      final oursOnPath = user.any((f) => _sameFolder(f, _windowsFolder));
      String? picked;
      bool systemFirst = false;
      final extensions = {
        '.ps1',
        ...(_environment['PATHEXT'] ?? '.COM;.EXE;.BAT;.CMD')
            .split(';')
            .map((ext) => ext.toLowerCase().trim())
            .where((ext) => RegExp(r'^\.[a-z0-9]+$').hasMatch(ext)),
      };
      for (final entry in [...paths.machine, ...user]) {
        final folder = entry.replaceAllMapped(RegExp(r'%([^%]+)%'), (m) => _environment[m.group(1)!] ?? m[0]!);
        final pathsByExtension = extensions.map((ext) => File('$folder\\$cliCommand$ext'));
        final matches = await Future.wait(
          // PATH can contain slow network shares. Keep probes off the UI thread.
          // ignore: avoid_slow_async_io
          pathsByExtension.map((file) async => (await file.stat()).type == FileSystemEntityType.file ? file : null),
        );
        final resolved = matches.nonNulls.firstOrNull;
        if (resolved != null) {
          picked = resolved.path;
          systemFirst = paths.machine.contains(entry);
          break;
        }
      }
      final current = picked != null && _isBundled(picked, bundled);
      final foreignScript = picked != null && !picked.toLowerCase().endsWith('.exe');
      final installedVersion = current
          ? version
          : picked == null || foreignScript
          ? null
          : await _packageVersion(picked);
      return CliCommandState(
        bundled: bundled,
        bundledVersion: version,
        installed: current || picked != null,
        location: picked ?? _windowsFolder,
        installedVersion: installedVersion,
        needsUpdate: !systemFirst && _isUpgrade(version, installedVersion),
        conflict: !current && (systemFirst || foreignScript) ? picked : null,
        canRemove: oursOnPath,
      );
    }
    final link = Link(_link), linkTarget = _linkTarget(link);
    final shell = await _shellPath.inspect();
    String? fromPath;
    for (final folder in shell.folders) {
      final candidate = '$folder/$cliCommand';
      final stat = await FileStat.stat(candidate);
      if (stat.type == FileSystemEntityType.file && stat.mode & 0x49 != 0) {
        fromPath = candidate;
        break;
      }
    }
    final active = fromPath ?? (File(_link).existsSync() ? _link : null);
    final current = active != null && _isBundled(active, bundled);
    final managedLink = _ours(linkTarget);
    final conflict = active != null && !current && (active != _link || !managedLink);
    final occupied =
        FileSystemEntity.typeSync(_link, followLinks: false) != FileSystemEntityType.notFound && !managedLink;
    final installedVersion = current
        ? version
        : active == null
        ? null
        : await _packageVersion(active);
    return CliCommandState(
      bundled: bundled,
      bundledVersion: version,
      installed: active != null,
      location: active ?? _link,
      onPath: fromPath != null,
      pathProfile: shell.profile,
      canRepairPath: managedLink && !conflict && fromPath == null && shell.canEdit,
      canRemove: managedLink,
      installedVersion: installedVersion,
      needsUpdate: managedLink && !conflict && _isUpgrade(version, installedVersion),
      conflict: conflict
          ? active
          : occupied
          ? _link
          : null,
    );
  }

  _CliShellPath get _shellPath => _CliShellPath(
    home: _home,
    folder: File(_link).parent.path,
    environment: _environment,
    mac: _platform == TargetPlatform.macOS,
    macPathsRoot: _macPathsRoot,
  );

  Future<void> repairPath() async {
    final current = await state();
    if (current.conflict != null) throw CliInstallException('conflict', current.conflict);
    if (current.onPath && current.installed) return;
    if (_platform == TargetPlatform.windows && current.bundled != null) {
      await _windowsPath(add: true);
      return;
    }
    if (!current.canRepairPath || current.pathProfile == null) {
      throw CliInstallException('failed', current.pathProfile);
    }
    await _shellPath.edit(current.pathProfile!, add: true);
  }

  Future<void> install() async {
    final bundled = _bundled ?? (throw const CliInstallException('failed', 'not_bundled'));
    switch (_platform) {
      case TargetPlatform.windows:
        await _windowsPath(add: true);
      case TargetPlatform.macOS:
        _refuseForeign();
        try {
          _replaceLink(bundled);
        } on FileSystemException {
          // /usr/local/bin is usually root's: the system asks for the password.
          await _asAdministrator('/bin/mkdir -p ', ' && /bin/ln -sfn ', [_systemBin, bundled, _link]);
        }
      default:
        _refuseForeign();
        try {
          Directory(File(_link).parent.path).createSync(recursive: true);
          _replaceLink(bundled);
        } on FileSystemException catch (e) {
          throw CliInstallException('failed', e.osError?.message);
        }
    }
  }

  Future<void> uninstall() async {
    if (_platform == TargetPlatform.windows) {
      await _windowsPath(add: false);
      return;
    }
    final shell = _shellPath;
    for (final profile in shell.profiles) {
      await shell.edit(profile, add: false);
    }
    final link = Link(_link);
    if (!link.existsSync() || !_ours(_linkTarget(link))) return;
    try {
      link.deleteSync();
    } on FileSystemException {
      if (_platform != TargetPlatform.macOS) rethrow;
      await _asAdministrator('/bin/rm -f ', '', [_link]);
    }
  }

  // ── macOS and Linux ─────────────────────────────────────────────────────

  String? _linkTarget(Link link) {
    try {
      return link.targetSync();
    } on FileSystemException {
      return null;
    }
  }

  /// A link into a ConsoleCrypt installation (this or an earlier location).
  bool _ours(String? target) =>
      target != null &&
      (target == _bundled ||
          target.endsWith('ConsoleCrypt.app/Contents/Helpers/$cliCommand') ||
          target == '/opt/consolecrypt/$cliCommand');

  /// Never overwrite a file or someone else's link of the same name.
  void _refuseForeign() {
    final type = FileSystemEntity.typeSync(_link, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.link || !_ours(_linkTarget(Link(_link)))) {
      throw CliInstallException('conflict', _link);
    }
  }

  void _replaceLink(String target) {
    final link = Link(_link);
    if (link.existsSync()) link.deleteSync();
    link.createSync(target);
  }

  /// Runs `/bin/sh -c` as root through the standard macOS password dialog;
  /// paths reach the shell only via AppleScript's `quoted form of`.
  Future<void> _asAdministrator(String first, String second, List<String> paths) async {
    final script = switch (paths.length) {
      3 =>
        'do shell script "$first" & quoted form of item 1 of argv & "$second" & quoted form of item 2 of argv ' // l10n-ignore: AppleScript / PowerShell source
            '& " " & quoted form of item 3 of argv with administrator privileges', // l10n-ignore: AppleScript / PowerShell source
      _ => 'do shell script "$first" & quoted form of item 1 of argv with administrator privileges', // l10n-ignore: AppleScript / PowerShell source
    };
    final result = await _runProcess('/usr/bin/osascript', [
      '-e',
      'on run argv', // l10n-ignore: AppleScript / PowerShell source
      '-e',
      script,
      '-e',
      'end run', // l10n-ignore: AppleScript / PowerShell source
      ...paths,
    ]);
    if (result.exitCode == 0) return;
    final error = '${result.stderr}';
    if (error.contains('-128')) throw const CliInstallException('cancelled');
    throw CliInstallException('failed', error.trim());
  }

  // ── Windows ─────────────────────────────────────────────────────────────

  static bool _sameFolder(String a, String b) {
    String clean(String s) => s.trim().replaceAll('/', '\\').replaceAll(RegExp(r'\\+$'), '').toLowerCase();
    return clean(a) == clean(b);
  }

  // The folder travels in an environment variable, never inside the script.
  static const _readPath = r"(Get-Item 'HKCU:\Environment').GetValue('Path', '', 'DoNotExpandEnvironmentNames')"; // l10n-ignore: AppleScript / PowerShell source

  String get _powershell =>
      '${_environment['SystemRoot'] ?? Platform.environment['SystemRoot'] ?? r'C:\Windows'}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';

  Future<({List<String> machine, List<String> user})> _windowsPaths() async {
    const script =
        r"@{machine=[Environment]::GetEnvironmentVariable('Path','Machine');user=[Environment]::GetEnvironmentVariable('Path','User')} | ConvertTo-Json -Compress";
    final result = await _runProcess(_powershell, ['-NoProfile', '-NonInteractive', '-Command', script]);
    if (result.exitCode != 0) throw const CliInstallException('failed');
    final paths = jsonDecode(result.stdout as String) as Map;
    List<String> split(String key) => ((paths[key] as String?) ?? '')
        .split(';')
        .map((p) => p.trim().replaceAll('"', ''))
        .where((p) => p.isNotEmpty)
        .toList();
    return (machine: split('machine'), user: split('user'));
  }

  Future<void> _windowsPath({required bool add}) async {
    final script =
        '\$d = \$env:CC_CLI_DIR; \$p = $_readPath; '
        r"$parts = @($p -split ';' | Where-Object { $_ -and ($_.Trim().Trim([char]34).TrimEnd('\') -ine $d.TrimEnd('\')) }); "
        '${add ? r'$parts = @($d) + $parts; ' : ''}'
        // SetEnvironmentVariable notifies running programs (new terminals see it).
        r"[Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'User')";
    final result = await _runProcess(
      _powershell,
      ['-NoProfile', '-NonInteractive', '-Command', script],
      environment: {'CC_CLI_DIR': _windowsFolder},
    );
    if (result.exitCode != 0) throw CliInstallException('failed', '${result.stderr}'.trim());
  }
}

final cliInstallerProvider = Provider<CliInstaller>((ref) => CliInstaller());
final cliCommandStateProvider = FutureProvider.autoDispose<CliCommandState>(
  (ref) => ref.watch(cliInstallerProvider).state(),
);
