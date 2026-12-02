import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/app/app.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/app/theme.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/widgets/connection_picker.dart';
import 'package:consolecrypt/queues/queues_screen.dart';
import 'package:consolecrypt/queues/rabbit_admin_panel.dart';
import 'package:consolecrypt/queues/rabbit_management_api.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/automation_ui_proof.dart';
import '../helpers/test_app.dart' show pumpApp, settle, tapKey, testBackend;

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
    if (req['op'] == 'list') return [];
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
  Future<String> connect(_Row config, Uint8List password) async => 'session';
  @override
  Future<void> disconnect(String id) async {}
}

Future<_Endpoint> _mount(
  WidgetTester tester, {
  Size size = const Size(950, 640),
  ValueNotifier<bool>? connected,
}) async {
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
          body: connected == null
              ? RabbitAdminPanel(sessionId: 'session', api: endpoint)
              : ValueListenableBuilder<bool>(
                  valueListenable: connected,
                  builder: (_, value, _) =>
                      value ? RabbitAdminPanel(sessionId: 'session', api: endpoint) : const SizedBox.shrink(),
                ),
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
  testWidgets('a user opens over the list in the connected RabbitMQ workspace', (t) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final settings = backend.services.settings;
    await settings.updateLocal(settings.currentLocal.copyWith(themeMode: AppThemeMode.dark, uiAccentColor: 0xff9b78ed));
    for (final request in backend.devices.currentSnapshot.pendingRequests) {
      await backend.devices.reject(request.requestId);
    }
    await loadAutomationProofFonts(t);
    final endpoint = _Endpoint();
    endpoint.objects.removeWhere((r) => r['type'] == 'users');
    endpoint.objects.addAll([
      for (final (name, tag) in [
        ('audit-reader', 'monitoring'),
        ('console-admin', 'administrator'),
        ('mail-dispatcher', 'management'),
        ('queue-monitor', 'monitoring'),
      ])
        {
          'type': 'users',
          'name': name,
          'tags': [tag],
        },
    ]);
    await pumpApp(
      t,
      backend,
      locale: AppLocale.ru,
      size: const Size(1440, 900),
      captureBoundary: true,
      overrides: [
        queueBridgeProvider.overrideWithValue(endpoint),
        rabbitManagementProvider.overrideWithValue(endpoint),
      ],
    );
    final container = ProviderScope.containerOf(t.element(find.byType(ConsoleCryptApp)));
    final profile = container.read(activeProfileProvider)!.id.value;
    final vault = container.read(vaultStatusProvider).value!.vaultId!.value;
    final dummy = SecretText('test-only');
    try {
      await backend.services.inventory.saveQueueCredential(
        scope: '$profile/$vault',
        name: 'RabbitMQ · Sandbox',
        password: dummy,
        broker: {'kind': 'rabbitmq', 'host': 'mq.lab.test', 'port': 15671, 'tls': true, 'username': 'console-admin'},
      );
    } finally {
      dummy.wipe();
    }
    container.read(routerProvider).go(AppRoutes.queues);
    await settle(t);
    final saved = find.byWidgetPredicate((w) => w is SavedConnectionRow && w.name == 'RabbitMQ · Sandbox');
    await t.ensureVisible(saved);
    await t.tap(saved);
    await settle(t);
    await tapKey(t, 'rabbit-page-admin');
    await t.tap(find.text('mail-dispatcher'));
    await settle(t);
    expect(_key('user-dialog'), findsOneWidget);
    expect(_key('new').hitTestable(), findsNothing);
    expect(t.widget<TextField>(_key('name')).controller!.text, 'mail-dispatcher');
    await captureAutomationWorkspace(t, 'rabbit-user-dialog-96033');
  });

  testWidgets('a user password goes through a separate field and its buffer is wiped', (t) async {
    final api = await _mount(t, size: const Size(360, 640));
    final createRect = t.getRect(_key('new'));
    expect(createRect.top - t.getRect(_key('tab-users')).bottom, greaterThanOrEqualTo(12));
    expect(t.getRect(_key('divider')).top - createRect.bottom, greaterThanOrEqualTo(12));
    await _tap(t, _key('new'));
    expect(_key('user-dialog'), findsOneWidget);
    expect(find.text('example').hitTestable(), findsNothing);
    t.view.viewInsets = const FakeViewPadding(bottom: 220);
    await t.pumpAndSettle();
    expect(t.getRect(_key('save')).bottom, lessThan(640 - 220));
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
    expect(_key('user-dialog'), findsNothing);
    expect(find.text('example').hitTestable(), findsOneWidget);
    expect(api.reads.length, 2);
    expect(t.takeException(), isNull);
  });

  testWidgets('the user row opens a centered editor over the list, cancel and save restore the list', (t) async {
    final api = await _mount(t);
    await _tap(t, find.text('example'));
    final dialog = t.getRect(_key('user-dialog'));
    expect(dialog.width, 480);
    expect(dialog.center.dx, closeTo(475, 1));
    expect(dialog.center.dy, closeTo(320, 1));
    expect(_key('new'), findsOneWidget);
    expect(_key('new').hitTestable(), findsNothing);
    expect(t.widget<TextField>(_key('name')).enabled, false);
    expect(t.widget<TextField>(_key('tags')).controller!.text, 'monitoring');
    await _enter(t, 'password', 'cancelled');
    final cancelledPassword = t.widget<TextField>(_key('password')).controller!;
    await _tap(t, _key('cancel'));
    expect(cancelledPassword.text, isEmpty);
    expect(api.writes, isEmpty);
    expect(api.reads.length, 1);
    expect(find.text('example').hitTestable(), findsOneWidget);
    await _tap(t, _key('actions-0'));
    await _tap(t, find.text('Edit'));
    await _enter(t, 'tags', 'management');
    await _enter(t, 'password', 'unit-test-secret');
    await _tap(t, _key('save'));
    expect(api.writes.single, {'op': 'put_user', 'name': 'example', 'tags': 'management'});
    expect(api.sentBuffer, everyElement(0));
    expect(api.reads.length, 2);
    expect(find.text('example').hitTestable(), findsOneWidget);
  });

  testWidgets('the user form scrolls its actions above the landscape keyboard', (t) async {
    final api = await _mount(t, size: const Size(720, 360));
    await _tap(t, _key('new'));
    t.view.viewInsets = const FakeViewPadding(bottom: 215);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await _tap(t, _key('cancel'));
    expect(_key('user-dialog'), findsNothing);
    expect(api.writes, isEmpty);
  });

  testWidgets('closing the broker session discards the open password editor', (t) async {
    final connected = ValueNotifier(true);
    addTearDown(connected.dispose);
    final api = await _mount(t, connected: connected);
    await _tap(t, find.text('example'));
    await _enter(t, 'password', 'unsaved');
    final password = t.widget<TextField>(_key('password')).controller!;
    connected.value = false;
    await t.pumpAndSettle();
    expect(_key('user-dialog'), findsNothing);
    expect(password.text, isEmpty);
    expect(api.writes, isEmpty);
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
