import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/src/rust/api/error.dart';
import 'package:consolecrypt/src/rust/api/queues.dart' as native;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

part 'queue_connection.dart';
part 'queue_detail.dart';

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
  _Row? selected;
  _Row? config;
  String search = '';
  int revision = 0;
  Future<List<_Row>>? resources;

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

  Future<void> _save(_Row row, {bool remove = false}) async {
    final service = ref.read(settingsServiceProvider);
    final settings = service.currentLocal;
    final saved = _saved(settings.queueConnections[widget.scope])..removeWhere((c) => c['name'] == row['name']);
    if (!remove) saved.insert(0, row);
    await service.updateLocal(
      settings.copyWith(
        queueConnections: {...settings.queueConnections, widget.scope: jsonEncode(saved.take(64).toList())},
      ),
    );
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
      config = row;
      resources = api.inspect(id, {'op': 'list'});
      search = '';
      selected = null;
      revision++;
    });
    try {
      await _save(row);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(_error(context.l10n, e))));
    }
  }

  Future<void> _drop(String id) async {
    try {
      await api.disconnect(id);
    } catch (_) {
      /* Vault lock also closes native sessions. */
    }
  }

  void _close() {
    final id = session;
    setState(() {
      session = null;
      config = null;
      resources = null;
      selected = null;
    });
    if (id != null) unawaited(_drop(id));
  }

  @override
  void dispose() {
    if (session case final String id) unawaited(_drop(id));
    super.dispose();
  }

  void _refresh() => setState(() {
    resources = api.inspect(session!, {'op': 'list'});
    selected = null;
    revision++;
  });
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    if (session == null) {
      final saved = _saved(ref.watch(localSettingsProvider).value?.queueConnections[widget.scope]);
      return _ConnectionForm(saved: saved, onOpen: _open, onForget: (r) => _save(r, remove: true));
    }
    final kind = config!['kind'] as String;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 840;
        final list = Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
              child: TextField(
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  labelText: l.commonSearch,
                  isDense: true,
                ),
                onChanged: (v) => setState(() => search = v.toLowerCase()),
              ),
            ),
            Expanded(
              child: FutureBuilder<List<_Row>>(
                future: resources,
                builder: (context, snap) {
                  if (snap.connectionState != ConnectionState.done) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snap.hasError) {
                    return Center(
                      child: TextButton.icon(
                        onPressed: _refresh,
                        icon: const Icon(Icons.refresh),
                        label: Text(_error(l, snap.error)),
                      ),
                    );
                  }
                  final rows = snap.requireData
                      .where((r) => '${r['name']} ${r['vhost'] ?? ''}'.toLowerCase().contains(search))
                      .toList();
                  if (rows.isEmpty) return Center(child: Text(l.queuesEmpty));
                  return ListView.builder(
                    itemCount: rows.length,
                    itemBuilder: (context, i) {
                      final r = rows[i];
                      return ListTile(
                        dense: true,
                        selected: identical(selected, r),
                        leading: const Icon(Icons.layers_outlined),
                        title: Text('${r['name']}', overflow: TextOverflow.ellipsis),
                        subtitle: r['vhost'] == null
                            ? null
                            : Text(
                                "${r['vhost']}  ·  ${l.queuesReady} ${r['ready'] ?? '—'}  ·  ${l.queuesUnacked} ${r['unacked'] ?? '—'}",
                                maxLines: 2,
                              ),
                        onTap: () => setState(() => selected = r),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        );
        final detail = selected == null
            ? Center(child: Text(l.queuesSelect))
            : _QueueDetail(
                key: ValueKey((session, revision, selected!['vhost'], selected!['name'])),
                api: api,
                id: session!,
                kind: kind,
                row: selected!,
              );
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  if (!wide && selected != null)
                    IconButton(
                      tooltip: l.commonBack,
                      onPressed: () => setState(() => selected = null),
                      icon: const Icon(Icons.arrow_back),
                    ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          config!['name'] as String,
                          style: Theme.of(context).textTheme.titleMedium,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          "${_brokers[kind]}  ·  ${config!['host']}:${config!['port']}",
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  IconButton(onPressed: _refresh, tooltip: l.dbRefresh, icon: const Icon(Icons.refresh)),
                  IconButton(onPressed: _close, tooltip: l.dbDisconnect, icon: const Icon(Icons.link_off)),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: wide
                  ? Row(
                      children: [
                        Expanded(flex: 2, child: list),
                        const VerticalDivider(width: 1),
                        Expanded(flex: 3, child: detail),
                      ],
                    )
                  : selected == null
                  ? list
                  : detail,
            ),
          ],
        );
      },
    );
  }
}
