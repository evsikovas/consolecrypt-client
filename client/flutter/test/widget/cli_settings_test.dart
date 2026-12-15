import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/l10n/app_localizations.dart';
import 'package:consolecrypt/settings/cli_installer.dart';
import 'package:consolecrypt/settings/cli_settings.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

class _Installer extends CliInstaller {
  _Installer({this.bundled = true, this.skillState = SkillInstallState.missing, this.stale = false});
  final SkillInstallState skillState;
  bool stale;
  bool reinstalled = false;
  final bool bundled;
  bool installed = false;
  bool onPath = true;
  bool canRepairPath = true;
  int repairs = 0;
  int installs = 0, removals = 0;
  final skillClients = <SkillClient>[];

  @override
  Future<SkillInstallation> skillStatus(SkillClient client) async => SkillInstallation(
    skillState,
    installedVersion: skillState == SkillInstallState.outdated ? '1.5.0' : '1.5.1+101034',
    bundledVersion: '1.5.1+101034',
  );

  @override
  Future<SkillInstallation> installSkill(SkillClient client, {bool reinstall = false}) async {
    skillClients.add(client);
    reinstalled = reinstall;
    return const SkillInstallation(
      SkillInstallState.current,
      installedVersion: '1.5.1+101034',
      preservedLegacy: ['cc-result'],
    );
  }

  @override
  Future<CliCommandState> state() async => CliCommandState(
    bundled: bundled ? '/Applications/ConsoleCrypt.app/Contents/Helpers/consolecrypt-cli' : null,
    installed: installed || stale,
    installedVersion: stale
        ? '1.5.0'
        : installed
        ? '1.5.1'
        : null,
    bundledVersion: '1.5.1',
    needsUpdate: stale,
    onPath: onPath,
    canRepairPath: canRepairPath,
    pathProfile: '/Users/test/.zprofile',
    location: '/usr/local/bin/consolecrypt-cli',
  );

  @override
  Future<void> repairPath() async {
    repairs++;
    onPath = true;
  }

  @override
  Future<void> install() async {
    installs++;
    stale = false;
    installed = true;
  }

  @override
  Future<void> uninstall() async {
    removals++;
    installed = false;
  }
}

Future<void> _pump(WidgetTester tester, CliInstaller installer) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [cliInstallerProvider.overrideWithValue(installer)],
      child: const MaterialApp(
        locale: Locale('ru'),
        localizationsDelegates: [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: SingleChildScrollView(child: CliSettingsSection())),
      ),
    ),
  );
  await settle(tester);
}

