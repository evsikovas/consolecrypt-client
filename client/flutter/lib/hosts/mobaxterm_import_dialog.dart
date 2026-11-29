import 'dart:typed_data';

import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/hosts/host_auth_section.dart';
import 'package:consolecrypt/hosts/mobaxterm_import.dart';
import 'package:consolecrypt/teams/team_providers.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

final mobaFilePickerProvider = Provider<Future<XFile?> Function()>(
  (ref) =>
      () => openFile(
        acceptedTypeGroups: const [
          XTypeGroup(label: 'MobaXterm', extensions: ['mxtsessions', 'ini', 'mobaconf']), // l10n-ignore: product name
        ],
      ),
);

class MobaImportDialog extends ConsumerStatefulWidget {
  const MobaImportDialog({super.key, this.groupId});
  final ObjectId? groupId;
  @override
  ConsumerState<MobaImportDialog> createState() => _MobaImportDialogState();
}

class _MobaImportDialogState extends ConsumerState<MobaImportDialog> {
  late final ProfileId? _profile;
  List<MobaSession>? _rows;
  String? _filename, _error;
  final _selected = <MobaSession>{}, _duplicates = <MobaSession>{}, _saved = <MobaSession>{};
  final _credentials = <MobaSession, Credential>{};
  bool _busy = true;
  bool get _current =>
      mounted && ref.read(appStageProvider) == AppStage.unlocked && ref.read(activeProfileProvider)?.id == _profile;

