import 'dart:async';
import 'dart:typed_data';

import 'package:consolecrypt/core/mock/mock_backend.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/services/app_services.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart' show TerminalKey;

const ubuntu = LocalShellProfile(id: 'wsl:Ubuntu', kind: 'wsl', label: 'Ubuntu', shell: 'sh', distribution: 'Ubuntu');
const debian = LocalShellProfile(id: 'wsl:Debian', kind: 'wsl', label: 'Debian', shell: 'sh', distribution: 'Debian');

void main() {
  for (final platform in [TargetPlatform.macOS, TargetPlatform.linux, TargetPlatform.windows]) {
    test('local terminal graphics and PTY geometry on $platform', () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final backend = MockBackend(config: const MockConfig.test());
      final service = _DelayedTerminal();
      final providers = ProviderContainer(
        overrides: [
          appServicesProvider.overrideWithValue(backend.services),
          terminalServiceProvider.overrideWithValue(service),
        ],
      );
      addTearDown(backend.dispose);
      addTearDown(providers.dispose);
      await backend.debugSignInDemoAndUnlock();
      final controller = providers.read(terminalTabsProvider.notifier);
      final output = StreamController<Uint8List>();
      service.opened.complete(
        TerminalSessionHandle(
          id: service.id,
          output: output.stream,
          events: Stream.value(const TerminalStateChanged(SessionConnectionState.connected)),
        ),
      );
      final profile = LocalShellProfile(id: '$platform:shell', label: 'Shell', shell: 'sh', kind: 'sh');
      final tab = await controller.openTarget(LocalTerminalTarget(profile));
      tab.terminal.resize(80, 24, 9, 17);
      final enabled = platform != TargetPlatform.windows;
      expect(service.sizes.last, TerminalSize(80, 24, pixelWidth: enabled ? 720 : 0, pixelHeight: enabled ? 408 : 0));
      expect(tab.controller.paintImages != null, enabled);
      if (enabled) {
        output.add(Uint8List.fromList('\x1b_Ga=q,i=42;AAAA\x1b\\'.codeUnits));
        await pumpEventQueue(times: 12);
        expect(service.writes, contains('\x1b_Gi=42;OK\x1b\\'));

        const gif = 'R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==';
        final terminal = tab.terminal;
        final ready = Completer<void>();
        void onOutput() {
          if (!ready.isCompleted && terminal.buffer.getText().contains('prompt')) ready.complete();
        }

        terminal.addListener(onOutput);
        output.add(Uint8List.fromList('\x1b]1337;File=inline=1:$gif\x07\r\nprompt'.codeUnits));
        await ready.future.timeout(const Duration(seconds: 5));
        terminal.removeListener(onOutput);
        final imageRow = terminal.buffer.lines.first.anchors.singleWhere((a) => a.invalidateOnErase);
        for (var i = 0; i < 3; i++) {
          terminal.keyInput(TerminalKey.enter);
          output.add(Uint8List.fromList('\r\nprompt'.codeUnits));
        }
        await pumpEventQueue();
        expect(service.writes.where((data) => data == '\r'), hasLength(3));
        expect(imageRow.attached, isTrue);
        terminal.keyInput(TerminalKey.keyL, ctrl: true);
        expect(imageRow.attached, isFalse);
      }
      await output.close();
      await controller.close(tab);
    });
  }

  test('two WSL distributions and SSH coexist without creating host objects', () async {
    final backend = MockBackend(config: const MockConfig.test());
    backend.terminal.localShellProfiles = const LocalShellProfiles(profiles: [ubuntu, debian]);
    final c = ProviderContainer(overrides: [appServicesProvider.overrideWithValue(backend.services)]);
    addTearDown(c.dispose);
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final hosts = await backend.inventory.watchHosts().first;
    final ctl = c.read(terminalTabsProvider.notifier);
    final ssh = await ctl.open(hosts.firstWhere((h) => h.name == 'raspberry-pi'));
    final first = await ctl.openTarget(const LocalTerminalTarget(ubuntu));
    final second = await ctl.openTarget(const LocalTerminalTarget(debian));
    await pumpEventQueue();
    expect(c.read(terminalTabsProvider).tabs, [ssh, first, second]);
    expect(first.host, isNull);
    expect(first.hostKey, isNull);
    expect(first.passwordPrompt, isNull);
    expect(first.sessionId, isNot(second.sessionId));
    expect((first.target as LocalTerminalTarget).profile.id, ubuntu.id);
    expect((second.target as LocalTerminalTarget).profile.id, debian.id);
    expect(await backend.inventory.watchHosts().first, hosts);
    expect(first.isConnected && second.isConnected, isTrue);
    final sent = <String>[];
    second.terminal.onOutput = sent.add;
    expect(ctl.insertIntoActive('printf ready'), isTrue);
    expect(sent, ['printf ready']);
    ctl.runInTab(second, 'should not run');
    expect(sent, ['printf ready'], reason: 'local generated Run must not append Enter');
    ctl.closeAll();
    await pumpEventQueue();
  });

  test('late local open after closeAll is closed and never resurrects a tab', () async {
    final backend = MockBackend(config: const MockConfig.test());
    final service = _DelayedTerminal();
    final c = ProviderContainer(
      overrides: [
        appServicesProvider.overrideWithValue(backend.services),
        terminalServiceProvider.overrideWithValue(service),
      ],
    );
    addTearDown(c.dispose);
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final ctl = c.read(terminalTabsProvider.notifier);
    final opening = ctl.openTarget(const LocalTerminalTarget(ubuntu));
    final failed = expectLater(opening, throwsA(isA<AppException>()));
    ctl.closeAll();
    service.opened.complete(
      TerminalSessionHandle(id: service.id, output: const Stream.empty(), events: const Stream.empty()),
    );
    await failed;
    expect(service.closed, [service.id]);
    expect(c.read(terminalTabsProvider).tabs, isEmpty);
  });

  test('shell dialect mapping distinguishes PowerShell, cmd, zsh and WSL', () {
    expect(terminalShellType(r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'), SnippetType.powershell);
    expect(terminalShellType('pwsh'), SnippetType.powershell);
    expect(terminalShellType('cmd'), SnippetType.cmd);
    expect(terminalShellType('/bin/zsh'), SnippetType.zsh);
    expect(const LocalTerminalTarget(ubuntu).shellType, SnippetType.shell);
  });

  test('approved runtime terminal adopts its handle without opening another process', () async {
    final backend = MockBackend(config: const MockConfig.test());
    final service = _DelayedTerminal();
    final c = ProviderContainer(
      overrides: [
        appServicesProvider.overrideWithValue(backend.services),
        terminalServiceProvider.overrideWithValue(service),
      ],
    );
    addTearDown(c.dispose);
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final events = StreamController<TerminalEvent>();
    final output = StreamController<Uint8List>();
    addTearDown(events.close);
    addTearDown(output.close);
    const target = LocalTerminalTarget(
      LocalShellProfile(id: 'flux-context', kind: 'cli', label: 'PROD · Flux · cluster', shell: '/bin/zsh'),
    );
    final handle = TerminalSessionHandle(id: service.id, output: output.stream, events: events.stream);
    final ctl = c.read(terminalTabsProvider.notifier);
    final opening = ctl.openRuntime('approved-native-terminal');
    expect(service.runtimeIds, ['approved-native-terminal']);
    service.attached.complete(RuntimeTerminalAttachment(target: target, handle: handle));
    final tab = await opening;
    events.add(const TerminalStateChanged(SessionConnectionState.connected));
    events.add(const TerminalTitleChanged('Flux'));
    await pumpEventQueue();
    expect(tab.isConnected, isTrue);
    expect(tab.title, 'Flux');
    expect(tab.sessionId, service.id);
    expect(service.opened.isCompleted, isFalse);
    expect(ctl.openHandle(target: target, handle: handle), same(tab));
    expect(c.read(terminalTabsProvider).tabs, [tab]);
    tab.terminal.onOutput?.call('flux check\r');
    await pumpEventQueue();
    expect(service.writes, ['flux check\r']);
    ctl.closeAll();
    await pumpEventQueue();
    expect(service.closed, [service.id]);
  });

  test('promoting an SSH tab preserves its streams, buffer and queued input after the editor closes', () async {
    final backend = MockBackend(config: const MockConfig.test());
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final host = (await backend.inventory.watchHosts().first).firstWhere((host) => host.name == 'raspberry-pi');
    final service = _DelayedTerminal();
    ProviderContainer scope() => ProviderContainer(
      overrides: [
        appServicesProvider.overrideWithValue(backend.services),
        terminalServiceProvider.overrideWithValue(service),
      ],
    );
    final editor = scope();
    final workspace = scope();
    addTearDown(workspace.dispose);
    final source = editor.read(terminalTabsProvider.notifier);
    final destination = workspace.read(terminalTabsProvider.notifier);
    final output = StreamController<Uint8List>();
    final events = StreamController<TerminalEvent>();
    addTearDown(output.close);
    addTearDown(events.close);
    final opening = source.open(host);
    service.opened.complete(TerminalSessionHandle(id: service.id, output: output.stream, events: events.stream));
    final tab = await opening;
    final terminal = tab.terminal;
    output.add(Uint8List.fromList('first '.codeUnits));
    source.runInTab(tab, 'pwd');
    await pumpEventQueue();
    expect(source.moveEditorTabTo(tab, destination), isTrue);
    expect(editor.read(terminalTabsProvider).tabs, isEmpty);
    editor.dispose();
    expect(workspace.read(terminalTabsProvider).active, same(tab));
    expect(tab.terminal, same(terminal));
    events.add(const TerminalStateChanged(SessionConnectionState.connected));
    events.add(const TerminalTitleChanged('live'));
    output.add(Uint8List.fromList('second'.codeUnits));
    await pumpEventQueue();
    expect(tab.title, 'live');
    expect(tab.terminal.buffer.getText(), contains('first second'));
    expect(service.writes, ['pwd\r']);
    tab.terminal.onOutput!('more');
    await pumpEventQueue();
    expect(service.writes.last, 'more');
    expect(service.closed, isEmpty);
    await destination.close(tab);
    expect(service.closed, [service.id]);
  });

  test('late runtime attachment after lock is closed and never opens a tab', () async {
    final backend = MockBackend(config: const MockConfig.test());
    final service = _DelayedTerminal();
    final c = ProviderContainer(
      overrides: [
        appServicesProvider.overrideWithValue(backend.services),
        terminalServiceProvider.overrideWithValue(service),
      ],
    );
    addTearDown(c.dispose);
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final ctl = c.read(terminalTabsProvider.notifier);
    final opening = ctl.openRuntime('late-native-terminal');
    final failed = expectLater(opening, throwsA(isA<AppException>()));
    ctl.closeAll();
    service.attached.complete(
      RuntimeTerminalAttachment(
        target: const LocalTerminalTarget(ubuntu),
        handle: TerminalSessionHandle(id: service.id, output: const Stream.empty(), events: const Stream.empty()),
      ),
    );
    await failed;
    expect(service.closed, [service.id]);
    expect(c.read(terminalTabsProvider).tabs, isEmpty);
  });
}

final class _DelayedTerminal implements TerminalService, LocalTerminalService, RuntimeTerminalService {
  final opened = Completer<TerminalSessionHandle>();
  final attached = Completer<RuntimeTerminalAttachment>();
  final id = TerminalSessionId.generate();
  final closed = <TerminalSessionId>[];
  final runtimeIds = <String>[];
  final writes = <String>[];
  final sizes = <TerminalSize>[];
  @override
  Future<RuntimeTerminalAttachment> attachRuntime(String runtimeId, {TerminalSize size = TerminalSize.initial}) {
    runtimeIds.add(runtimeId);
    return attached.future;
  }

  @override
  Future<TerminalSessionHandle> openLocal({required String profileId, required TerminalSize size, String? directory}) =>
      opened.future;
  @override
  Future<LocalShellProfiles> listLocalProfiles() async => const LocalShellProfiles(profiles: [ubuntu]);
  @override
  Future<void> close(TerminalSessionId id) async => closed.add(id);
  @override
  Future<TerminalSessionHandle> open({required ObjectId hostId, required TerminalSize size}) => opened.future;
  @override
  Future<void> write(TerminalSessionId id, Uint8List data) async => writes.add(String.fromCharCodes(data));
  @override
  Future<void> resize(TerminalSessionId id, TerminalSize size) async => sizes.add(size);
  @override
  Future<void> reconnect(TerminalSessionId id) async {}
  @override
  Future<void> answerHostKey(TerminalSessionId id, HostKeyDecision decision) async {}
  @override
  Future<void> answerPassword(TerminalSessionId id, SecretText? password) async => password?.wipe();
}
