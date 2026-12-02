import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/app/app.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/widgets/connection_picker.dart';
import 'package:consolecrypt/queues/queues_screen.dart';
import 'package:consolecrypt/queues/rabbit_management_api.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/automation_ui_proof.dart';
import '../helpers/test_app.dart';

class _Broker implements QueueBridge {
  String? kind;
  final calls = <String>[];
  final disconnected = <String>[];
  final sessions = <String, String>{};
  @override
  Future<String> connect(Map<String, dynamic> config, Uint8List password) async {
    final settings = config['broker'] as Map<String, dynamic>;
    kind = settings['kind'] as String;
    expect(settings.containsKey('password'), false);
    final id = 'session${sessions.length + 1}';
    sessions[id] = kind!;
    return id;
  }

  @override
  Future<List<Map<String, dynamic>>> inspect(String id, Map<String, dynamic> request) async {
    final op = request['op'] as String;
    calls.add(op);
    if (sessions[id] == 'rabbitmq') {
      return switch (op) {
        'list' || 'detail' => [
          {
            'name': 'orders.delivery',
            'state': 'running',
            'type': 'classic',
            'publishedPerSecond': 0.25,
            'ackedPerSecond': 0.2,
            'ready': 89,
            'unacked': 1,
            'consumers': 1,
            'vhost': '/',
          },
        ],
        'rabbit_list' => [
          {
            'items': [
              {'name': 'demo.queue', 'type': 'classic', 'vhost': '/'},
            ],
            'page': 1,
            'page_count': 1,
            'total_count': 1,
          },
        ],
        'sample' => [
          {
            'routing_key': 'orders.delivery',
            'exchange': '',
            'encoding': 'string',
            'bytes': 33,
            'value': '{"event":"order.dispatched"}',
          },
        ],
        _ => throw StateError(op),
      };
    }
    return switch (op) {
      'list' => [
        {'name': 'orders.events'},
      ],
      'detail' => [
        {
          'partition': 0,
          'leader': 1,
          'isr': [1],
          'first': 0,
          'end': 3,
        },
      ],
      'messages' => [
        for (var i = 0; i < 3; i++)
          {
            'partition': 0,
            'offset': i,
            'key': 'order-${4100 + i}',
            'timestamp': 1796198275786 + i * 1400,
            'value': jsonEncode({
              'event': i == 0 ? 'order.created' : 'order.dispatched',
              'orderId': 4100 + i,
              'amount': 102 + i,
              'currency': 'EUR',
            }),
          },
      ],
      'groups' => [
        {'name': 'billing', 'state': 'Stable'},
      ],
      'lag' => [
        {'partition': 0, 'committed': 1, 'end': 3, 'lag': 2},
      ],
      _ => throw StateError(op),
    };
  }

  @override
  Future<void> disconnect(String id) async {
    calls.add('disconnect');
    disconnected.add(id);
  }
}

class _MutationRecorder extends RabbitManagementBridge {
  final calls = <Map<String, dynamic>>[];
  @override
  Future<Map<String, dynamic>> mutate(String sessionId, Map<String, dynamic> request, {Uint8List? password}) async {
    calls.add(Map.of(request));
    return {'routed': true};
  }
}

Finder _savedRow(String name) => find.byWidgetPredicate((w) => w is SavedConnectionRow && w.name == name);

Future<void> _openSaved(WidgetTester tester, String name) async {
  final row = _savedRow(name);
  await tester.ensureVisible(row);
  await tester.tap(row);
  await settle(tester);
}

