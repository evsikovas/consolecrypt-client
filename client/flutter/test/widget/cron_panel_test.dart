import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/core/bridge/mapping.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/hosts/cron_panel.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/automation_ui_proof.dart';
import '../helpers/test_app.dart';

void main() {
  testWidgets('SSH scheduler previews a task and writes only after review', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    Json? change;
    await pumpApp(
      tester,
      backend,
      size: AppPlatform.isMobile ? const Size(390, 800) : const Size(1440, 900),
      overrides: [
        cronRequestProvider.overrideWithValue((tab, op) async {
          switch (op['action']) {
            case 'list':
              return {
                'user': 'deploy',
                'zone': 'UTC',
                'zone_label': 'UTC +0000',
                'now': 1735689600,
                'revision': 'v1',
                'append_zone': 'UTC',
                'jobs': [
                  if (change != null)
                    {...change!, 'line': 1, 'user': 'deploy', 'source': '', 'zone': 'UTC', 'supported': true},
                ],
              };
            case 'preview':
              return {
                'valid': true,
                'times': ['2025-01-01 09:00 UTC'],
              };
            case 'apply':
              expect(tab.host!.name, 'prod-web-1');
              expect(op['revision'], 'v1');
              change = op['change'] as Json;
              return {'saved': true};
            default:
              throw StateError('unexpected request');
          }
        }),
      ],
    );
    final entry = AppPlatform.isMobile ? 'terminal-tool-scheduler' : 'nav-scheduler';
    expect(find.byKey(ValueKey(entry)), findsNothing);
    await enterKey(tester, 'hosts-search', 'prod-web');
    await tapKey(tester, 'connect-prod-web-1');
    await tapKey(tester, entry);
    expect(find.text('No tasks in this crontab.'), findsOneWidget);
    await tapKey(tester, 'cron-new');
    await enterKey(tester, 'cron-command', 'echo demo');
    await tapKey(tester, 'cron-save');
    expect(change, isNull);
    expect(find.text('After'), findsOneWidget);
    await tapKey(tester, 'cron-confirm');
    expect(change?['command'], 'echo demo');
    expect(change?['enabled'], true);
    expect(find.text('echo demo'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.android, TargetPlatform.iOS}));
  testWidgets('Russian system task shows readable command and forecast on separate lines', (tester) async {
    await loadAutomationProofFonts(tester);
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    const command = 'cd / && run-parts --report /etc/cron.hourly';
    await pumpApp(
      tester,
      backend,
      locale: AppLocale.ru,
      size: const Size(1280, 800),
      captureBoundary: true,
      overrides: [
        cronRequestProvider.overrideWithValue(
          (_, op) async => switch (op['action']) {
            'preview' => {
              'valid': true,
              'times': ['2026-12-02 08:17 UTC', '2026-12-02 09:17 UTC'],
            },
            'list' || 'system' => {
              'user': 'root',
              'zone_label': 'Etc/UTC',
              'now': 1796198400,
              'revision': '1',
              'append_zone': 'Etc/UTC',
              'jobs': [
                if (op['action'] == 'system')
                  {
                    'line': 1,
                    'name': '',
                    'expression': '17 * * * *',
                    'enabled': true,
                    'command': command,
                    'user': 'root',
                    'zone': 'Etc/UTC',
                    'source': '/etc/crontab',
                    'supported': true,
                  },
              ],
            },
            _ => throw StateError('Unexpected write'),
          },
        ),
      ],
    );
    await enterKey(tester, 'hosts-search', 'prod-web');
    await tapKey(tester, 'connect-prod-web-1');
    await tapKey(tester, 'nav-scheduler');
    await tester.tap(find.text('Задачи пользователя').last);
    await settle(tester);
    await tester.tap(find.text('Системные задачи').last);
    await settle(tester);
    await tester.tap(find.text(command));
    await settle(tester);
    expect(find.text('Команда'), findsOneWidget);
    expect(find.text('Только просмотр'), findsOneWidget);
    expect(find.byKey(const ValueKey('cron-command')), findsNothing);
    expect(find.widgetWithText(SelectableText, command), findsOneWidget);
    final next = find.text('2026-12-02 08:17 UTC'), later = find.text('2026-12-02 09:17 UTC');
    expect(tester.getTopLeft(later).dy, greaterThan(tester.getTopLeft(next).dy));
    await captureAutomationWorkspace(tester, 'cron-system');
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));
  testWidgets('a pending action is discarded when switching SSH tabs', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final actions = <String>[];
    await pumpApp(
      tester,
      backend,
      size: const Size(1440, 900),
      overrides: [
        cronRequestProvider.overrideWithValue((tab, operation) async {
          actions.add(operation['action'] as String);
          if (operation['action'] == 'preview') return {'valid': true, 'times': <String>[]};
          return {
            'user': 'deploy',
            'zone': 'UTC',
            'zone_label': 'UTC',
            'now': 1735689600,
            'revision': 'v1',
            'append_zone': 'UTC',
            'jobs': [
              if (tab.host!.name == 'prod-web-1')
                {
                  'line': 0,
                  'name': 'Nightly',
                  'enabled': true,
                  'expression': '@daily',
                  'command': 'echo demo',
                  'user': 'deploy',
                  'zone': 'UTC',
                  'source': '',
                  'supported': true,
                },
            ],
          };
        }),
      ],
    );
    await enterKey(tester, 'hosts-search', 'prod-web');
    await tapKey(tester, 'connect-prod-web-1');
    await tapKey(tester, 'nav-scheduler');
    await tester.tap(find.text('Nightly'));
    await settle(tester);
    final run = find.text('Run now');
    await tester.ensureVisible(run);
    await tester.tap(run);
    await settle(tester);
    expect(find.text('Run this saved command on the server?'), findsOneWidget);
    final container = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    await container
        .read(terminalTabsProvider.notifier)
        .open(backend.inventory.currentHosts.firstWhere((h) => h.name == 'raspberry-pi'));
    await settle(tester);
    expect(find.byKey(const ValueKey('cron-confirm')), findsNothing);
    expect(find.text('No tasks in this crontab.'), findsOneWidget);
    expect(actions, isNot(contains('run')));
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));
}
