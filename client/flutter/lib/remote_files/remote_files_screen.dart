import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart' show CollectionView;
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/util/formatting.dart';
import 'package:consolecrypt/core/widgets/connection_picker.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/core/widgets/native_drag_drop.dart';
import 'package:consolecrypt/core/widgets/view_mode_toggle.dart';
import 'package:consolecrypt/src/rust/api/error.dart';
import 'package:consolecrypt/src/rust/api/remote_files.dart' as native;
import 'package:file_selector/file_selector.dart' as fs;
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

part 'storage_browser.dart';
part 'storage_connection_form.dart';

typedef _Json = Map<String, dynamic>;

class RemoteFileBridge {
  const RemoteFileBridge();
  Future<String> sealAccessKey(Map<String, dynamic> config, Uint8List secret) =>
      native.remoteFilesSealAccessKey(configJson: jsonEncode(config), password: secret);
  Future<String> connect(Map<String, dynamic> config, Uint8List secret) =>
      native.remoteFilesConnect(configJson: jsonEncode(config), password: secret);
  Future<dynamic> execute(String session, Map<String, dynamic> request) async =>
      jsonDecode(await native.remoteFilesExecute(sessionId: session, requestJson: jsonEncode(request)));
  Future<void> disconnect(String session) => native.remoteFilesDisconnect(sessionId: session);
}

final remoteFileBridgeProvider = Provider<RemoteFileBridge>((_) => const RemoteFileBridge());

