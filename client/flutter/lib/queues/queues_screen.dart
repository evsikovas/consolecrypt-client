import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/ids.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/util/formatting.dart' show formatBytes;
import 'package:consolecrypt/core/widgets/connection_picker.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/db/db_document_view.dart';
import 'package:consolecrypt/queues/queue_migration.dart';
import 'package:consolecrypt/queues/rabbit_admin_panel.dart';
import 'package:consolecrypt/queues/rabbit_management_api.dart';
import 'package:consolecrypt/src/rust/api/error.dart';
import 'package:consolecrypt/src/rust/api/queues.dart' as native;
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

part 'queue_connection.dart';
part 'queue_detail.dart';
part 'saved_queues.dart';
part 'queue_session.dart';
part 'queue_inspector.dart';
part 'rabbit_overview_panel.dart';
part 'rabbit_overview_metrics.dart';
part 'rabbit_topology.dart';
part 'rabbit_topology_form.dart';

typedef _Row = Map<String, dynamic>;
const _brokers = {'kafka': 'Kafka', 'redpanda': 'Redpanda', 'rabbitmq': 'RabbitMQ', 'bullmq': 'BullMQ'};

abstract interface class QueueBridge {
  Future<String> connect(Map<String, dynamic> config, Uint8List password);
  Future<List<Map<String, dynamic>>> inspect(String id, Map<String, dynamic> request);
  Future<void> disconnect(String id);
}

class _NativeQueues implements QueueBridge {
  @override
  Future<String> connect(_Row config, Uint8List password) =>
      native.queueConnect(configJson: jsonEncode(config), password: password);
  @override
  Future<List<_Row>> inspect(String id, _Row req) async =>
      (jsonDecode(await native.queueInspect(sessionId: id, requestJson: jsonEncode(req))) as List).cast<_Row>();
  @override
  Future<void> disconnect(String id) => native.queueDisconnect(sessionId: id);
}

final queueBridgeProvider = Provider<QueueBridge>((_) => _NativeQueues());

String _error(AppLocalizations l, Object? error) {
  final rule = error is BridgeError ? error.details['rule'] : null;
  return switch (rule) {
    'invalid' => l.queuesInvalid,
    'not_found' => l.rabbitAdminNotFound,
    'network' => l.queuesNetwork,
    'timeout' => l.queuesTimeout,
    'authentication' || 'forbidden' => l.queuesDenied,
    'limit' => l.queuesLimit,
    _ => l.queuesProtocol,
  };
}

