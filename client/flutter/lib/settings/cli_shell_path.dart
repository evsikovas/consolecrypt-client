part of 'cli_installer.dart';

/// Finder usually inherits a shorter PATH than a macOS login shell. Read the
/// system path_helper inputs and literal user PATH settings. Never source shell
/// profiles in the application, run PATH candidates, or evaluate substitutions.
final class _CliShellPath {
  const _CliShellPath({
    required this.home,
    required this.folder,
    required this.environment,
    required this.mac,
    required this.macPathsRoot,
  });

  final String home, folder, macPathsRoot;
  final bool mac;
  final Map<String, String> environment;
  static const _limit = 128 * 1024;
  static const _marker = '# ConsoleCrypt CLI PATH'; // l10n-ignore: stable shell-profile marker

  // A home directory can be on a network volume. Keep metadata reads off the
  // UI isolate and always inspect the entry itself before following it.
  static Future<FileSystemEntityType> _type(String name) =>
      // ignore: avoid_slow_async_io
      FileSystemEntity.type(name, followLinks: false);

  String get _shell => path.posix.basename(environment['SHELL'] ?? (mac ? '/bin/zsh' : '/bin/bash'));
  String get _zdir => environment['ZDOTDIR'] ?? home;

  List<String> get profiles => switch (_shell) {
    'zsh' => [
      for (final file in ['.zshenv', '.zprofile', '.zshrc', '.zlogin']) '$_zdir/$file',
    ],
    'bash' => [
      [
        for (final name in ['.bash_profile', '.bash_login', '.profile']) '$home/$name',
      ].firstWhere(
        (p) => FileSystemEntity.typeSync(p, followLinks: false) != FileSystemEntityType.notFound,
        orElse: () => '$home/.profile',
      ),
      if (!mac) '$home/.bashrc',
    ],
    'sh' || 'dash' || 'ksh' => ['$home/.profile'],
    'fish' => ["${environment['XDG_CONFIG_HOME'] ?? '$home/.config'}/fish/config.fish"],
    _ => [],
  };

  String? _defaultProfile(List<String> files) => switch (_shell) {
    'zsh' => "$_zdir/${mac ? '.zprofile' : '.zshrc'}",
    _ => files.lastOrNull,
  };

