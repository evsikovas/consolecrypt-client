import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/db/db_document_view.dart';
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

  List<_Row> _saved(String? raw) {
    try {
      final rows = raw == null ? null : jsonDecode(raw);
      if (rows is! List<Object?>) return [];
      return rows
          .whereType<_Row>()
          .where(
            (r) =>
                _brokers.containsKey(r['kind']) &&
                r['name'] is String &&
                r['host'] is String &&
                r['port'] is int &&
                r['tls'] is bool &&
                r['username'] is String &&
                (r['sasl'] == null || const {'none', 'plain', 'scram256', 'scram512'}.contains(r['sasl'])) &&
                (r['prefix'] == null || r['prefix'] is String) &&
                (r['database'] == null || r['database'] is int),
          )
          .toList();
    } on FormatException {
      return [];
    }
  }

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
    final row = await _dialog<_Row>((_) => _ConnectionForm(original: original, saved: saved));
    if (row == null || !mounted) return;
    await _store(row, original: original);
  }

  Future<void> _forget(_Row row) async {
    final confirmed = await _dialog<bool>(
      (ctx) => GlassDialog(
        title: ctx.l10n.queuesForget,
        content: Text(row['name'] as String),
        secondaryActions: [GlassButton(label: ctx.l10n.commonCancel, onPressed: () => closeDialog(ctx, false))],
        primaryAction: GlassButton.destructive(label: ctx.l10n.commonDelete, onPressed: () => closeDialog(ctx, true)),
      ),
    );
    if (confirmed == true && mounted) await _store(null, original: row);
  }

  Future<void> _store(_Row? row, {_Row? original}) async {
    final service = ref.read(settingsServiceProvider);
    final settings = service.currentLocal;
    final saved = _saved(settings.queueConnections[widget.scope]);
    final index = original == null ? -1 : saved.indexWhere((c) => c['name'] == original['name']);
    if (row != null && saved.asMap().entries.any((e) => e.key != index && e.value['name'] == row['name'])) {
      showSnack(context, context.l10n.errorReasonAlreadyExists(row['name'] as String), error: true);
      return;
    }
    if (row == null) {
      if (index < 0) return;
      saved.removeAt(index);
    } else if (index >= 0) {
      saved[index] = row;
    } else {
      if (saved.length >= 64) {
        showSnack(context, context.l10n.queuesLimit, error: true);
        return;
      }
      saved.add(row);
    }
    try {
      await service.updateLocal(
        settings.copyWith(queueConnections: {...settings.queueConnections, widget.scope: jsonEncode(saved)}),
      );
    } catch (e) {
      if (mounted) showSnack(context, context.l10n.dbFailed, error: true);
    }
  }

  Future<void> _connectSaved(_Row row) async {
    if (opening != null) return;
    for (final entry in tabs.entries) {
      if (mapEquals(entry.value, row)) {
        setState(() => session = entry.key);
        return;
      }
    }
    setState(() => opening = row['name'] as String);
    Uint8List? secret;
    try {
      final kafka = row['kind'] == 'kafka' || row['kind'] == 'redpanda';
      secret = kafka && (row['sasl'] ?? 'none') == 'none'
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
    final wire = {...row}..remove('name');
    final id = await api.connect({'scope': widget.scope, 'broker': wire}, password);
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
    final settings = ref.watch(localSettingsProvider);
    final manager = settings.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, _) => Center(child: Text(l.dbFailed)),
      data: (settings) {
        final saved = _saved(settings.queueConnections[widget.scope]);
        return _SavedQueues(
          saved: saved,
          connected: (row) => tabs.values.any((config) => mapEquals(config, row)),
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

    final ids = tabs.keys.toList();
    return Column(
      children: [
        if (ids.isNotEmpty)
          Material(
            color: Colors.transparent,
            child: LayoutBuilder(
              builder: (context, bounds) => Row(
                children: [
                  if (bounds.maxWidth < 600)
                    IconButton(
                      key: const ValueKey('queue-manager'),
                      tooltip: l.queuesSaved,
                      icon: const Icon(Icons.folder_open_outlined, size: 18),
                      onPressed: () => setState(() => session = null),
                    )
                  else
                    Tooltip(
                      message: l.queuesSaved,
                      child: TextButton.icon(
                        key: const ValueKey('queue-manager'),
                        icon: const Icon(Icons.folder_open_outlined, size: 18),
                        label: Text(l.queuesSaved),
                        onPressed: () => setState(() => session = null),
                      ),
                    ),
                  const SizedBox(height: 32, child: VerticalDivider(width: 1)),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final id in ids)
                            _SessionTab(
                              key: ValueKey('queue-tab-$id'),
                              name: tabs[id]!['name'] as String,
                              kind: tabs[id]!['kind'] as String,
                              selected: session == id,
                              onSelect: () => setState(() => session = id),
                              onClose: () => _close(id),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (ids.isNotEmpty) const Divider(height: 1),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Visibility(visible: session == null, maintainState: true, child: manager),
              for (final id in ids)
                Visibility(
                  key: ValueKey(id),
                  visible: session == id,
                  maintainState: true,
                  child: _QueueSession(id: id, config: tabs[id]!, api: api),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
