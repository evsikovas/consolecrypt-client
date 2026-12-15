import 'dart:convert';
import 'dart:io';

import 'package:consolecrypt/settings/cli_installer.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Call = ({String executable, List<String> arguments, Map<String, String>? environment});

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('cc-cli-installer-'));
  tearDown(() {
    if (!Platform.isWindows) {
      for (final entity in root.listSync(recursive: true).whereType<Directory>()) {
        Process.runSync('chmod', ['755', entity.path]);
      }
    }
    root.deleteSync(recursive: true);
  });
  // The Linux and macOS installers link files with POSIX paths and modes.
  final posixOnly = Platform.isWindows ? 'POSIX links and modes; checked on macOS and Linux hosts' : null;

  File touch(String path) => File(path)
    ..createSync(recursive: true)
    ..writeAsStringSync('cli');

  test('inspects and reinstalls the unified skill with the bundled executable', () async {
    final bundled = touch('${root.path}/$cliCommand');
    final calls = <List<String>>[];
    final installer = CliInstaller(
      executable: '${root.path}/ConsoleCrypt',
      platform: TargetPlatform.linux,
      run: (executable, args, {environment}) async {
        expect(File(executable).absolute.path, bundled.absolute.path);
        calls.add(args);
        if (args[1] == 'status') return ProcessResult(0, 0, '{"state":"modified"}', '');
        return ProcessResult(
          0,
          0,
          '{"state":"installed","installed_version":"1.5.1+101034","preserved_legacy":["cc-result"]}',
          '',
        );
      },
    );
    expect((await installer.skillStatus(SkillClient.opencode)).state, SkillInstallState.modified);
    final answer = await installer.installSkill(SkillClient.opencode, reinstall: true);
    expect(answer.state, SkillInstallState.current);
    expect(answer.installedVersion, '1.5.1+101034');
    expect(answer.preservedLegacy, ['cc-result']);
    expect(calls, [
      ['skill', 'status', '--agent', 'opencode'],
      ['skill', 'setup', '--reinstall', '--agent', 'opencode'],
    ]);
  });

  group('Linux', () {
    late String bundled, home;
    CliInstaller installer({String path = '/usr/bin'}) => CliInstaller(
      executable: '${root.path}/opt/consolecrypt/consolecrypt',
      home: home,
      environment: {'PATH': path},
      platform: TargetPlatform.linux,
      run: (file, args, {environment}) async {
        expect(file, bundled);
        expect(args, ['--version']);
        return ProcessResult(0, 0, 'consolecrypt-cli 1.5.1', '');
      },
    );
    setUp(() {
      bundled = touch('${root.path}/opt/consolecrypt/consolecrypt-cli').path;
      Process.runSync('/bin/chmod', ['755', bundled]);
      home = '${root.path}/home';
    });

    test('links the bundled command into ~/.local/bin and removes it again', () async {
      final cli = installer();
      expect((await cli.state()).installed, isFalse);
      await cli.install();
      final link = Link('$home/.local/bin/consolecrypt-cli');
      expect(link.targetSync(), bundled);
      final state = await cli.state();
      expect(state.installed, isTrue);
      expect(state.onPath, isFalse, reason: '~/.local/bin is not on this PATH');
      expect((await installer(path: '/usr/bin:$home/.local/bin').state()).onPath, isTrue);
      await cli.uninstall();
      expect(link.existsSync(), isFalse);
    });

    test('a foreign file or link of the same name is never replaced or removed', () async {
      final mine = touch('$home/.local/bin/consolecrypt-cli');
      await expectLater(
        installer().install(),
        throwsA(isA<CliInstallException>().having((e) => e.code, 'code', 'conflict')),
      );
      expect(mine.readAsStringSync(), 'cli');
      mine.deleteSync();
      final foreign = Link('$home/.local/bin/consolecrypt-cli')..createSync('/somewhere/else');
      await installer().uninstall();
      expect(foreign.targetSync(), '/somewhere/else');
    });

    test('a build without the bundled command offers nothing', () async {
      File(bundled).deleteSync();
      final state = await installer().state();
      expect(state.bundled, isNull);
      expect(state.installed, isFalse);
    });
  }, skip: posixOnly);

  group('macOS', () {
    late String bundled, systemBin;
    final calls = <_Call>[];
    var reply = ProcessResult(0, 0, '', '');
    CliInstaller installer() => CliInstaller(
      executable: '${root.path}/ConsoleCrypt.app/Contents/MacOS/ConsoleCrypt',
      systemBin: systemBin,
      home: '${root.path}/home',
      macPathsRoot: '${root.path}/etc',
      environment: const {'PATH': '/usr/bin'},
      platform: TargetPlatform.macOS,
      run: (executable, arguments, {environment}) async {
        calls.add((executable: executable, arguments: arguments, environment: environment));
        return reply;
      },
    );
    setUp(() {
      bundled = touch('${root.path}/ConsoleCrypt.app/Contents/Helpers/consolecrypt-cli').path;
      Process.runSync('/bin/chmod', ['755', bundled]);
      systemBin = '${root.path}/usr-local-bin';
      calls.clear();
      reply = ProcessResult(0, 0, '', '');
    });

    test('Finder PATH can omit a directory supplied by macOS path_helper', () async {
      Directory(systemBin).createSync();
      touch('${root.path}/etc/paths.d/cli').writeAsStringSync('$systemBin\n');
      final cli = installer();
      await cli.install();
      final state = await cli.state();
      expect(state.onPath, isTrue);
      expect(state.canRepairPath, isFalse);
      await cli.repairPath();
      expect(File('${root.path}/home/.zprofile').existsSync(), isFalse);
    });

    test('a previous app with the same release offers a build update and reinstall repairs the link', () async {
      Directory(systemBin).createSync();
      final previous = touch('${root.path}/previous/ConsoleCrypt.app/Contents/Helpers/$cliCommand');
      Process.runSync('/bin/chmod', ['755', previous.path]);
      Link('$systemBin/$cliCommand').createSync(previous.path);
      var previousBuild = '108078';
      final cli = CliInstaller(
        executable: '${root.path}/ConsoleCrypt.app/Contents/MacOS/ConsoleCrypt',
        systemBin: systemBin,
        home: '${root.path}/home',
        macPathsRoot: '${root.path}/etc',
        environment: {'PATH': systemBin},
        platform: TargetPlatform.macOS,
        run: (file, args, {environment}) async {
          if (file == bundled && args.single == '--version') {
            return ProcessResult(0, 0, 'consolecrypt-cli 1.5.2+108079', '');
          }
          expect(file, '/usr/bin/plutil');
          return ProcessResult(0, 0, args[1] == 'CFBundleVersion' ? previousBuild : '1.5.2', '');
        },
      );
      final stale = await cli.state();
      expect(stale.installedVersion, '1.5.2+108078');
      expect(stale.needsUpdate, isTrue);
      previousBuild = '108080';
      expect((await cli.state()).needsUpdate, isFalse);
      await cli.install();
      await cli.install();
      final repaired = await cli.state();
      expect(repaired.installedVersion, repaired.bundledVersion);
      expect(repaired.needsUpdate, isFalse);
      expect(repaired.onPath, isTrue);
    });

    test('PATH repair is effective in a new shell, idempotent and reversible', () async {
      Directory(systemBin).createSync();
      final cli = installer();
      await cli.install();
      final profile = touch('${root.path}/home/.zprofile');
      const original = '# User configuration\nexport PATH="/usr/bin:/bin"\n';
      profile.writeAsStringSync(original);
      expect((await cli.state()).canRepairPath, isTrue);
      await cli.repairPath();
      final updated = profile.readAsStringSync();
      expect(updated, startsWith(original));
      expect((await cli.state()).onPath, isTrue);
      await cli.repairPath();
      expect(profile.readAsStringSync(), updated);
      final shell = Platform.isMacOS ? '/bin/zsh' : '/bin/sh';
      final lookup = await Process.run(
        shell,
        [if (Platform.isMacOS) '-f', '-c', r'. "$1" && command -v consolecrypt-cli', 'test', profile.path],
        environment: {'HOME': '${root.path}/home', 'PATH': '/usr/bin:/bin'},
        includeParentEnvironment: false,
      );
      expect(lookup.exitCode, 0, reason: lookup.stderr.toString());
      expect(lookup.stdout.toString().trim(), '$systemBin/$cliCommand');
      await cli.uninstall();
      expect(profile.readAsStringSync(), original);
    });

    test('a symlinked shell profile stays under user control', () async {
      Directory(systemBin).createSync();
      final external = touch('${root.path}/managed-profile');
      final profile = Link('${root.path}/home/.zprofile')..createSync(external.path, recursive: true);
      final cli = installer();
      await cli.install();
      expect((await cli.state()).canRepairPath, isFalse);
      await expectLater(cli.repairPath(), throwsA(isA<CliInstallException>()));
      expect(profile.targetSync(), external.path);
      expect(external.readAsStringSync(), 'cli');
    });

    test('a writable /usr/local/bin gets the link directly', () async {
      Directory(systemBin).createSync();
      await installer().install();
      expect(Link('$systemBin/consolecrypt-cli').targetSync(), bundled);
      expect(calls, isEmpty);
      expect((await installer().state()).installed, isTrue);
    });

    test('otherwise the system password dialog runs mkdir and ln with quoted paths', () async {
      Directory(systemBin).createSync();
      Process.runSync('chmod', ['555', systemBin]);
      await installer().install();
      final call = calls.single;
      expect(call.executable, '/usr/bin/osascript');
      expect(call.arguments.sublist(call.arguments.length - 3), [systemBin, bundled, '$systemBin/consolecrypt-cli']);
      expect(call.arguments.join(' '), contains('with administrator privileges'));
      expect(call.arguments.join(' '), contains('quoted form of item 2 of argv'));
      // Closing the password dialog is a cancel, not an error.
      reply = ProcessResult(0, 1, '', 'execution error: User canceled. (-128)');
      await expectLater(
        installer().install(),
        throwsA(isA<CliInstallException>().having((e) => e.code, 'code', 'cancelled')),
      );
    });
  }, skip: posixOnly);

  group('Windows', () {
    late String folder;
    final calls = <_Call>[];
    var machinePath = '';
    var installedRelease = '1.5.0';
    var userPath = r'C:\Tools;%USERPROFILE%\bin';
    CliInstaller installer() => CliInstaller(
      executable: '${root.path}/ConsoleCrypt.exe',
      platform: TargetPlatform.windows,
      run: (executable, arguments, {environment}) async {
        calls.add((executable: executable, arguments: arguments, environment: environment));
        if (arguments.length == 1 && arguments.first == '--version') {
          expect(executable, endsWith('bin\\consolecrypt-cli.exe'));
          return ProcessResult(0, 0, 'consolecrypt-cli ${File(executable).readAsStringSync()}', '');
        }
        expect(executable, endsWith(r'\System32\WindowsPowerShell\v1.0\powershell.exe'));
        if (environment?.containsKey('CC_CLI_FILE') == true) return ProcessResult(0, 0, installedRelease, '');
        return ProcessResult(
          0,
          0,
          environment == null ? jsonEncode({'machine': machinePath, 'user': userPath}) : '',
          '',
        );
      },
    );
    setUp(() {
      folder = '${root.path}\\bin';
      touch('$folder\\consolecrypt-cli.exe').writeAsStringSync('1.5.1');
      calls.clear();
      machinePath = '';
      installedRelease = '1.5.0';
      userPath = r'C:\Tools;%USERPROFILE%\bin';
    });

    test('a shadowing PowerShell script is reported without running it', () async {
      final external = '${root.path}\\other';
      final script = touch('$external\\consolecrypt-cli.ps1').path;
      userPath = '$external;$folder';
      final state = await installer().state();
      expect(state.conflict, script);
      expect(state.installedVersion, isNull);
      expect(calls.map((c) => c.executable), isNot(contains(script)));
    });

    test('an in-place application upgrade reads the new CLI version from the existing PATH entry', () async {
      userPath = folder;
      final cli = installer();
      final binary = File('$folder\\consolecrypt-cli.exe');
      binary.writeAsStringSync('1.5.0+101033');
      expect((await cli.state()).installedVersion, '1.5.0+101033');
      binary.writeAsStringSync('1.5.1+101034');
      final state = await cli.state();
      expect(state.installedVersion, '1.5.1+101034');
      expect(state.bundledVersion, state.installedVersion);
      expect(state.installed, isTrue);
      expect(state.needsUpdate, isFalse);
      expect(calls.where((c) => c.environment?.containsKey('CC_CLI_DIR') == true), isEmpty);
    });

    test('an older user PATH entry offers an update; a machine entry reports a conflict', () async {
      final legacy = '${root.path}\\previous';
      touch('$legacy\\consolecrypt-cli.exe');
      userPath = legacy;
      final old = await installer().state();
      expect(old.installedVersion, '1.5.0');
      expect(old.needsUpdate, isTrue);
      expect(old.canRemove, isFalse);
      expect(old.conflict, isNull);
      installedRelease = '1.5.2';
      expect((await installer().state()).needsUpdate, isFalse);
      machinePath = legacy;
      final managed = await installer().state();
      expect(managed.needsUpdate, isFalse);
      expect(managed.conflict, endsWith('consolecrypt-cli.exe'));
    });

    test('adds and removes the bin folder in the user PATH, passing it outside the script', () async {
      expect((await installer().state()).installed, isFalse);
      await installer().install();
      final write = calls.last;
      expect(write.executable, endsWith(r'\System32\WindowsPowerShell\v1.0\powershell.exe'));
      expect(write.environment, {'CC_CLI_DIR': folder});
      final script = write.arguments.last;
      expect(script, contains(r'$parts = @($d) + $parts'));
      expect(script, isNot(contains(root.path)), reason: 'the folder is not spliced into the script');
      expect(script, contains("SetEnvironmentVariable('Path'"));
      final entry = Platform.isWindows ? '"${folder.toUpperCase()}\\"' : '"$folder"';
      userPath = '$userPath;$entry';
      expect((await installer().state()).installed, isTrue, reason: 'case and a trailing slash do not matter');
      await installer().uninstall();
      expect(calls.last.arguments.last, isNot(contains(r'$parts = @($d) + $parts')));
    });
  });
}
