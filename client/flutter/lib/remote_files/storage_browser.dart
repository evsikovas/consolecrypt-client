part of 'remote_files_screen.dart';

enum _Action { open, preview, download, copy, delete }

class _Browser extends ConsumerStatefulWidget {
  const _Browser({
    required super.key,
    required this.name,
    required this.nfs,
    required this.session,
    required this.api,
    required this.firstPage,
    required this.onClose,
  });
  final String name, session;
  final bool nfs;
  final RemoteFileBridge api;
  final _Json firstPage;
  final VoidCallback onClose;
  @override
  ConsumerState<_Browser> createState() => _BrowserState();
}

class _BrowserState extends ConsumerState<_Browser> {
  String path = '', filter = '';
  String? next, activity;
  bool busy = false, hover = false;
  List<_Json> entries = [];
  String _join(String name) => path.isEmpty ? name : '$path/$name';
  Future<dynamic> _request(_Json request) => widget.api.execute(widget.session, request);

  @override
  void initState() {
    super.initState();
    _apply(widget.firstPage, append: false);
  }

  void _apply(_Json page, {required bool append}) {
    final newRows = (page['entries'] as List).cast<_Json>();
    final all = {
      for (final row in [...(append ? entries : <_Json>[]), ...newRows]) (row['kind'], row['name']): row,
    };
    entries = all.values.toList()
      ..sort((a, b) {
        final group = (a['kind'] == 'folder' ? 0 : 1).compareTo(b['kind'] == 'folder' ? 0 : 1);
        return group != 0 ? group : (a['name'] as String).toLowerCase().compareTo((b['name'] as String).toLowerCase());
      });
    next = page['next'] as String?;
  }

  Future<void> _read(String target, {String? cursor}) async {
    final data = await _request({'op': 'list', 'path': target, 'cursor': ?cursor}) as _Json;
    if (mounted) {
      setState(() {
        if (path != target) filter = '';
        path = target;
        _apply(data, append: cursor != null);
      });
    }
  }

