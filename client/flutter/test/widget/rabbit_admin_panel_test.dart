import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/app/theme.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/queues/queues_screen.dart';
import 'package:consolecrypt/queues/rabbit_admin_panel.dart';
import 'package:consolecrypt/queues/rabbit_management_api.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

typedef _Row = Map<String, dynamic>;

class _Endpoint extends RabbitManagementBridge implements QueueBridge {
  final reads = <_Row>[], writes = <_Row>[];
  bool passwordWasCorrect = false;
  Uint8List? sentBuffer;
  final objects = <_Row>[
    {
      'type': 'users',
      'name': 'example',
      'tags': ['monitoring'],
    },
    {'type': 'permissions', 'vhost': '/', 'user': 'example', 'configure': '^\$', 'write': 'orders', 'read': 'events'},
    {
      'type': 'policies',
      'name': 'delivery',
      'vhost': '/',
      'pattern': 'orders',
      'apply-to': 'queues',
      'priority': 1,
      'definition': {'message-ttl': 5000},
    },
    {
      'type': 'vhosts',
      'name': 'production',
      'description': 'Production',
      'tags': ['ops'],
    },
  ];
  @override
  Future<List<_Row>> inspect(String id, _Row req) async {
    expect(id, 'session');
    expect(req['op'], 'rabbit_list');
    reads.add(req);
    return [
      {'items': objects.where((o) => o['type'] == req['resource']).toList(), 'page_count': 2, 'total_count': 51},
    ];
  }

  @override
  Future<_Row> mutate(String sessionId, _Row request, {Uint8List? password}) async {
    expect(sessionId, 'session');
    if (password != null) {
      sentBuffer = password;
      passwordWasCorrect = utf8.decode(password) == 'unit-test-secret';
    }
    writes.add(request);
    return {};
  }

  @override
  Future<String> connect(_Row config, Uint8List password) => throw UnimplementedError();
  @override
  Future<void> disconnect(String id) => throw UnimplementedError();
}

Future<_Endpoint> _mount(WidgetTester tester, {Size size = const Size(950, 640)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final endpoint = _Endpoint();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [rabbitManagementProvider.overrideWithValue(endpoint)],
      child: MaterialApp(
        theme: AppTheme.dark(),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: RabbitAdminPanel(sessionId: 'session', api: endpoint),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return endpoint;
}

Finder _key(String name) => find.byKey(ValueKey('rabbit-admin-$name'));
Future<void> _tap(WidgetTester t, Finder target) async {
  await t.ensureVisible(target);
  await t.tap(target);
  await t.pumpAndSettle();
}

Future<void> _enter(WidgetTester t, String key, String value) async {
  final field = _key(key);
  await t.ensureVisible(field);
  await t.enterText(field, value);
  await t.pump();
}

void main() {
  testWidgets('a user password goes through a separate field and its buffer is wiped', (t) async {
    final api = await _mount(t, size: const Size(360, 640));
    await _tap(t, _key('new'));
    await _enter(t, 'name', 'new-user');
    await _enter(t, 'tags', 'monitoring');
    await _tap(t, _key('save'));
    expect(api.writes, isEmpty);
    expect(t.widget<TextField>(_key('password')).obscureText, isTrue);
    await _enter(t, 'password', 'unit-test-secret');
    await _tap(t, _key('save'));
    expect(api.writes.single, {'op': 'put_user', 'name': 'new-user', 'tags': 'monitoring', 'create_only': true});
    expect(api.passwordWasCorrect, isTrue);
    expect(api.sentBuffer, everyElement(0));
    expect(t.takeException(), isNull);
  });

  testWidgets('permission, policy and virtual host edits use the selected identity', (t) async {
    final api = await _mount(t);
    await _tap(t, _key('tab-permissions'));
    await _tap(t, find.text('example'));
    expect(t.widget<TextField>(_key('user')).enabled, false);
    await _enter(t, 'read', '^inbox');
    await _tap(t, _key('save'));
    expect(api.writes.last, {
      'op': 'put_permission',
      'vhost': '/',
      'user': 'example',
      'configure': '^\$',
      'write': 'orders',
      'read': '^inbox',
    });
    await _tap(t, _key('tab-policies'));
    await _tap(t, find.text('delivery'));
    await _enter(t, 'definition', 'not json');
    await _tap(t, _key('save'));
    expect(api.writes.length, 1);
    await _enter(t, 'definition', '{"message-ttl":7000}');
    await _tap(t, _key('save'));
    expect(api.writes.last, {
      'op': 'put_policy',
      'vhost': '/',
      'name': 'delivery',
      'definition': {'message-ttl': 7000},
      'priority': 1,
      'pattern': 'orders',
      'apply_to': 'queues',
    });
    await _tap(t, _key('tab-vhosts'));
    await _tap(t, find.text('production'));
    await _enter(t, 'description', 'Updated');
    await _tap(t, _key('save'));
    expect(api.writes.last, {'op': 'put_vhost', 'name': 'production', 'description': 'Updated', 'tags': 'ops'});
  });

  testWidgets('pagination requests the next page, cancellation never deletes, confirmation targets the vhost', (
    t,
  ) async {
    final api = await _mount(t, size: const Size(360, 640));
    await _tap(t, _key('tab-vhosts'));
    await _tap(t, find.byTooltip('Next page'));
    expect(api.reads.last['page'], 2);
    Future<void> chooseDelete() async {
      await _tap(t, _key('actions-0'));
      await _tap(t, find.text('Delete'));
    }

    await chooseDelete();
    await _tap(t, _key('cancel'));
    expect(api.writes, isEmpty);
    await chooseDelete();
    expect(find.textContaining('queues, exchanges and messages'), findsOneWidget);
    await _tap(t, _key('confirm-delete'));
    expect(api.writes.single, {'op': 'delete_vhost', 'name': 'production'});
    expect(api.reads.last['page'], 1);
    expect(t.takeException(), isNull);
  });
}