void main() {
  for (final client in SkillClient.values) {
    testWidgets('installs the unified skill for ${client.label} from Settings', (tester) async {
      final installer = _Installer();
      await _pump(tester, installer);
      await tapKey(tester, 'cli-skills');
      expect(find.byTooltip('Инструкция по установке скиллов · ${client.label}'), findsOneWidget);
      final guide = tester.getRect(find.byTooltip('Инструкция по установке скиллов · ${client.label}'));
      final label = find.text(client.label);
      final choice = find.byKey(ValueKey('skill-choice-${client.name}'));
      final hit = tester.getRect(choice);
      expect(tester.getRect(label).left - hit.left, greaterThanOrEqualTo(12));
      expect(guide.left - hit.right, greaterThanOrEqualTo(8));
      expect(installer.skillClients, isEmpty);
      expect(isEnabled(tester, 'skill-install-confirm'), isFalse);
      final surface = find.descendant(of: choice, matching: find.byType(Material)).first;
      Material painted() => tester.widget<Material>(surface);
      BorderSide border() => (painted().shape! as OutlinedBorder).side;
      final idleBorder = border();
      final idleColor = painted().color;
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(hit.center);
      await settle(tester);
      expect(border(), isNot(idleBorder));
      await tester.tap(label);
      await mouse.moveTo(Offset.zero);
      await settle(tester);
      expect(border(), isNot(idleBorder));
      expect(painted().color, isNot(idleColor));
      expect(find.byIcon(Icons.radio_button_checked), findsOneWidget);
      await mouse.removePointer();
      expect(installer.skillClients, isEmpty);
      await tapKey(tester, 'skill-install-confirm');
      expect(installer.skillClients, [client]);
      expect(find.textContaining('Сохранены изменённые копии: cc-result'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }
  testWidgets('long skill results fit below the title and dismiss control on a narrow window', (tester) async {
    tester.view.physicalSize = const Size(360, 660);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _pump(tester, _Installer());
    await tapKey(tester, 'cli-skills');
    await tapKey(tester, 'skill-choice-codex');
    await tapKey(tester, 'skill-install-confirm');
    final title = tester.getRect(find.text('Codex'));
    final body = find.textContaining('Сохранены изменённые копии');
    expect(tester.widget<Text>(body).data, contains('1.5.1+101034'));
    final result = tester.getRect(body);
    final close = find.byIcon(Icons.close_rounded);
    final button = tester.getRect(find.ancestor(of: close, matching: find.byType(GlassIconButton)).first);
    expect((button.center.dy - title.center.dy).abs(), lessThan(1.0));
    expect(result.left, closeTo(title.left, 1));
    expect(result.top, greaterThanOrEqualTo(title.bottom));
    expect(result.right, lessThan(360 - 8));
    expect(tester.widget<Text>(body).maxLines, isNull);
    expect(result.bottom, lessThan(660 - 24));
    await tester.tap(close);
    await settle(tester);
    expect(body, findsNothing);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('installs and removes the bundled command from Settings', (tester) async {
    final installer = _Installer();
    await _pump(tester, installer);
    expect(find.text('CLI-утилита'), findsOneWidget);
    expect(find.text('Команда consolecrypt-cli ещё не установлена в систему.'), findsOneWidget);
    await tapKey(tester, 'cli-install');
    expect(installer.installs, 1);
    expect(find.text('Установлено: /usr/local/bin/consolecrypt-cli'), findsOneWidget);
    await tapKey(tester, 'cli-uninstall');
    expect(installer.removals, 1);
    expect(find.byKey(const ValueKey('cli-install')), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('adds a missing CLI path without reinstalling the executable', (tester) async {
    final installer = _Installer()
      ..installed = true
      ..onPath = false;
    await _pump(tester, installer);
    expect(find.textContaining('/Users/test/.zprofile'), findsOneWidget);
    await tapKey(tester, 'cli-add-path');
    expect(installer.repairs, 1);
    expect(installer.installs, 0);
    expect(find.byKey(const ValueKey('cli-add-path')), findsNothing);
    expect(find.byKey(const ValueKey('cli-not-on-path')), findsNothing);
    expect(find.textContaining('consolecrypt-cli --version'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('shows manual PATH instructions for an unsupported shell', (tester) async {
    final installer = _Installer()
      ..installed = true
      ..onPath = false
      ..canRepairPath = false;
    await _pump(tester, installer);
    expect(find.byKey(const ValueKey('cli-add-path')), findsNothing);
    expect(find.byKey(const ValueKey('cli-not-on-path')), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('updates an older CLI and then offers to reinstall the current copy', (tester) async {
    final installer = _Installer(stale: true);
    await _pump(tester, installer);
    expect(find.text('Установлена версия 1.5.0'), findsOneWidget);
    expect(find.text('Доступна версия 1.5.1'), findsOneWidget);
    await tapKey(tester, 'cli-update');
    await tapKey(tester, 'cli-reinstall');
    expect(installer.installs, 2);
    expect(find.text('Установлена версия 1.5.1'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  for (final state in [SkillInstallState.current, SkillInstallState.outdated, SkillInstallState.modified]) {
    testWidgets('shows the action for a ${state.name} skill', (tester) async {
      final installer = _Installer(skillState: state);
      await _pump(tester, installer);
      await tapKey(tester, 'cli-skills');
      await tapKey(tester, 'skill-choice-codex');
      if (state == SkillInstallState.modified) {
        expect(isEnabled(tester, 'skill-install-confirm'), isFalse);
      } else {
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('skill-install-confirm')),
            matching: find.text(state == SkillInstallState.current ? 'Переустановить' : 'Обновить'),
          ),
          findsOneWidget,
        );
        await tapKey(tester, 'skill-install-confirm');
        expect(installer.reinstalled, state == SkillInstallState.current);
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets('a build without the command explains where to get it', (tester) async {
    await _pump(tester, _Installer(bundled: false));
    expect(find.byKey(const ValueKey('cli-install')), findsNothing);
    expect(find.textContaining('нет consolecrypt-cli'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('phones have no command line section', (tester) async {
    await _pump(tester, _Installer());
    expect(find.byKey(const ValueKey('settings-cli')), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