  void _notice(String text) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _run(Future<void> Function() task) async {
    if (busy) return;
    setState(() {
      busy = true;
      hover = false;
    });
    try {
      await task();
    } catch (e) {
      if (mounted) _notice(_error(context.l10n, e, nfs: widget.nfs));
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          activity = null;
        });
      }
    }
  }

  Future<bool> _confirm(String title, String message, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(ctx.l10n.commonCancel)),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(action)),
          ],
        ),
      ) ??
      false;

  Future<void> _transfer(_Json req, String label) async {
    try {
      await _request(req);
    } on BridgeError catch (e) {
      if (e.details['rule'] != 'exists') rethrow;
      if (!mounted) return;
      final l = context.l10n;
      if (await _confirm(l.wslcReplaceFile, label, l.dbReplace) && mounted) {
        await _request({...req, 'replace': true});
      }
    }
  }

  Future<void> _upload(List<String> files) async {
    final l = context.l10n;
    for (final local in files) {
      if (!mounted) return;
      final name = p.basename(local);
      setState(() => activity = name);
      try {
        await _transfer({'op': 'upload', 'path': _join(name), 'local': local}, name);
      } catch (e) {
        if (mounted) _notice('$name · ${_error(l, e, nfs: widget.nfs)}');
      }
    }
    if (mounted) await _read(path);
  }

  String _suggestedName(String name) {
    final safe = name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_').replaceAll(RegExp(r'[. ]+$'), '');
    if (safe.isEmpty) return 'file';
    if (RegExp(r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)', caseSensitive: false).hasMatch(safe)) return '_$safe';
    return safe;
  }

  Future<void> _download(String key, String name) async {
    final dialogs = ref.read(fileDialogServiceProvider);
    final local = await dialogs.chooseSaveFile(suggestedName: _suggestedName(name));
    if (local == null) return;
    try {
      if (!mounted) return;
      // The desktop save chooser confirms replacement; mobile uses private staging.
      await _request({'op': 'download', 'path': key, 'local': local, 'replace': true});
      if (mounted) await dialogs.finishSaveFile(local);
    } finally {
      if (Platform.isAndroid || Platform.isIOS) {
        final file = File(local), folder = File(local).parent;
        if (p.basename(folder.path).startsWith('export-') && p.basename(folder.parent.path) == 'exports') {
          if (file.existsSync()) await file.delete();
          // Only the empty directory created by the native save dialog is removed.
          if (folder.existsSync()) await folder.delete();
        }
      }
    }
  }

  Future<void> _newFolder() async {
    var name = '';
    final l = context.l10n;
    final value = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l.sftpNewFolder),
        content: TextField(
          autofocus: true,
          decoration: InputDecoration(labelText: l.commonName),
          onChanged: (v) => name = v,
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(l.commonCancel)),
          FilledButton(onPressed: () => Navigator.pop(ctx, name), child: Text(l.commonAdd)),
        ],
      ),
    );
    if (value == null || !mounted) return;
    if (value.trim().isEmpty || value == '.' || value == '..' || value.contains(RegExp(r'[/\\\x00-\x1f]'))) {
      _notice(l.sftpNameInvalid);
      return;
    }
    await _request({'op': 'mkdir', 'path': _join(value)});
    if (mounted) await _read(path);
  }

  Future<void> _action(_Action action, _Json entry) async {
    final name = entry['name'] as String, key = _join(name);
    final folder = entry['kind'] == 'folder', l = context.l10n;
    switch (action) {
      case _Action.open:
        await _read(key);
      case _Action.copy:
        await Clipboard.setData(ClipboardData(text: '/$key'));
      case _Action.download:
        await _download(key, name);
      case _Action.preview:
        final text = await _request({'op': 'preview', 'path': key}) as String;
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(name),
            content: SizedBox(
              width: 640,
              child: SingleChildScrollView(
                child: SelectableText(text, style: const TextStyle(fontFamily: 'monospace')),
              ),
            ),
            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(l.commonClose))],
          ),
        );
      case _Action.delete:
        if (!await _confirm(
              l.sftpDeleteTitle(name),
              folder ? l.remoteFilesNotEmpty : l.sftpDeleteFileMessage,
              l.commonDelete,
            ) ||
            !mounted) {
          return;
        }
        await _request({'op': 'delete', 'path': key, 'directory': folder});
        if (mounted) await _read(path);
    }
  }

  List<GlassMenuEntry<_Action>> _actions(_Json row) {
    final l = context.l10n;
    return [
      if (row['kind'] == 'folder')
        GlassMenuItem(value: _Action.open, label: l.commonOpen, icon: Icons.folder_open_outlined),
      if (row['kind'] == 'file') ...[
        GlassMenuItem(value: _Action.preview, label: l.notesPreview, icon: Icons.visibility_outlined),
        GlassMenuItem(value: _Action.download, label: l.remoteFilesDownload, icon: Icons.download_outlined),
      ],
      GlassMenuItem(value: _Action.copy, label: l.sftpCopyPath, icon: Icons.copy_outlined),
      GlassMenuItem(value: _Action.delete, label: l.commonDelete, icon: Icons.delete_outline, destructive: true),
    ];
  }

  Future<void> _menu(_Json row, Offset position) async {
    if (busy) return;
    final action = await showGlassMenu<_Action>(
      context: context,
      anchor: position & const Size(1, 1),
      entries: _actions(row),
    );
    if (action != null && mounted) await _run(() => _action(action, row));
  }

  Widget _tile(_Json row, {required bool icons}) {
    final l = context.l10n,
        name = row['name'] as String,
        folder = row['kind'] == 'folder',
        file = row['kind'] == 'file';
    final tokens = GlassTokens.of(context);
    final open = busy || (!file && !folder)
        ? null
        : () => _run(() => _action(folder ? _Action.open : _Action.preview, row));
    final glyph = Icon(
      folder ? Icons.folder_outlined : Icons.insert_drive_file_outlined,
      size: icons ? 28 : 17,
      color: folder ? tokens.palette.accent : tokens.secondaryLabel,
    );
    final menu = GlassMenuButton<_Action>(
      key: ValueKey('storage-entry-menu-$name'),
      entries: _actions(row),
      onSelected: (action) {
        if (mounted) _run(() => _action(action, row));
      },
      builder: (context, open) => GlassIconButton(
        icon: Icons.more_horiz_rounded,
        tooltip: MaterialLocalizations.of(context).moreButtonTooltip,
        style: GlassIconButtonStyle.plain,
        size: 26,
        iconSize: 16,
        onPressed: busy ? null : open,
      ),
    );
    final tile = GestureDetector(
      onSecondaryTapUp: (event) => _menu(row, event.globalPosition),
      onLongPressStart: (event) => _menu(row, event.globalPosition),
      child: InkWell(
        onTap: open,
        borderRadius: BorderRadius.circular(6),
        child: icons
            ? Stack(
                children: [
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          glyph,
                          const SizedBox(height: 4),
                          Tooltip(
                            message: name,
                            triggerMode: TooltipTriggerMode.manual,
                            child: Text(
                              name,
                              maxLines: 2,
                              textAlign: TextAlign.center,
                              overflow: TextOverflow.ellipsis,
                              style: tokens.typography.caption,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  PositionedDirectional(top: 0, end: 0, child: SizedBox.square(dimension: 26, child: menu)),
                ],
              )
            : Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    glyph,
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: tokens.typography.callout),
                    ),
                    if (row['size'] is int)
                      Text(
                        formatBytes(l, row['size'] as int),
                        style: tokens.typography.caption.copyWith(color: tokens.secondaryLabel),
                      ),
                    const SizedBox(width: 8),
                    SizedBox.square(dimension: 32, child: menu),
                  ],
                ),
              ),
      ),
    );
    if (!file || !dragOutSupported || busy) return tile;
    final api = widget.api, id = widget.session, key = _join(name);
    return AppDragSource<String>(
      data: key,
      feedback: Material(child: Text(name)),
      files: () => [
        DragOutFile(
          name: _suggestedName(name),
          fetch: (progress) async {
            final temp = await Directory.systemTemp.createTemp('cc-storage-');
            final staged = File(p.join(temp.path, 'payload'));
            try {
              await api.execute(id, {'op': 'download', 'path': key, 'local': staged.path});
              progress(1);
              return staged;
            } catch (_) {
              await temp.delete(recursive: true);
              rethrow;
            }
          },
        ),
      ],
      child: tile,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, rows = entries.where((r) => (r['name'] as String).toLowerCase().contains(filter)).toList();
    final tokens = GlassTokens.of(context);
    final icons = ref.watch(localSettingsProvider).value?.storageFilesView == CollectionView.cards;
    Widget button(IconData icon, String label, VoidCallback? onTap) => GlassIconButton(
      icon: icon,
      tooltip: label,
      size: 30,
      iconSize: 17,
      style: GlassIconButtonStyle.plain,
      onPressed: busy ? null : onTap,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 0),
          child: Row(
            children: [
              button(Icons.arrow_back_rounded, l.commonBack, widget.onClose),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  widget.name,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              button(
                Icons.arrow_upward,
                l.remoteFilesParent,
                path.isEmpty
                    ? null
                    : () => _run(() => _read(path.split('/').take(path.split('/').length - 1).join('/'))),
              ),
              Expanded(
                child: Tooltip(
                  message: '/$path',
                  child: Text('/$path', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ),
              button(
                Icons.upload_file,
                l.remoteFilesUpload,
                () => _run(() async {
                  final files = await fs.openFiles();
                  if (files.isNotEmpty && mounted) await _upload(files.map((f) => f.path).toList());
                }),
              ),
              button(Icons.create_new_folder_outlined, l.sftpNewFolder, () => _run(_newFolder)),
              button(Icons.refresh, l.sftpRefresh, () => _run(() => _read(path))),
              ViewModeToggle(
                key: const ValueKey('storage-files-view'),
                detailedLabel: l.remoteFilesIcons,
                compactLabel: l.inventoryList,
                compact: !icons,
                onPressed: () async {
                  final settings = ref.read(settingsServiceProvider);
                  try {
                    await settings.updateLocal(
                      settings.currentLocal.copyWith(
                        storageFilesView: icons ? CollectionView.list : CollectionView.cards,
                      ),
                    );
                  } catch (_) {
                    if (mounted) _notice(l.remoteFilesFailed);
                  }
                },
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: GlassField(
                key: ValueKey(path),
                placeholder: l.commonSearch,
                search: true,
                leadingIcon: Icons.search,
                onChanged: (v) => setState(() => filter = v.toLowerCase()),
              ),
            ),
          ),
        ),
        if (busy) const LinearProgressIndicator(),
        if (activity != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Text(activity!, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 12),
            child: OsFileDropTarget(
              enabled: !busy,
              onHover: (_) {
                if (!hover) setState(() => hover = true);
              },
              onExit: () {
                if (hover) setState(() => hover = false);
              },
              onDrop: (paths, _) => _run(() => _upload(paths)),
              child: ContentSurface(
                key: const ValueKey('storage-file-panel'),
                kind: ContentSurfaceKind.solid,
                padding: const EdgeInsets.all(6),
                color: hover
                    ? Color.alphaBlend(tokens.palette.accent.withValues(alpha: 0.14), tokens.surfaces.contentSolid)
                    : null,
                child: Column(
                  children: [
                    Expanded(
                      child: rows.isEmpty
                          ? Center(child: Text(filter.isEmpty ? l.sftpEmptyFolder : l.queuesEmpty))
                          : icons
                          ? GridView.builder(
                              key: PageStorageKey(('storage-grid', path)),
                              padding: const EdgeInsets.all(2),
                              gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 120,
                                mainAxisExtent: 54 + MediaQuery.textScalerOf(context).scale(24),
                                crossAxisSpacing: 4,
                                mainAxisSpacing: 4,
                              ),
                              itemCount: rows.length,
                              itemBuilder: (_, i) => _tile(rows[i], icons: true),
                            )
                          : ListView.separated(
                              key: PageStorageKey(('storage-list', path)),
                              padding: EdgeInsets.zero,
                              separatorBuilder: (_, _) => Divider(
                                height: 3,
                                thickness: 1,
                                indent: 8,
                                endIndent: 8,
                                color: tokens.surfaces.separator,
                              ),
                              itemCount: rows.length,
                              itemBuilder: (_, i) => _tile(rows[i], icons: false),
                            ),
                    ),
                    if (next != null)
                      TextButton(
                        onPressed: busy ? null : () => _run(() => _read(path, cursor: next)),
                        child: Text(l.dbLoadMore),
                      ),
                    if (nativeDragDrop) ...[
                      Divider(height: 1, color: tokens.surfaces.separator),
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text(
                          l.remoteFilesDrop,
                          style: tokens.typography.caption.copyWith(color: tokens.secondaryLabel),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
