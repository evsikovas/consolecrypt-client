import 'dart:typed_data';

import 'package:consolecrypt/app/app.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/queues/queues_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

class _Broker implements QueueBridge {
  String? kind;
  final calls = <String>[];
  @override
  Future<String> connect(Map<String, dynamic> config, Uint8List password) async {
    final settings = config['broker'] as Map<String, dynamic>;
    kind = settings['kind'] as String;
    expect(settings.containsKey('password'), false);
    return 'session1';
  }

  @override
  Future<List<Map<String, dynamic>>> inspect(String id, Map<String, dynamic> request) async {
    final op = request['op'] as String;
    calls.add(op);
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
  }
}

void main() {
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
      await tester.tap(find.text('Kafka').last);
      await settle(tester);
      await tester.tap(find.text('Redpanda').last);
      await settle(tester);
      final host = find.widgetWithText(TextField, 'Host');
      await tester.enterText(host, 'localhost');
      final connect = find.widgetWithText(FilledButton, 'Connect');
      await tester.ensureVisible(connect);
      await tester.tap(connect);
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
      await tester.tap(find.byTooltip('Disconnect').last);
      await settle(tester);
      expect(broker.calls.last, 'disconnect');
      expect(find.text('Saved connections'), findsOneWidget);
    });
  }
}