  String get _block {
    String quote(String s) => "'${s.replaceAll("'", r"'\''")}'";
    if (_shell == 'fish') {
      final fishDir = folder.replaceAll(r'\', r'\\').replaceAll("'", r"\'");
      return "\n$_marker\nif not contains -- '$fishDir' \$PATH\n    set -gx PATH '$fishDir' \$PATH\nend\n"; // l10n-ignore: fish shell source
    }
    return '\n$_marker\ncase ":\$PATH:" in\n  *${quote(':$folder:')}*) ;;\n'
        '  *) export PATH=${quote(folder)}\${PATH:+":\$PATH"} ;;\nesac\n'; // l10n-ignore: POSIX shell source
  }

  /// Refuse links, binary files and devices (a FIFO can block indefinitely).
  static Future<String?> _read(String file) async {
    try {
      final type = await _type(file);
      if (type == FileSystemEntityType.notFound) return '';
      if (type != FileSystemEntityType.file) return null;
      final stat = await FileStat.stat(file);
      if (stat.size > _limit || stat.mode & 0xF000 != 0x8000) return null;
      final bytes = await File(file).openRead(0, stat.size).fold(<int>[], (bytes, chunk) => bytes..addAll(chunk));
      if (bytes.contains(0)) return null;
      return utf8.decode(bytes);
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  static bool _safePath(String value) => path.posix.isAbsolute(value) && !RegExp(r'[:\x00-\x1f\x7f]').hasMatch(value);

  Future<bool> _safeProfile(String file) async {
    if (!_safePath(home) || !_safePath(folder) || !path.posix.isWithin(home, file)) return false;
    final type = await _type(file);
    if (type != FileSystemEntityType.file && type != FileSystemEntityType.notFound) return false;
    // Dotfile managers often point ~/.zprofile at a file elsewhere. Leave such
    // configurations alone, including redirects via a parent directory.
    var parent = File(file).parent;
    while (path.normalize(parent.path) != path.normalize(home)) {
      final type = await _type(parent.path);
      if (type != FileSystemEntityType.notFound && type != FileSystemEntityType.directory) return false;
      final next = parent.parent;
      if (parent.path == next.path) return false;
      parent = next;
    }
    return true;
  }

  Future<List<String>> _macDefaults() async {
    final files = ['$macPathsRoot/paths'];
    try {
      final entries = await Directory('$macPathsRoot/paths.d').list(followLinks: false).take(128).toList();
      files.addAll(entries.whereType<File>().map((e) => e.path).toList()..sort());
    } on FileSystemException {
      // /etc/paths works independently of the optional drop-in directory.
    }
    return [
      for (final file in files)
        for (final line in const LineSplitter().convert(await _read(file) ?? ''))
          if (_safePath(line.trim())) line.trim(),
    ];
  }

  // Only common literal PATH assignments are discoverable without executing
  // arbitrary startup code. A dynamic shell plugin may change the result later.
  List<String>? _assignment(String line, List<String> inherited) {
    final match = RegExp(r'^(?:export[ \t]+)?PATH=(.+)$').firstMatch(line);
    if (match == null) return null;
    final expression = match[1]!.trim();
    if (RegExp(r'[\x00-\x1f\x7f;|&<>#()\\\x60]').hasMatch(expression)) return null;
    final quoted = expression.startsWith('"') && expression.endsWith('"');
    if (!quoted && expression.contains(RegExp(r'\s'))) return null;
    final unquoted = quoted ? expression.substring(1, expression.length - 1) : expression;
    if (unquoted.contains("'") || unquoted.contains('"')) return null;
    final result = <String>[];
    for (final item in unquoted.split(':')) {
      if (item == r'$PATH' || item == r'${PATH}') {
        result.addAll(inherited);
      } else {
        final value = item.replaceAll(r'${HOME}', home).replaceFirst(RegExp(r'^\$HOME(?=/|$)'), home);
        if (value.contains(r'$')) return null;
        if (_safePath(value)) result.add(value);
      }
    }
    return result;
  }

  Future<({List<String> folders, String? profile, bool canEdit})> inspect() async {
    final inherited = (environment['PATH'] ?? '').split(':').where(_safePath);
    var folders = [
      ...{if (mac) ...await _macDefaults(), ...inherited},
    ];
    final files = profiles;
    var profile = _defaultProfile(files);
    for (final file in files) {
      final contents = await _read(file);
      if (contents == null) continue;
      for (final line in const LineSplitter().convert(contents.replaceAll(_block, '\n$_marker\n'))) {
        if (line == _marker && contents.contains(_block)) {
          folders = [folder, ...folders.where((entry) => entry != folder)];
        } else {
          final assigned = _assignment(line, folders);
          if (assigned != null) {
            folders = assigned;
            if (profile != null && files.indexOf(file) > files.indexOf(profile) && !folders.contains(folder)) {
              profile = file;
            }
          }
        }
      }
    }
    final content = profile == null ? null : await _read(profile);
    final canEdit = profile != null && content != null && !content.contains(_marker) && await _safeProfile(profile);
    return (folders: folders, profile: profile, canEdit: canEdit);
  }

  Future<void> edit(String profile, {required bool add}) async {
    if (!await _safeProfile(profile)) {
      if (add) throw CliInstallException('failed', profile);
      return;
    }
    final file = File(profile);
    try {
      final original = await _read(profile);
      if (original == null) {
        if (add) throw CliInstallException('failed', profile);
        return;
      }
      final block = _block;
      if (!add && !original.endsWith(block)) return;
      if (add && original.contains(block)) return;
      if (add && original.contains(_marker)) throw CliInstallException('conflict', profile);
      if (add) await file.parent.create(recursive: true);
      final handle = await file.open(mode: FileMode.append);
      try {
        await handle.lock(FileLock.exclusive);
        if (!await _safeProfile(profile) || await _read(profile) != original) {
          throw CliInstallException('conflict', profile);
        }
        if (add) {
          await handle.writeFrom(utf8.encode(block));
        } else {
          // Remove only a byte-for-byte unchanged suffix. A user who edited or
          // moved our block retains their profile intact, along with its mode.
          await handle.truncate(utf8.encode(original).length - utf8.encode(block).length);
        }
        await handle.flush();
      } finally {
        await handle.close();
      }
    } on FileSystemException catch (e) {
      throw CliInstallException('failed', e.osError?.message ?? profile);
    }
  }
}