void main() {
  testWidgets('a saved RabbitMQ login opens topology and mutations require an explicit action', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final broker = _Broker();
    final mutations = _MutationRecorder();
    await pumpApp(
      tester,
      backend,
      locale: AppLocale.en,
      size: const Size(1100, 780),
      overrides: [queueBridgeProvider.overrideWithValue(broker), rabbitManagementProvider.overrideWithValue(mutations)],
    );
    final container = ProviderScope.containerOf(tester.element(find.byType(ConsoleCryptApp)));
    final profile = container.read(activeProfileProvider)!.id.value;
    final vault = container.read(vaultStatusProvider).value!.vaultId!.value;
    final secret = SecretText('fixture-only');
    await backend.services.inventory.saveQueueCredential(
      scope: '$profile/$vault',
      name: 'Rabbit lab',
      password: secret,
      broker: {'kind': 'rabbitmq', 'host': '127.0.0.1', 'port': 15672, 'tls': false, 'username': 'reader'},
    );
    secret.wipe();
    container.read(routerProvider).go(AppRoutes.queues);
    await settle(tester);
    await _openSaved(tester, 'Rabbit lab');
    await tapKey(tester, 'rabbit-page-topology');
    expect(find.text('demo.queue'), findsOneWidget);
    await tester.tap(find.byTooltip('Actions'));
    await settle(tester);
    await tester.tap(find.text('Purge queue'));
    await settle(tester);
    await tester.tap(find.text('Cancel').last);
    await settle(tester);
    expect(mutations.calls, isEmpty);
    await tester.tap(find.byTooltip('Actions'));
    await settle(tester);
    await tester.tap(find.text('Publish message'));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Message body'), 'test');
    await tester.tap(find.text('Publish message').last);
    await settle(tester);
    expect(mutations.calls.single, containsPair('routing_key', 'demo.queue'));
    expect(mutations.calls.single, containsPair('exchange', ''));
    expect(mutations.calls.single, containsPair('payload', 'test'));
  });

  testWidgets('lists existing profiles, edits their names, and confirms removal', (tester) async {
    await loadAutomationProofFonts(tester);
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final broker = _Broker();
    await pumpApp(
      tester,
      backend,
      locale: AppLocale.ru,
      captureBoundary: true,
      size: const Size(1280, 800),
      overrides: [queueBridgeProvider.overrideWithValue(broker)],
    );
    final container = ProviderScope.containerOf(tester.element(find.byType(ConsoleCryptApp)));
    final profile = container.read(activeProfileProvider)!.id.value;
    final vault = container.read(vaultStatusProvider).value!.vaultId!.value;
    final service = backend.services.settings;
    const host = '10.10.10.41';
    await service.updateLocal(
      service.currentLocal.copyWith(
        queueConnections: {
          '$profile/$vault': jsonEncode([
            {
              'kind': 'kafka',
              'name': 'Orders',
              'host': host,
              'port': 9092,
              'tls': false,
              'sasl': 'plain',
              'username': 'ccdemo',
            },
            {'kind': 'rabbitmq', 'name': 'Delivery', 'host': host, 'port': 15672, 'tls': false, 'username': 'ccdemo'},
            {
              'kind': 'bullmq',
              'name': 'Workers',
              'host': host,
              'port': 6379,
              'tls': false,
              'username': 'default',
              'database': 0,
              'prefix': 'bull',
            },
          ]),
        },
      ),
    );
    container.read(routerProvider).go(AppRoutes.queues);
    await settle(tester);
    final hoverRow = _savedRow('Orders');
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    final connect = find.descendant(of: hoverRow, matching: find.byType(GlassButton));
    final more = find.descendant(of: hoverRow, matching: find.byType(SavedConnectionMenu));
    await mouse.moveTo(tester.getCenter(more));
    await settle(tester);
    expect(tester.getRect(more).left - tester.getRect(connect).right, 8);
    final nextRow = _savedRow('Delivery');
    expect(tester.getRect(nextRow).top - tester.getRect(hoverRow).bottom, greaterThan(4));
    await captureAutomationWorkspace(tester, 'queue-connections');
    await mouse.removePointer();
    await tester.tap(_savedRow('Orders'));
    await settle(tester);
    expect(find.byType(EditableText).evaluate().any((e) => (e.widget as EditableText).obscureText), true);
    await tester.tap(find.text('Отмена').last);
    await settle(tester);
    expect(broker.kind, isNull);
    final row = _savedRow('Delivery');
    Future<void> menu(Finder entry, String item) async {
      await tester.tap(find.descendant(of: entry, matching: find.byIcon(Icons.more_horiz_rounded)));
      await settle(tester);
      final edit = tester.getRect(find.byKey(const ValueKey('saved-connection-edit')));
      final remove = tester.getRect(find.byKey(const ValueKey('saved-connection-remove')));
      expect(edit.height, 28);
      expect(remove.height, edit.height);
      expect(remove.left, edit.left);
      expect(remove.top, greaterThan(edit.bottom));
      await tester.tap(find.text(item).last);
      await settle(tester);
    }

    await menu(row, 'Изменить');
    final name = find.widgetWithText(TextField, 'Название подключения');
    await tester.enterText(name, 'Orders');
    await tapKey(tester, 'queue-save');
    expect(find.byKey(const ValueKey('queue-save')), findsOneWidget);
    await tester.enterText(name, 'Dispatch');
    await tapKey(tester, 'queue-save');
    expect(row, findsNothing);
    final renamed = _savedRow('Dispatch');
    expect(renamed, findsOneWidget);
    await menu(renamed, 'Удалить');
    await tester.tap(find.text('Удалить').last);
    await settle(tester);
    expect(renamed, findsNothing);
    expect(_savedRow('Workers'), findsOneWidget);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));
  for (final (size, scale) in [
    (const Size(360, 640), 1.3),
    (const Size(390, 844), 1.0),
    (const Size(780, 650), 1.25),
    (const Size(1440, 900), 1.0),
    (const Size(1920, 1080), 1.3),
  ]) {
    testWidgets('keeps individual sessions and their inspection state across navigation at $size', (tester) async {
      await loadAutomationProofFonts(tester);
      final backend = testBackend();
      addTearDown(backend.dispose);
      await backend.debugSignInDemoAndUnlock();
      final broker = _Broker();
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpApp(
        tester,
        backend,
        size: size,
        locale: AppLocale.ru,
        captureBoundary: true,
        overrides: [queueBridgeProvider.overrideWithValue(broker)],
      );
      final container = ProviderScope.containerOf(tester.element(find.byType(ConsoleCryptApp)));
      final profile = container.read(activeProfileProvider)!.id.value;
      final vault = container.read(vaultStatusProvider).value!.vaultId!.value;
      final service = backend.services.settings;
      await service.updateLocal(
        service.currentLocal.copyWith(
          queueConnections: {
            '$profile/$vault': jsonEncode([
              {
                'name': 'Orders',
                'kind': 'kafka',
                'host': '10.10.10.41',
                'port': 9092,
                'tls': false,
                'username': '',
                'sasl': 'none',
              },
              {
                'name': 'Delivery',
                'kind': 'rabbitmq',
                'host': '10.10.10.41',
                'port': 15672,
                'tls': false,
                'username': 'operator',
              },
            ]),
          },
        ),
      );
      await service.updateLocal(service.currentLocal.copyWith(themeMode: AppThemeMode.dark));
      final router = container.read(routerProvider);
      router.go(AppRoutes.queues);
      await settle(tester);
      if (size.width < 600) {
        expect(tester.getSize(find.byKey(const ValueKey('pending-approval-banner'))).height, lessThan(120));
      }
      final savedRow = tester.getRect(_savedRow('Orders'));
      if (size.width >= 1440) expect(savedRow.width, greaterThan(960));
      await _openSaved(tester, 'Orders');
      await tester.tap(find.text('orders.events'));
      await settle(tester);
      await tester.ensureVisible(find.byIcon(Icons.subject));
      await settle(tester);
      expect(find.byIcon(Icons.subject).hitTestable(), findsOneWidget);
      await tester.tap(size.width < 600 ? find.byIcon(Icons.subject) : find.text('Партиция 0'));
      await settle(tester);
      expect(find.text('order.created'), findsOneWidget);
      if (size.width > 1000) await captureAutomationWorkspace(tester, 'queue-messages');
      await tapKey(tester, 'queue-manager');
      if (find.byKey(const ValueKey('queue-manager')).evaluate().isNotEmpty) await tapKey(tester, 'queue-manager');
      await _openSaved(tester, 'Delivery');
      final password = find.byType(EditableText).evaluate().singleWhere((e) => (e.widget as EditableText).obscureText);
      await tester.enterText(find.byWidget(password.widget), 'test');
      await tester.tap(find.text('Подключиться').last);
      await settle(tester);
      await tester.tap(find.text('orders.delivery'));
      await settle(tester);
      expect(find.text('Доставка сообщений'), findsOneWidget);
      expect(find.text('89'), findsOneWidget);
      final count = tester.getRect(find.text('89'));
      final title = tester.getRect(find.text('Доставка сообщений'));
      expect(count.top, greaterThanOrEqualTo(title.bottom));
      final manager = tester.getRect(find.byKey(const ValueKey('queue-manager')));
      expect(manager.width, lessThanOrEqualTo(size.width < 600 ? 56 : 340));
      final tabLabel = tester.getRect(
        find.descendant(
          of: find.byKey(const ValueKey('queue-tab-session2')),
          matching: find.text('Delivery', findRichText: true),
        ),
      );
      final tabClose = tester.getRect(
        find.descendant(
          of: find.byKey(const ValueKey('queue-tab-session2')),
          matching: find.byIcon(Icons.close_rounded),
        ),
      );
      expect(tabLabel.right, lessThanOrEqualTo(tabClose.left));
      await captureAutomationWorkspace(tester, 'rabbit-${size.width.toInt()}');
      await tester.ensureVisible(find.byTooltip('Посмотреть одно сообщение'));
      await tester.tap(find.byTooltip('Посмотреть одно сообщение'));
      await settle(tester);
      await tester.tap(find.text('Отмена').last);
      await settle(tester);
      expect(broker.calls, isNot(contains('sample')));
      await tester.ensureVisible(find.byTooltip('Посмотреть одно сообщение'));
      await tester.tap(find.byTooltip('Посмотреть одно сообщение'));
      await settle(tester);
      await tester.tap(find.text('Прочитать').last);
      await settle(tester);
      expect(find.text('order.dispatched'), findsOneWidget);
      router.go(AppRoutes.hosts);
      await settle(tester);
      router.go(AppRoutes.queues);
      await settle(tester);
      expect(find.text('order.dispatched'), findsOneWidget);
      await tapKey(tester, 'queue-manager');
      if (find.byKey(const ValueKey('queue-manager')).evaluate().isNotEmpty) await tapKey(tester, 'queue-manager');
      await _openSaved(tester, 'Orders');
      expect(find.text('order.created'), findsOneWidget);
      expect(broker.calls.where((op) => op == 'messages'), hasLength(1));
      expect(broker.calls.where((op) => op == 'sample'), hasLength(1));
      expect(broker.sessions, hasLength(2));
      expect(broker.disconnected, isEmpty);
      final tab = find.byKey(const ValueKey('queue-tab-session1'));
      final close = find.descendant(of: tab, matching: find.byIcon(Icons.close_rounded));
      await tester.ensureVisible(close);
      await tester.tap(close);
      await settle(tester);
      expect(broker.disconnected, ['session1']);
      expect(find.text('order.dispatched'), findsOneWidget);
      await backend.vault.lock();
      await settle(tester);
      expect(broker.disconnected, ['session1', 'session2']);
    }, variant: const TargetPlatformVariant({TargetPlatform.windows}));
  }
  for (final size in [const Size(390, 844), const Size(1600, 1000)]) {
    testWidgets('opens Redpanda from navigation and inspects a group at $size', (tester) async {
      final backend = testBackend();
      addTearDown(backend.dispose);
      await backend.debugSignInDemoAndUnlock();
      final broker = _Broker();
      await pumpApp(tester, backend, size: size, overrides: [queueBridgeProvider.overrideWithValue(broker)]);
      final container = ProviderScope.containerOf(tester.element(find.byType(ConsoleCryptApp)));
      container.read(routerProvider).go(AppRoutes.queues);
      await settle(tester);
      expect(find.widgetWithText(TextField, 'Host'), findsNothing);
      await tapKey(tester, 'queues-new');
      await tester.tap(find.text('Kafka').last);
      await settle(tester);
      await tester.tap(find.text('Redpanda').last);
      await settle(tester);
      final host = find.widgetWithText(TextField, 'Host');
      await tester.enterText(host, 'localhost');
      await tapKey(tester, 'queue-save');
      expect(broker.kind, isNull);
      await tester.tap(_savedRow('Redpanda · localhost:9093'));
      await settle(tester);
      expect(broker.kind, 'redpanda');
      await tester.tap(find.text('orders.events'));
      await settle(tester);
      final groups = find.text('Consumer groups');
      expect(tester.getRect(groups).right, lessThanOrEqualTo(size.width));
      await tester.tap(groups);
      await settle(tester);
      await tester.tap(find.text('billing'));
      await settle(tester);
      expect(broker.calls, containsAllInOrder(['list', 'detail', 'groups', 'lag']));
      if (size.width < 840) {
        expect(find.widgetWithText(TextField, 'Search'), findsNothing);
        await tester.tap(find.byTooltip('Back').last);
        await settle(tester);
      }
      expect(find.widgetWithText(TextField, 'Search'), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('queue-tab-session1')),
          matching: find.byIcon(Icons.close_rounded),
        ),
      );
      await settle(tester);
      expect(broker.calls.last, 'disconnect');
      expect(find.byKey(const ValueKey('queues-new')), findsOneWidget);
    });
  }
}