String _error(AppLocalizations l, Object error, {bool nfs = false}) {
  final rule = error is BridgeError ? error.details['rule'] : null;
  return switch (rule) {
    'invalid' => l.queuesInvalid,
    'exists' => l.remoteFilesExists,
    'denied' => nfs ? l.remoteFilesNfsDenied : l.queuesDenied,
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
  String name = '', filter = '', kind = '';
  String? opening;
  ModalRoute<dynamic>? ownedDialog;
  Future<T?> dialog<T>(WidgetBuilder builder) async {
    try {
      return await showAppDialog<T>(
        context,
        secure: true,
        builder: (ctx) {
          ownedDialog = ModalRoute.of(ctx);
          return builder(ctx);
        },
      );
    } finally {
      ownedDialog = null;
    }
  }

  _Json firstPage = {};

  List<_Json> _saved(String? raw) {
    try {
      final rows = raw == null ? null : jsonDecode(raw);
      if (rows is! List) return [];
      return rows.whereType<_Json>().where((r) => r['name'] is String && _kinds.containsKey(r['kind'])).toList();
    } on FormatException {
      return [];
    }
  }

  Future<void> _store(_Json? row, _Json? original) async {
    final service = ref.read(settingsServiceProvider), settings = service.currentLocal;
    final saved = _saved(settings.remoteFileConnections[widget.scope]);
    final index = original == null ? -1 : saved.indexWhere((r) => r['name'] == original['name']);
    if (original != null && (index < 0 || !mapEquals(saved[index], original))) return;
    if (row == null) {
      if (index < 0) return;
      saved.removeAt(index);
    } else {
      if (saved.asMap().entries.any((e) => e.key != index && e.value['name'] == row['name'])) {
        showSnack(context, context.l10n.errorReasonAlreadyExists(row['name'] as String), error: true);
        return;
      }
      if (index >= 0) {
        saved[index] = row;
      } else {
        if (saved.length >= 64) {
          showSnack(context, context.l10n.queuesLimit, error: true);
          return;
        }
        saved.add(row);
      }
    }
    try {
      await service.updateLocal(
        settings.copyWith(remoteFileConnections: {...settings.remoteFileConnections, widget.scope: jsonEncode(saved)}),
      );
    } catch (e) {
      if (mounted) showSnack(context, _error(context.l10n, e), error: true);
    }
  }

  Map<String, dynamic> _config(_Json row) => {
    'scope': widget.scope,
    'connection': {...row}
      ..remove('name')
      ..remove('sealed_access_key'),
  };

  Future<String> _seal(_Json row, Uint8List secret) => api.sealAccessKey(_config(row), secret);

  Future<void> _edit(List<_Json> saved, [_Json? original]) async {
    final row = await dialog<_Json>((_) => _ConnectionForm(original: original, saved: saved, seal: _seal));
    if (mounted && row != null) await _store(row, original);
  }

  Future<void> _forget(_Json row) async {
    final yes = await dialog<bool>(
      (ctx) => GlassDialog(
        title: ctx.l10n.queuesForget,
        content: Text(row['name'] as String),
        secondaryActions: [GlassButton(label: ctx.l10n.commonCancel, onPressed: () => closeDialog(ctx, false))],
        primaryAction: GlassButton.destructive(label: ctx.l10n.commonDelete, onPressed: () => closeDialog(ctx, true)),
      ),
    );
    if (yes == true && mounted) await _store(null, row);
  }

  Future<void> _connect(_Json row) async {
    if (opening != null) return;
    setState(() => opening = row['name'] as String);
    Uint8List? secret;
    try {
      var remember = false;
      if (row['kind'] == 'nfs' || row['sealed_access_key'] is String) {
        secret = Uint8List(0);
      } else {
        final entered = await dialog<_EnteredSecret>((ctx) => _StorageSecret(row: row));
        if (entered == null) return;
        secret = entered.bytes;
        remember = entered.remember;
      }
      if (!mounted) return;
      await _open(row, secret);
      if (mounted && remember && session != null) {
        final sealed = await _seal(row, secret);
        if (mounted) await _store({...row, 'sealed_access_key': sealed}, row);
      }
    } catch (e) {
      if (mounted) showSnack(context, _error(context.l10n, e, nfs: row['kind'] == 'nfs'), error: true);
    } finally {
      secret?.fillRange(0, secret.length, 0);
      if (mounted) setState(() => opening = null);
    }
  }

  Future<void> _drop(String id) async {
    try {
      await api.disconnect(id);
    } catch (_) {
      /* A vault lock also drops the session. */
    }
  }

  Future<void> _open(_Json row, Uint8List secret) async {
    final config = _config(row);
    if (row['sealed_access_key'] case final String key) config['sealed_access_key'] = key;
    final id = await api.connect(config, secret);
    try {
      if (!mounted) return;
      final page = await api.execute(id, {'op': 'list', 'path': ''}) as _Json;
      if (!mounted) return;

      setState(() {
        session = id;
        firstPage = page;
        name = row['name'] as String;
        kind = row['kind'] as String;
      });
    } finally {
      if (session != id) await _drop(id);
    }
  }

  @override
  void dispose() {
    final route = ownedDialog;
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }
    if (session case final String id) unawaited(_drop(id));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (session case final String id) {
      return _Browser(
        key: ValueKey(id),
        name: name,
        nfs: kind == 'nfs',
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
    final l = context.l10n;
    return ref
        .watch(localSettingsProvider)
        .when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => Center(child: Text(l.remoteFilesFailed)),
          data: (settings) {
            final saved = _saved(settings.remoteFileConnections[widget.scope]);
            final rows = saved
                .where((r) => "${r['name']} ${_kinds[r['kind']]} ${_location(r)}".toLowerCase().contains(filter))
                .toList();
            return ConnectionPicker(
              section: 'storage',
              title: l.remoteFilesTitle,
              onNew: opening == null ? () => _edit(saved) : null,
              onSearch: (s) => setState(() => filter = s.trim().toLowerCase()),
              count: rows.length,
              empty: saved.isEmpty ? l.externalVaultNoConnections : l.wslcNoMatches,
              itemBuilder: (context, i, compact) {
                final row = rows[i], name = row['name'] as String;
                return SavedConnectionRow(
                  key: ValueKey('storage-row-$name'),
                  name: name,
                  detail: "${_kinds[row['kind']]} · ${_location(row)}",
                  icon: row['kind'] == 'nfs' || row['kind'] == 'smb'
                      ? Icons.folder_shared_outlined
                      : Icons.cloud_outlined,
                  compact: compact,
                  busy: opening == name,
                  onOpen: opening == null ? () => _connect(row) : null,
                  menu: PopupMenuButton<String>(
                    enabled: opening == null,
                    icon: const Icon(Icons.more_horiz),
                    onSelected: (s) => s == 'edit' ? _edit(saved, row) : _forget(row),
                    itemBuilder: (_) => [
                      PopupMenuItem(value: 'edit', child: Text(l.commonEdit)),
                      PopupMenuItem(value: 'forget', child: Text(l.queuesForget)),
                    ],
                  ),
                );
              },
            );
          },
        );
  }
}

String _location(_Json r) => switch (r['kind']) {
  'nfs' => "${r['host']}:${r['export']}",
  'smb' => "//${r['host']}/${r['share']}",
  _ => "${r['endpoint']}/${r['bucket']}",
};

class _StorageSecret extends StatefulWidget {
  const _StorageSecret({required this.row});
  final _Json row;
  @override
  State<_StorageSecret> createState() => _StorageSecretState();
}

typedef _EnteredSecret = ({Uint8List bytes, bool remember});

class _StorageSecretState extends State<_StorageSecret> {
  final password = TextEditingController();
  bool remember = true;
  @override
  void dispose() {
    password.dispose();
    super.dispose();
  }

  void submit() {
    if (password.text.isNotEmpty) {
      closeDialog<_EnteredSecret>(context, (
        bytes: Uint8List.fromList(utf8.encode(password.text)),
        remember: remember && widget.row['kind'] != 'smb',
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, row = widget.row;
    final smb = row['kind'] == 'smb', label = smb ? l.dbPassword : l.remoteFilesSecret;
    return GlassDialog(
      title: row['name'] as String,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text("${smb ? row['username'] : row['access_key']} · ${_location(row)}"),
          const SizedBox(height: 8),
          GlassField(controller: password, secret: true, autofocus: true, placeholder: label, semanticLabel: label),
          if (!smb)
            CheckboxListTile(
              value: remember,
              contentPadding: EdgeInsets.zero,
              onChanged: (value) => setState(() => remember = value == true),
              title: Text(l.remoteFilesRememberAccessKey),
            ),
        ],
      ),
      onSubmit: submit,
      secondaryActions: [GlassButton(label: l.commonCancel, onPressed: () => closeDialog<_EnteredSecret>(context))],
      primaryAction: GlassButton.prominent(label: l.commonConnect, onPressed: submit),
    );
  }
}
