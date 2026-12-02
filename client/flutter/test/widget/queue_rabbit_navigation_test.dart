import 'dart:typed_data';

import 'package:consolecrypt/app/app.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/widgets/connection_picker.dart';
import 'package:consolecrypt/queues/queues_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/automation_ui_proof.dart';
import '../helpers/test_app.dart';

class _Vhosts implements QueueBridge {
  static const queues = [
    {'name': 'orders', 'vhost': '/', 'type': 'classic'},
    {'name': 'orders', 'vhost': '/billing', 'type': 'quorum'},
  ];
  final calls = <Map<String, dynamic>>[];
  @override
  Future<String> connect(Map<String, dynamic> config, Uint8List password) async => 'rabbit-fixture';
  @override
  Future<void> disconnect(String id) async {}
  @override
  Future<List<Map<String, dynamic>>> inspect(String id, Map<String, dynamic> request) async {
    calls.add(Map.of(request));
    return switch (request['op']) {
      'list' => queues,
      'rabbit_list' => [
        {'items': queues, 'page': 1, 'page_count': 1, 'total_count': queues.length},
      ],
      'detail' => [
        {
          'name': request['name'],
          'vhost': request['vhost'],
          'state': 'running',
          'ready': 12,
          'unacked': 2,
          'consumers': 1,
        },
      ],
      _ => throw StateError('Unexpected operation ${request['op']}'),
    };
  }
}

void main() {
  for (final size in [const Size(390, 844), const Size(780, 650), const Size(1440, 900)]) {
    testWidgets('RabbitMQ navigation stays separate and opens the exact queue at $size', (tester) async {
      final backend = testBackend(), broker = _Vhosts();
      addTearDown(backend.dispose);
      await backend.debugSignInDemoAndUnlock();
      if (size.width == 780) {
        tester.platformDispatcher.textScaleFactorTestValue = 1.4;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      }
      await loadAutomationProofFonts(tester);
      await pumpApp(
        tester,
        backend,
        locale: AppLocale.ru,
        size: size,
        captureBoundary: true,
        overrides: [queueBridgeProvider.overrideWithValue(broker)],
      );
      final state = ProviderScope.containerOf(tester.element(find.byType(ConsoleCryptApp)));
      final scope =
          '${state.read(activeProfileProvider)!.id.value}/${state.read(vaultStatusProvider).value!.vaultId!.value}';
      final pass = SecretText('fixture-only');
      try {
        await backend.services.inventory.saveQueueCredential(
          scope: scope,
          name: 'Rabbit lab',
          password: pass,
          broker: {'kind': 'rabbitmq', 'host': 'localhost', 'port': 15672, 'tls': false, 'username': 'reader'},
        );
      } finally {
        pass.wipe();
      }
      final settings = backend.services.settings;
      await settings.updateLocal(settings.currentLocal.copyWith(themeMode: AppThemeMode.dark));
      state.read(routerProvider).go(AppRoutes.queues);
      await settle(tester);
      final saved = find.byWidgetPredicate((w) => w is SavedConnectionRow && w.name == 'Rabbit lab');
      await tester.tap(saved);
      await settle(tester);
      final nav = find.byKey(const ValueKey('rabbit-page-bar'));
      void checkBars() {
        final sessions = tester.getRect(find.byKey(const ValueKey('queue-tab-rabbit-fixture')));
        final tabs = tester.getRect(nav);
        final body = tester.getRect(find.byKey(const ValueKey('queue-session-content')));
        expect(tabs.top - sessions.bottom, greaterThanOrEqualTo(8));
        expect(body.top - tabs.bottom, greaterThanOrEqualTo(8));
        final buttons = [
          'overview',
          'queues',
          'topology',
          'admin',
        ].map((id) => tester.getRect(find.byKey(ValueKey('rabbit-page-$id')))).toList();
        for (var i = 0; i < buttons.length; i++) {
          expect(buttons[i].top, greaterThanOrEqualTo(tabs.top));
          expect(buttons[i].bottom, lessThanOrEqualTo(tabs.bottom));
          if (i > 0) expect(buttons[i].left, greaterThan(buttons[i - 1].right));
        }
      }

      checkBars();
      Future<void> topology() async {
        final tab = find.byKey(const ValueKey('rabbit-page-topology'));
        await tester.ensureVisible(tab);
        await tester.tap(tab);
        await settle(tester);
        checkBars();
      }

      await topology();
      expect(broker.calls.where((q) => q['resource'] == 'queues'), isNotEmpty);
      final first = find.byKey(const ValueKey(('rabbit-topology-queue', '/', 'orders')));
      final second = find.byKey(const ValueKey(('rabbit-topology-queue', '/billing', 'orders')));
      final list = find.byKey(const ValueKey(('rabbit-topology-list', 'queues')));
      final scroll = find.descendant(of: list, matching: find.byType(Scrollable));
      Future<Finder> reveal(Finder row, double delta) async {
        final title = find.descendant(of: row, matching: find.text('orders'));
        await tester.scrollUntilVisible(title, delta, scrollable: scroll);
        await settle(tester);
        expect(title.hitTestable(), findsOneWidget);
        return title;
      }

      if (size.width > 1000) {
        expect(find.text('orders'), findsNWidgets(2));
        expect(tester.getRect(second).top, greaterThan(tester.getRect(first).bottom));
        final menu = find.descendant(of: second, matching: find.byType(PopupMenuButton<String>));
        expect(
          tester.getRect(menu).left,
          greaterThan(tester.getRect(find.descendant(of: second, matching: find.text('orders'))).left),
        );
      }
      await tester.tap(await reveal(second, 45));
      await settle(tester);
      expect(broker.calls.where((c) => c['op'] == 'detail').last, {
        'op': 'detail',
        'vhost': '/billing',
        'name': 'orders',
      });
      expect(find.text('Виртуальный хост · /billing'), findsOneWidget);
      await topology();
      await reveal(second, 45);
      expect(tester.widget<ListTile>(second).selected, isTrue);
      await captureAutomationWorkspace(tester, 'rabbit-topology-queues-${size.width.toInt()}');
      final title = await reveal(first, -45);
      expect(tester.widget<ListTile>(first).selected, isFalse);
      await tester.tap(title);
      await settle(tester);
      expect(broker.calls.where((c) => c['op'] == 'detail').last['vhost'], '/');
      expect(tester.takeException(), isNull);
    });
  }
}
