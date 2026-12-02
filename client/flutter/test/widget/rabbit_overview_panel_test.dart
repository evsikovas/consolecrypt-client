import 'dart:async';
import 'dart:typed_data';

import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/queues/queues_screen.dart';
import 'package:consolecrypt/queues/rabbit_management_api.dart';
import 'package:consolecrypt/src/rust/api/error.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

typedef _Map = Map<String, dynamic>;
const _samples = [
  {'timestamp': 11000, 'sample': 50},
  {'timestamp': 6000, 'sample': 20},
  {'timestamp': 1000, 'sample': 5},
];
const _data = {
  'cluster_name': 'cluster-west',
  'rabbitmq_version': '4.3.2',
  'erlang_version': '27.0',
  'object_totals': {'connections': 1, 'queues': 3},
  'queue_totals': {
    'messages_ready': 50,
    'messages_ready_details': {'samples': _samples},
  },
  'message_stats': {
    'publish_details': {'rate': 6, 'samples': _samples},
  },
};

class _Api implements QueueBridge {
  final calls = <(_Map, String)>[];
  bool denyNodes = false, restrictHistory = false;
  Completer<List<_Map>>? firstCluster;
  @override
  Future<List<_Map>> inspect(String id, _Map request) async {
    calls.add((request, id));
    if (request['op'] == 'rabbit_overview') {
      if (firstCluster != null && id == 'first') return firstCluster!.future;
      return [
        restrictHistory ? {'cluster_name': 'limited'} : _data,
      ];
    }
    if (request['resource'] == 'nodes' && denyNodes) {
      throw const BridgeError(code: 'authentication', message: '', details: {'rule': 'forbidden'});
    }
    final row = switch (request['resource']) {
      'connections' => {'name': 'socket-${request['page']}', 'user': 'reader'},
      'nodes' => {'name': 'rabbit@west', 'running': true, 'mem_used': 1048576},
      _ => <String, dynamic>{},
    };
    return [
      {
        'items': [row],
        'page': request['page'],
        'page_count': 2,
        'total_count': 2,
      },
    ];
  }

  @override
  Future<String> connect(_Map config, Uint8List password) => throw UnimplementedError();
  @override
  Future<void> disconnect(String id) => throw UnimplementedError();
}

class _Management extends RabbitManagementBridge {
  final passed = <(String, _Map)>[];
  @override
  Future<_Map> mutate(String sessionId, _Map request, {Uint8List? password}) async {
    passed.add((sessionId, request));
    return {};
  }
}

Future<void> _pump(
  WidgetTester tester,
  _Api api, {
  bool active = true,
  String id = 'first',
  _Management? management,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [if (management != null) rabbitManagementProvider.overrideWithValue(management)],
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: const [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: RabbitOverviewPanel(api: api, sessionId: id, active: active),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  test('RabbitMQ samples retain real times and rates split across counter resets', () {
    expect(rabbitMetricSamples({'samples': _samples}, rate: true), [
      (time: 6000, value: 3.0),
      (time: 11000, value: 6.0),
    ]);
    final data = {
      'samples': [
        ..._samples,
        {'timestamp': 16000, 'sample': 0},
        {'timestamp': 16000, 'sample': 1},
        {'timestamp': 17000, 'sample': 3},
        {'timestamp': -1, 'sample': 100},
      ],
    };
    expect(rabbitMetricSamples(data, rate: true).last, (time: 17000, value: 2.0));
    expect(rabbitMetricSamples(data, rate: true)[2], (time: 16000, value: null));
    expect(rabbitMetricSamples(data, rate: false).first, (time: 1000, value: 5.0));
    expect(rabbitMetricSamples(null, rate: true), isEmpty);
  });

  testWidgets('reads counts, samples and nodes; resources page independently', (tester) async {
    final api = _Api();
    tester.view.physicalSize = const Size(1100, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _pump(tester, api);
    expect(find.text('cluster-west'), findsOneWidget);
    expect(find.text('RabbitMQ 4.3.2 · Erlang 27.0'), findsOneWidget);
    expect(find.text('rabbit@west'), findsOneWidget);
    expect(find.text('Online'), findsOneWidget);
    expect(find.text('No historical samples available'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('rabbit-tab-connections')));
    await tester.pump();
    expect(find.text('socket-1'), findsOneWidget);
    await tester.tap(find.byTooltip('Next page'));
    await tester.pump();
    expect(find.text('socket-2'), findsOneWidget);
    expect(api.calls.last.$1, {'op': 'rabbit_list', 'resource': 'connections', 'page': 2, 'page_size': 50});
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('closing a connection requires confirmation and refreshes the selected page', (tester) async {
    final api = _Api(), management = _Management();
    tester.view.physicalSize = const Size(1100, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _pump(tester, api, management: management);
    await tester.tap(find.byKey(const ValueKey('rabbit-tab-connections')));
    await tester.pumpAndSettle();
    final close = find.byKey(const ValueKey('rabbit-close-socket-1'));
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.text('socket-1'), findsNWidgets(2));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(management.passed, isEmpty);
    await tester.tap(close);
    await tester.pumpAndSettle();
    final reads = api.calls.length;
    await tester.tap(find.byKey(const ValueKey('confirm-ok')));
    await tester.pumpAndSettle();
    expect(management.passed.single.$2, {'op': 'close_connection', 'name': 'socket-1'});
    expect(api.calls.length, greaterThan(reads));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a hidden panel stops polling and stale sessions cannot replace the active dashboard', (tester) async {
    final api = _Api()..firstCluster = Completer();
    await _pump(tester, api);
    await _pump(tester, api, id: 'second');
    api.firstCluster!.complete([
      {'cluster_name': 'stale'},
    ]);
    await tester.pump();
    expect(find.text('cluster-west'), findsOneWidget);
    await _pump(tester, api, id: 'second', active: false);
    final calls = api.calls.length;
    await tester.pump(const Duration(seconds: 15));
    expect(api.calls.length, calls);
    await _pump(tester, api, id: 'second');
    expect(api.calls.length, greaterThan(calls));
    await tester.tap(find.byTooltip('Auto-refresh'));
    await tester.pump();
    final paused = api.calls.length;
    await tester.pump(const Duration(seconds: 6));
    expect(api.calls.length, paused);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('missing samples and restricted nodes preserve the broker overview on a phone', (tester) async {
    final api = _Api()
      ..restrictHistory = true
      ..denyNodes = true;
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _pump(tester, api);
    expect(find.byKey(const ValueKey('rabbit-tab-picker')), findsOneWidget);
    expect(find.text('limited'), findsOneWidget);
    expect(find.text('No historical samples available'), findsNWidgets(2));
    final l = AppLocalizations.of(tester.element(find.byType(Scaffold)));
    expect(find.text(l.queuesDenied), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    expect(api.calls.where((c) => c.$1['resource'] == 'nodes'), hasLength(1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