class QueuesScreen extends ConsumerWidget {
  const QueuesScreen({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profile = ref.watch(activeProfileProvider.select((p) => p?.id.value));
    final vault = ref.watch(
      vaultStatusProvider.select((s) => s.value?.isUnlocked == true ? s.value?.vaultId?.value : null),
    );
    if (profile == null || vault == null) return const SizedBox.shrink();
    final scope = '$profile/$vault';
    return _Workspace(key: ValueKey(scope), scope: scope);
  }
}

class _Workspace extends ConsumerStatefulWidget {
  const _Workspace({super.key, required this.scope});
  final String scope;
  @override
  ConsumerState<_Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends ConsumerState<_Workspace> {
  late final api = ref.read(queueBridgeProvider);
  String? session;
  final tabs = <String, _Row>{};
  String? opening;
  String filter = '';
  ModalRoute<dynamic>? ownedDialog;

  Future<T?> _dialog<T>(WidgetBuilder builder) async {
    try {
      return await showAppDialog<T>(
        context,
        secure: true,
        builder: (context) {
          ownedDialog = ModalRoute.of(context);
          return builder(context);
        },
      );
    } finally {
      ownedDialog = null;
    }
  }

  Future<void> _edit(List<_Row> saved, [_Row? original]) async {
    final draft = await _dialog<_QueueDraft>((_) => _ConnectionForm(original: original, saved: saved));
    if (draft == null) return;
    try {
      if (!mounted) return;
      await ref
          .read(inventoryServiceProvider)
          .saveQueueCredential(
            scope: widget.scope,
            name: draft.row['name'] as String,
            broker: _endpoint(draft.row),
            id: original == null ? null : ObjectId(original['id'] as String),
            password: draft.password,
          );
    } catch (e) {
      if (mounted) showSnack(context, context.l10n.queueSaveFailed, error: true);
    } finally {
      draft.password?.wipe();
    }
  }

  _Row _endpoint(_Row row) => {...row}
    ..remove('name')
    ..remove('id')
    ..remove('hasPassword');

  Future<void> _forget(_Row row) async {
    final confirmed = await _dialog<bool>(
      (ctx) => GlassDialog(
        title: ctx.l10n.commonDeleteConnection,
        content: Text(row['name'] as String),
        secondaryActions: [GlassButton(label: ctx.l10n.commonCancel, onPressed: () => closeDialog(ctx, false))],
        primaryAction: GlassButton.destructive(label: ctx.l10n.commonDelete, onPressed: () => closeDialog(ctx, true)),
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(inventoryServiceProvider).deleteCredential(ObjectId(row['id'] as String));
    } catch (e) {
      if (mounted) showSnack(context, context.l10n.queueSaveFailed, error: true);
    }
  }

  Future<void> _connectSaved(_Row row) async {
    if (opening != null) return;
    for (final entry in tabs.entries) {
      if (entry.value['id'] == row['id'] && mapEquals(_endpoint(entry.value), _endpoint(row))) {
        setState(() => session = entry.key);
        return;
      }
    }
    setState(() => opening = row['id'] as String);
    Uint8List? secret;
    try {
      final kafka = row['kind'] == 'kafka' || row['kind'] == 'redpanda';
      secret = row['hasPassword'] == true || (kafka && (row['sasl'] ?? 'none') == 'none')
          ? Uint8List(0)
          : await _dialog<Uint8List>((_) => _QueuePassword(row: row));
      if (!mounted || secret == null) return;
      await _open(row, secret);
    } catch (e) {
      if (mounted) showSnack(context, _error(context.l10n, e), error: true);
    } finally {
      if (secret != null) secret.fillRange(0, secret.length, 0);
      if (mounted) setState(() => opening = null);
    }
  }

  Future<void> _open(_Row row, Uint8List password) async {
    final wire = _endpoint(row);
    final id = await api.connect({'scope': widget.scope, 'broker': wire, 'credential_id': row['id']}, password);
    if (!mounted) {
      await _drop(id);
      return;
    }
    setState(() {
      session = id;
      tabs[id] = row;
    });
  }

  Future<void> _drop(String id) async {
    try {
      await api.disconnect(id);
    } catch (_) {
      /* Vault lock also closes native sessions. */
    }
  }

  void _close(String id) {
    final ids = tabs.keys.toList();
    final index = ids.indexOf(id);
    if (index < 0) return;
    setState(() {
      tabs.remove(id);
      if (session == id) session = tabs.isEmpty ? null : tabs.keys.elementAt(index.clamp(0, tabs.length - 1));
    });
    unawaited(_drop(id));
  }

  @override
  void dispose() {
    final route = ownedDialog;
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }
    for (final id in tabs.keys) {
      unawaited(_drop(id));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final migration = ref.watch(queueMigrationProvider);
    final connections = ref
        .watch(credentialsProvider)
        .when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => Center(child: Text(l.queuesProtocol)),
          data: (credentials) {
            final portable = credentials.where((c) => c.queue != null).toList()
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
            final saved = <_Row>[
              for (final c in portable)
                {...c.queue!, 'name': c.name, 'id': c.id.value, 'hasPassword': c.secretId != null},
            ];
            return _SavedQueues(
              saved: saved,
              connected: (row) => tabs.values.any(
                (config) => config['id'] == row['id'] && mapEquals(_endpoint(config), _endpoint(row)),
              ),
              opening: opening,
              filter: filter,
              onFilter: (s) => setState(() => filter = s.toLowerCase()),
              onNew: () => _edit(saved),
              onEdit: (row) => _edit(saved, row),
              onForget: _forget,
              onOpen: _connectSaved,
            );
          },
        );

    final manager = Column(
      children: [
        if (migration.hasError)
          Row(
            children: [
              Expanded(child: Text(l.queueMigrationFailed)),
              IconButton(
                tooltip: l.dbRefresh,
                icon: const Icon(Icons.refresh),
                onPressed: () => ref.invalidate(queueMigrationProvider),
              ),
            ],
          ),
        Expanded(child: connections),
      ],
    );
    final ids = tabs.keys.toList();
    final tabStrip = GlassTabStrip(
      tabs: [
        for (final id in ids)
          GlassTab(
            key: ValueKey('queue-tab-$id'),
            title: tabs[id]!['name'] as String,
            state: GlassTabState.connected,
            tooltip: _brokers[tabs[id]!['kind']],
          ),
      ],
      activeIndex: session == null ? null : ids.indexOf(session!),
      onSelect: (index) => setState(() => session = ids[index]),
      onClose: (index) => _close(ids[index]),
      onAdd: session == null ? null : () => setState(() => session = null),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        Visibility(
          visible: session == null,
          maintainState: true,
          child: Column(
            children: [
              if (ids.isNotEmpty && session == null)
                Padding(padding: const EdgeInsets.fromLTRB(12, 8, 12, 0), child: tabStrip),
              Expanded(child: manager),
            ],
          ),
        ),
        for (final id in ids)
          Visibility(
            key: ValueKey(id),
            visible: session == id,
            maintainState: true,
            child: _QueueSession(
              id: id,
              active: session == id,
              config: tabs[id]!,
              api: api,
              tabStrip: session == id ? tabStrip : const SizedBox.shrink(),
              onBack: () => setState(() => session = null),
            ),
          ),
      ],
    );
  }
}
