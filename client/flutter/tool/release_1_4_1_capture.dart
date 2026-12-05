// Release screenshots use the production widgets and an isolated in-memory vault.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../test/helpers/automation_ui_proof.dart';
import '../test/helpers/test_app.dart';

void main() {
  final lang = Platform.environment['CC_GUIDE_LANGUAGE'] ?? 'ru';
  final tablet = Platform.environment['CC_RELEASE_TABLET'] == '1';
  testWidgets('capture the release workspace', (t) async {
    await loadAutomationProofFonts(t);
    await t.runAsync(() async {
      final uiFont = Platform.environment['CONSOLECRYPT_UI_PROOF_TEXT_FONT'] ?? 'C:/Windows/Fonts/segoeui.ttf';
      for (final family in [
        '.AppleSystemUIFont',
        '.SF UI Text',
        '.SF UI Display',
        'CupertinoSystemText',
        'CupertinoSystemDisplay',
        'SF Pro Text',
        'SF Pro Display',
        'Menlo',
        'SF Mono',
        'Courier',
        'Courier New',
      ]) {
        final mono = ['Menlo', 'SF Mono', 'Courier', 'Courier New'].contains(family);
        final data = File(mono ? 'C:/Windows/Fonts/consola.ttf' : uiFont).readAsBytesSync();
        await (FontLoader(family)..addFont(Future.value(ByteData.sublistView(data)))).load();
      }
      for (final (family, asset) in [
        ('ConsoleCryptTools', 'assets/fonts/ConsoleCryptTools.ttf'),
        ('ConsoleCryptSymbols', 'assets/nerd-fonts/ConsoleCryptSymbols.ttf'),
      ]) {
        await (FontLoader(family)..addFont(rootBundle.load(asset))).load();
      }
    });
    final b = testBackend();
    addTearDown(b.dispose);
    await b.debugSignInDemoAndUnlock();
    for (final request in b.devices.currentSnapshot.pendingRequests.toList()) {
      await b.devices.reject(request.requestId);
    }
    await b.profiles.rename(b.profiles.currentProfiles.activeId!, 'Demo');
    await b.settings.updateLocal(b.settings.currentLocal.copyWith(themeMode: AppThemeMode.dark));
    await pumpApp(t, b, locale: AppLocale.values.byName(lang), captureBoundary: true, size: const Size(1280, 720));
    final c = ProviderScope.containerOf(t.element(find.byType(Navigator).first));
    final route = c.read(routerProvider);
    Future<void> shot(String name) async {
      await t.pump();
      expect(t.takeException(), isNull);
      final boundary = t.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('automation-proof-root')));
      await t.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: tablet ? 1.5 : 1);
        try {
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          final folder = Directory(Platform.environment['CONSOLECRYPT_UI_PROOF_DIR']!);
          await folder.create(recursive: true);
          await File('${folder.path}/$name-$lang.png').writeAsBytes(png!.buffer.asUint8List());
        } finally {
          image.dispose();
        }
      });
    }

    if (tablet) {
      route.go(AppRoutes.hosts);
      await settle(t);
      await shot('01-hosts');
    }
    route.go(AppRoutes.settings);
    await settle(t);
    await tapKey(t, 'settings-section-4');
    final input = find.byKey(const ValueKey('settings-search'));
    await t.enterText(input, {'en': 'font', 'ru': 'шрифт', 'es': 'fuente', 'zh': '字体'}[lang]!);
    await settle(t);
    await shot(tablet ? '02-settings-search' : 'settings-search');
    await t.testTextInput.receiveAction(TextInputAction.search);
    await settle(t);
    await tapKey(t, 'settings-section-7');
    final about = find.byKey(const ValueKey('settings-about'));
    await t.ensureVisible(about);
    await settle(t);
    await shot(tablet ? '03-about' : 'about');
    if (tablet) return;
    final tabs = c.read(terminalTabsProvider.notifier);
    final host = b.inventory.currentHosts.firstWhere((h) => h.name == 'raspberry-pi');
    final left = await tabs.open(host);
    route.go(AppRoutes.terminal);
    await settle(t);
    await tabs.split(left, Axis.horizontal);
    final right = left.focused;
    await tabs.split(right, Axis.vertical);
    final bottom = left.focused;
    await settle(t);
    for (final (tab, command, output) in [
      (
        left,
        'docker compose ps',
        'NAME           SERVICE     STATUS\r\napi-1          api         Up 2 hours\r\npostgres-1     postgres    Up 2 hours (healthy)\r\nworker-1       worker      Up 2 hours',
      ),
      (right, 'df -h /data', 'Filesystem    Size    Used    Avail\r\n/dev/sda2     120G     38G      82G'),
      (bottom, 'ls /var/log', 'application.log   worker.log\r\nnginx             journal'),
    ]) {
      tab.hostKey = null;
      tab.passwordPrompt = null;
      tab.state = SessionConnectionState.connected;
      tab.terminal.write(
        '\x1b[2J\x1b[H\x1b[38;5;114mdeploy@raspberry-pi\x1b[0m \x1b[38;5;75m~/services\x1b[0m \$ $command\r\n$output\r\n\r\n\x1b[38;5;114mdeploy@raspberry-pi\x1b[0m \$ ',
      );
    }
    tabs.focusPane(bottom);
    await settle(t);
    await shot('terminal-panes');

    const profile = LocalShellProfile(id: 'demo-zsh', kind: 'shell', label: 'zsh', shell: '/bin/zsh');
    final stream = StreamController<Uint8List>();
    final tab = (await t.runAsync(
      () async => tabs.openHandle(
        target: const LocalTerminalTarget(profile),
        handle: TerminalSessionHandle(
          id: TerminalSessionId.generate(),
          output: stream.stream,
          events: const Stream.empty(),
        ),
      ),
    ))!;
    tab.state = SessionConnectionState.connected;
    await settle(t);
    final png = File('macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png').readAsBytesSync();
    stream.add(
      Uint8List.fromList(
        utf8.encode(
          '\x1b[38;5;114mdemo@local\x1b[0m ~/Pictures \$ imgcat consolecrypt.png\r\n\x1b]1337;File=inline=1;size=${png.length}:${base64.encode(png)}\x07\r\n\x1b[38;5;114mdemo@local\x1b[0m ~/Pictures \$ ',
        ),
      ),
    );
    for (var i = 0; i < 26; i++) {
      await t.pump();
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 35)));
    }
    await settle(t);
    expect(tab.terminal.buffer.cursorY, greaterThan(6));
    await shot('terminal-images');
    unawaited(stream.close());
  }, variant: TargetPlatformVariant.only(tablet ? TargetPlatform.android : TargetPlatform.macOS));
}