  @override
  void initState() {
    super.initState();
    _profile = ref.read(activeProfileProvider)?.id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current) _load();
    });
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final file = await ref.read(mobaFilePickerProvider)();
      if (!mounted || !_current) return;
      if (file == null) {
        closeDialog<int>(context);
        return;
      }
      if (file.name.toLowerCase().endsWith('.mobaconf')) {
        setState(() => _error = context.l10n.mobaConfigHelp);
        return;
      }
      final contents = BytesBuilder(copy: false);
      await for (final bytes in file.openRead()) {
        if (!_current) return;
        if (contents.length + bytes.length > mobaFileLimit) throw const FormatException();
        contents.add(bytes);
      }
      final rows = parseMobaSessions(decodeMobaFile(contents.takeBytes()));
      final hosts = await ref.read(hostsProvider.future);
      if (!_current) return;
      final origins = await ref.read(objectTeamsProvider.future);
      if (!_current) return;
      final endpoints = hosts.where((h) => !origins.containsKey(h.id.value)).map(mobaEndpoint).toSet();
      setState(() {
        _rows = rows;
        _filename = file.name;
        for (final row in rows) {
          final host = row.host;
          if (host == null) continue;
          if (endpoints.add(mobaEndpoint(host))) {
            _selected.add(row);
          } else {
            _duplicates.add(row);
          }
        }
      });
    } catch (_) {
      if (_current) setState(() => _error = context.l10n.hostImportReadFailed);
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Future<void> _chooseCredential(MobaSession row) async {
    final credential = await showAppDialog<Credential>(
      context,
      builder: (_) => HostCredentialPickerDialog(passwordOnly: row.host!.isRdp),
    );
    if (credential != null && _current) setState(() => _credentials[row] = credential);
  }

  Future<void> _save() async {
    if (_busy || !_current || _selected.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final inventory = ref.read(inventoryServiceProvider);
      final existingGroups = await ref.read(groupsProvider.future);
      if (!_current) return;
      final origins = await ref.read(objectTeamsProvider.future);
      if (!_current) return;
      final groups = {
        for (final g in existingGroups)
          if (!origins.containsKey(g.id.value)) (g.parentId, g.name.toLowerCase()): g.id,
      };
      if (widget.groupId != null && !groups.containsValue(widget.groupId)) throw StateError('group');
      final hosts = await ref.read(hostsProvider.future);
      if (!_current) return;
      final endpoints = hosts.where((h) => !origins.containsKey(h.id.value)).map(mobaEndpoint).toSet();
      for (final row in _selected.toList()) {
        if (!_current) return;
        final host = row.host!;
        final endpoint = mobaEndpoint(host);
        if (endpoints.contains(endpoint) && !_duplicates.contains(row)) {
          setState(() {
            _selected.remove(row);
            _duplicates.add(row);
            _error = context.l10n.mobaNewDuplicate;
          });
          continue;
        }
        ObjectId? parent = widget.groupId;
        for (final name in row.folders) {
          final key = (parent, name.toLowerCase());
          parent = groups[key] ??= (await inventory.saveGroup(Group.create(name, parentId: parent))).id;
          if (!_current) return;
        }
        final credential = _credentials[row];
        await inventory.saveHostWithAuth(
          host.withGroup(parent),
          credential == null ? const HostAuthPasswordPrompt() : HostAuthCredential(credential.id),
        );
        if (!_current) return;
        endpoints.add(endpoint);
        setState(() {
          _selected.remove(row);
          _saved.add(row);
        });
      }
      if (mounted && _current && _error == null) closeDialog(context, _saved.length);
    } catch (_) {
      if (_current) setState(() => _error = context.l10n.hostImportSaveFailed);
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    void closeIfStale() {
      if (_current) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final route = ModalRoute.of(context);
        if (route?.isActive == true) Navigator.of(context).removeRoute(route!);
      });
    }

    ref.listen(appStageProvider, (_, _) => closeIfStale());
    ref.listen(activeProfileProvider, (_, _) => closeIfStale());
    final l = context.l10n;
    final rows = _rows;
    final available =
        rows?.where((r) => r.host != null && !_duplicates.contains(r) && !_saved.contains(r)).toList() ?? [];
    return PopScope(
      canPop: !_busy,
      child: GlassDialog(
        key: const ValueKey('moba-import-preview'),
        title: l.mobaImport,
        width: 720,
        content: SizedBox(
          height: 440,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_filename != null) Text(_filename!, style: Theme.of(context).textTheme.titleSmall),
              Text(l.mobaHelp),
              if (_error != null) Text(_error!, style: TextStyle(color: GlassTokens.of(context).palette.danger)),
              if (_saved.isNotEmpty) Text(l.hostImportSaved(_saved.length)),
              if (_busy) const LinearProgressIndicator(),
              if (rows != null && available.isNotEmpty)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l.hostImportSelectAll),
                  value: available.every(_selected.contains),
                  onChanged: _busy
                      ? null
                      : (v) => setState(() => v == true ? _selected.addAll(available) : _selected.removeAll(available)),
                ),
              if (rows != null && rows.isEmpty) Text(l.hostImportEmpty),
              if (rows != null)
                Expanded(
                  child: ListView.separated(
                    itemCount: rows.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (_, i) => _row(rows[i], i),
                  ),
                ),
            ],
          ),
        ),
        secondaryActions: [
          GlassButton(label: l.commonCancel, onPressed: _busy ? null : () => closeDialog(context, _saved.length)),
        ],
        primaryAction: rows == null && _error != null
            ? GlassButton(label: l.commonRetry, onPressed: _busy ? null : _load)
            : GlassButton.prominent(
                key: const ValueKey('moba-apply'),
                label: l.commonImport,
                onPressed: _selected.isEmpty || _busy ? null : _save,
              ),
      ),
    );
  }

  Widget _row(MobaSession row, int index) {
    final l = context.l10n;
    final host = row.host;
    final options = row.options
        .map(
          (o) => switch (o) {
            MobaOption.gateway => l.mobaGateway,
            MobaOption.command => l.mobaCommand,
            MobaOption.x11 => 'X11',
            MobaOption.compression => l.mobaCompression,
            MobaOption.credential => l.mobaCredentialRef,
            MobaOption.other => l.mobaExtra,
          },
        )
        .join(', ');
    final selected = _selected.contains(row);
    final credential = _credentials[row];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CheckboxListTile(
          key: ValueKey('moba-row-$index'),
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(row.name),
          value: selected || _saved.contains(row),
          onChanged: _busy || host == null || _saved.contains(row)
              ? null
              : (v) => setState(() => v == true ? _selected.add(row) : _selected.remove(row)),
          subtitle: Text(
            [
              if (row.folders.isNotEmpty) row.folders.join(' / '),
              if (host != null)
                [
                  host.protocol.name.toUpperCase(),
                  host.address,
                  host.port,
                  if (host.rdpDomain != null) host.rdpDomain,
                  if (host.username != null) host.username,
                ].join(' · '),
              if (_duplicates.contains(row)) l.mobaDuplicate,
              if (row.issue != null) row.issue == MobaIssue.unsupported ? l.mobaUnsupported : l.mobaMalformed,
              if (options.isNotEmpty) l.mobaSkipped(options),
              if (row.keyPath != null) l.mobaKeyPath(row.keyPath!),
              if (row.keyPath?.toLowerCase().endsWith('.ppk') == true) l.mobaPpk,
            ].join('\n'),
          ),
        ),
        if (selected)
          Wrap(
            children: [
              TextButton.icon(
                onPressed: _busy ? null : () => _chooseCredential(row),
                icon: const Icon(Icons.key_outlined),
                label: Text(credential?.name ?? l.hostAuthUseExisting),
              ),
              if (credential != null)
                IconButton(
                  tooltip: l.commonRemove,
                  icon: const Icon(Icons.close),
                  onPressed: _busy ? null : () => setState(() => _credentials.remove(row)),
                ),
            ],
          ),
      ],
    );
  }
}
