import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/util/formatting.dart';
import 'package:consolecrypt/core/widgets/native_drag_drop.dart';
import 'package:consolecrypt/src/rust/api/error.dart';
import 'package:consolecrypt/src/rust/api/remote_files.dart' as native;
import 'package:file_selector/file_selector.dart' as fs;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

part 'storage_connection_form.dart';
part 'storage_browser.dart';

typedef _Json = Map<String, dynamic>;

class RemoteFileBridge {
  const RemoteFileBridge();
  Future<String> connect(Map<String, dynamic> config, Uint8List secret) =>
      native.remoteFilesConnect(configJson: jsonEncode(config), password: secret);
  Future<dynamic> execute(String session, Map<String, dynamic> request) async =>
      jsonDecode(await native.remoteFilesExecute(sessionId: session, requestJson: jsonEncode(request)));
  Future<void> disconnect(String session) => native.remoteFilesDisconnect(sessionId: session);
}

final remoteFileBridgeProvider = Provider<RemoteFileBridge>((_) => const RemoteFileBridge());

String _error(AppLocalizations l, Object error) {
  final rule = error is BridgeError ? error.details['rule'] : null;
  return switch (rule) {
    'invalid' => l.queuesInvalid,
    'exists' => l.remoteFilesExists,
    'denied' => l.queuesDenied,
    'network' => l.remoteFilesNetwork,
    'timeout' => l.remoteFilesTimeout,
    'local' => l.remoteFilesLocal,
    'missing' => l.remoteFilesMissing,
    'preview' => l.remoteFilesPreviewLimit,
    'large' => l.remoteFilesLarge,
    'not_empty' => l.remoteFilesNotEmpty,
    _ => l.remoteFilesFailed,
  };
}

class RemoteFilesScreen extends ConsumerWidget {
  const RemoteFilesScreen({super.key});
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
  const _Workspace({required super.key, required this.scope});
  final String scope;
  @override
  ConsumerState<_Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends ConsumerState<_Workspace> {
  late final api = ref.read(remoteFileBridgeProvider);
  String? session;
  String name = '';
  _Json firstPage = {};

  List<_Json> _saved(String? raw) {
    try {
      final rows = raw == null ? null : jsonDecode(raw);
      if (rows is! List) return [];
      return rows
          .whereType<_Json>()
          .where((r) => r['name'] is String && const {'s3', 'rustfs', 'minio', 'ceph', 'nfs'}.contains(r['kind']))
          .toList();
    } on FormatException {
      return [];
    }
  }

  Future<void> _remember(_Json row, {bool forget = false}) async {
    final service = ref.read(settingsServiceProvider);
    final settings = service.currentLocal;
    final saved = _saved(settings.remoteFileConnections[widget.scope])..removeWhere((r) => r['name'] == row['name']);
    if (!forget) saved.insert(0, row);
    await service.updateLocal(
      settings.copyWith(
        remoteFileConnections: {...settings.remoteFileConnections, widget.scope: jsonEncode(saved.take(64).toList())},
      ),
    );
  }

  Future<void> _drop(String id) async {
    try {
      await api.disconnect(id);
    } catch (_) {
      /* A vault lock also drops the session. */
    }
  }

  Future<void> _open(_Json row, Uint8List secret) async {
    final wire = {...row}..remove('name');
    final id = await api.connect({'scope': widget.scope, 'connection': wire}, secret);
    try {
      if (!mounted) return;
      final page = await api.execute(id, {'op': 'list', 'path': ''}) as _Json;
      if (!mounted) return;
      await _remember(row);
      if (!mounted) return;
      setState(() {
        session = id;
        firstPage = page;
        name = row['name'] as String;
      });
    } finally {
      if (session != id) await _drop(id);
    }
  }

  @override
  void dispose() {
    if (session case final String id) unawaited(_drop(id));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (session case final String id) {
      return _Browser(
        key: ValueKey(id),
        name: name,
        session: id,
        api: api,
        firstPage: firstPage,
        onClose: () {
          setState(() {
            session = null;
            firstPage = {};
          });
          unawaited(_drop(id));
        },
      );
    }
    final saved = _saved(ref.watch(localSettingsProvider).value?.remoteFileConnections[widget.scope]);
    return _ConnectionForm(saved: saved, onOpen: _open, onForget: (r) => _remember(r, forget: true));
  }
}
