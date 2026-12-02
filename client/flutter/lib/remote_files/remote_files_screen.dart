import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart'
    show CollectionView, Credential, storageKindLabels, storageLocation;
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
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

  bool _isCurrent(Credential original) {
    final activeProfile = ref.read(activeProfileProvider)?.id.value;
    final vault = ref.read(vaultStatusProvider).value;
    if (vault?.isUnlocked != true || '$activeProfile/${vault?.vaultId?.value}' != widget.scope) return false;
    final current = ref.read(credentialByIdProvider)[original.id];
    return current != null &&
        current.name == original.name &&
        current.updatedAt == original.updatedAt &&
        current.secretId == original.secretId &&
        mapEquals(current.storage, original.storage);
  }

  Future<void> _edit(List<Credential> saved, [Credential? original]) => dialog<void>(
    (_) => _ConnectionForm(
      original: original,
      saved: saved,
      onSave: (name, storage, password) async {
        if (!mounted || (original != null && !_isCurrent(original))) throw StateError('Storage profile changed');
        await ref
            .read(inventoryServiceProvider)
            .saveStorageCredential(
              scope: widget.scope,
              name: name,
              storage: storage,
              id: original?.id,
              password: password,
            );
      },
    ),
  );

  Future<void> _forget(Credential row) async {
    final yes = await dialog<bool>(
      (ctx) => GlassDialog(
        title: ctx.l10n.commonDeleteConnection,
        content: Text(row.name),
        secondaryActions: [GlassButton(label: ctx.l10n.commonCancel, onPressed: () => closeDialog(ctx, false))],
        primaryAction: GlassButton.destructive(label: ctx.l10n.commonDelete, onPressed: () => closeDialog(ctx, true)),
      ),
    );
    if (yes != true || !mounted) return;
    try {
      if (!_isCurrent(row)) throw StateError('Storage profile changed');
      await ref.read(inventoryServiceProvider).deleteCredential(row.id);
    } catch (e) {
      if (mounted) showSnack(context, _error(context.l10n, e), error: true);
    }
  }

  Future<void> _connect(Credential row) async {
    if (opening != null) return;
    setState(() => opening = row.id.value);
    Uint8List? secret;
    try {
      var remember = false;
      if (row.storage!['kind'] == 'nfs' || row.secretId != null) {
        secret = Uint8List(0);
      } else {
        final entered = await dialog<_EnteredSecret>((ctx) => _StorageSecret(row: row));
        if (entered == null) return;
        secret = entered.bytes;
        remember = entered.remember;
      }
      if (!mounted) return;
      if (!_isCurrent(row)) throw StateError('Storage profile changed');
      await _open(row, secret);
      if (mounted && remember && session != null) {
        if (!_isCurrent(row)) throw StateError('Storage profile changed');
        final password = SecretText.fromBytes(secret);
        try {
          await ref
              .read(inventoryServiceProvider)
              .saveStorageCredential(
                scope: widget.scope,
                id: row.id,
                name: row.name,
                storage: row.storage!,
                password: password,
              );
        } finally {
          password.wipe();
        }
      }
    } catch (e) {
      if (mounted) showSnack(context, _error(context.l10n, e, nfs: row.storage!['kind'] == 'nfs'), error: true);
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

  Future<void> _open(Credential row, Uint8List secret) async {
    final id = await api.connect({
      'scope': widget.scope,
      'credential_id': row.id.value,
      'connection': row.storage!,
    }, secret);
    try {
      if (!mounted) return;
      final page = await api.execute(id, {'op': 'list', 'path': ''}) as _Json;
      if (!mounted) return;

      setState(() {
        session = id;
        firstPage = page;
        name = row.name;
        kind = row.storage!['kind'] as String;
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
    final migration = ref.watch(storageMigrationProvider);
    final picker = ref
        .watch(credentialsProvider)
        .when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => Center(child: Text(l.remoteFilesFailed)),
          data: (credentials) {
            final saved = credentials.where((c) => c.storage != null).toList()
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
            final rows = saved.where((c) {
              final storage = c.storage!;
              return "${c.name} ${storageKindLabels[storage['kind']]} ${storageLocation(storage)}"
                  .toLowerCase()
                  .contains(filter);
            }).toList();
            return ConnectionPicker(
              section: 'storage',
              title: l.remoteFilesTitle,
              onNew: opening == null ? () => _edit(saved) : null,
              onSearch: (s) => setState(() => filter = s.trim().toLowerCase()),
              count: rows.length,
              empty: saved.isEmpty ? l.externalVaultNoConnections : l.wslcNoMatches,
              itemBuilder: (context, i, compact) {
                final row = rows[i], name = row.name, storage = row.storage!;
                return KeyedSubtree(
                  key: ValueKey(row.id),
                  child: SavedConnectionRow(
                    key: ValueKey('storage-row-$name'),
                    name: name,
                    detail: "${storageKindLabels[storage['kind']]} · ${storageLocation(storage)}",
                    icon: storage['kind'] == 'nfs' || storage['kind'] == 'smb'
                        ? Icons.folder_shared_outlined
                        : Icons.cloud_outlined,
                    compact: compact,
                    busy: opening == row.id.value,
                    onOpen: opening == null ? () => _connect(row) : null,
                    menu: SavedConnectionMenu(
                      key: ValueKey('storage-menu-$name'),
                      enabled: opening == null,
                      onEdit: () => _edit(saved, row),
                      onRemove: () => _forget(row),
                    ),
                  ),
                );
              },
            );
          },
        );
    if (!migration.hasError) return picker;
    return Column(
      children: [
        Row(
          children: [
            Expanded(child: Text(l.queueMigrationFailed)),
            GlassIconButton(
              icon: Icons.refresh,
              tooltip: l.dbRefresh,
              onPressed: () => ref.invalidate(storageMigrationProvider),
            ),
          ],
        ),
        Expanded(child: picker),
      ],
    );
  }
}

class _StorageSecret extends StatefulWidget {
  const _StorageSecret({required this.row});
  final Credential row;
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
      closeDialog<_EnteredSecret>(context, (bytes: Uint8List.fromList(utf8.encode(password.text)), remember: remember));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, row = widget.row.storage!;
    final smb = row['kind'] == 'smb', label = smb ? l.dbPassword : l.remoteFilesSecret;
    return GlassDialog(
      title: widget.row.name,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text("${smb ? row['username'] : row['access_key']} · ${storageLocation(row)}"),
          const SizedBox(height: 8),
          GlassField(controller: password, secret: true, autofocus: true, placeholder: label, semanticLabel: label),
          CheckboxListTile(
            value: remember,
            contentPadding: EdgeInsets.zero,
            onChanged: (value) => setState(() => remember = value == true),
            title: Text(smb ? l.dbSavePassword : l.remoteFilesRememberAccessKey),
          ),
        ],
      ),
      onSubmit: submit,
      secondaryActions: [GlassButton(label: l.commonCancel, onPressed: () => closeDialog<_EnteredSecret>(context))],
      primaryAction: GlassButton.prominent(label: l.commonConnect, onPressed: submit),
    );
  }
}
