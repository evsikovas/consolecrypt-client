part of 'navigation_customization.dart';

typedef _NavDrag = ({bool folder, String id});

enum _SidebarEditorPage { sections, folder, symbols, deleteFolder, moveSection }

class _NavigationCustomization extends ConsumerStatefulWidget {
  const _NavigationCustomization({required this.profileId});
  final String profileId;

  @override
  ConsumerState<_NavigationCustomization> createState() => _NavigationCustomizationState();
}

class _NavigationCustomizationState extends ConsumerState<_NavigationCustomization> {
  final _name = TextEditingController();
  final _list = ScrollController();
  _SidebarEditorPage _page = _SidebarEditorPage.sections;
  String? _editingFolder;
  String? _movingSection;
  String _icon = 'folder';
  bool _saving = false;

  NavigationPreferencesController get _controller => ref.read(navigationPreferencesControllerProvider);
  String get _profile => widget.profileId;

  @override
  void dispose() {
    _name.dispose();
    _list.dispose();
    super.dispose();
  }

  void _editFolder(NavigationGroup? group) {
    _name.text = group?.name ?? '';
    setState(() {
      _editingFolder = group?.id;
      _icon = group?.icon ?? 'folder';
      _page = _SidebarEditorPage.folder;
    });
  }

  void _back() => setState(() => _page = _SidebarEditorPage.sections);

  Future<void> _write(Future<void> Function() action, {bool returnToSections = false}) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final ok = await runWithFeedback(context, () async {
        await action();
        return true;
      });
      if (mounted && ok == true && returnToSections) _back();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _saveFolder() async {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    final id = _editingFolder;
    await _write(
      () => id == null
          ? _controller.createGroup(_profile, name, _icon)
          : _controller.updateGroup(_profile, id, name, _icon),
      returnToSections: true,
    );
  }

  Future<void> _moveSection(String id, String? folder, {String? beforeId, bool done = false}) =>
      _write(() => _controller.moveToGroup(_profile, id, folder, beforeId: beforeId), returnToSections: done);

  Future<void> _reorderFolders(List<NavigationGroup> groups, String id, int index) {
    final ids = [for (final group in groups) group.id]..remove(id);
    ids.insert(index, id);
    return _write(() => _controller.reorderGroups(_profile, ids));
  }

  @override
  Widget build(BuildContext context) {
    _closeOnProfileChange(context, ref, _profile);
    if (ref.watch(activeProfileProvider)?.id.value != _profile || ref.watch(appStageProvider) != AppStage.unlocked) {
      return const SizedBox.shrink();
    }
    final infrastructure = ref.watch(infrastructureMenuProvider);
    final preferences = ref.watch(desktopNavigationProvider);
    final synced = ref.watch(activeProfileProvider)?.isSynced ?? false;
    final available = ref
        .watch(availableNavigationSectionsProvider)
        .where((item) => (!item.syncedOnly || synced) && (!infrastructure || item.branch != ShellBranch.settings));
    final items = preferences?.ordered(available, (item) => item.id) ?? available.toList();
    final editable = preferences?.supported ?? true;
    final groups = editable && !infrastructure
        ? preferences?.groups ?? const <NavigationGroup>[]
        : const <NavigationGroup>[];
    if (editable) {
      switch (_page) {
        case _SidebarEditorPage.symbols:
          return GlassDialog(
            title: context.l10n.keepassNerdIconTitle,
            content: SizedBox(
              height: 360,
              child: NerdSymbolGrid(
                selected: navigationNerdCodePoint(_icon),
                onSelected: (code) => setState(() {
                  _icon = navigationNerdIconKey(code);
                  _page = _SidebarEditorPage.folder;
                }),
              ),
            ),
            primaryAction: GlassButton(
              label: context.l10n.commonBack,
              onPressed: () => setState(() => _page = _SidebarEditorPage.folder),
            ),
          );
        case _SidebarEditorPage.folder:
        case _SidebarEditorPage.deleteFolder:
          return _folderPage(groups);
        case _SidebarEditorPage.moveSection:
          final section = items.where((item) => item.id == _movingSection).firstOrNull;
          if (section != null) return _movePage(section, items, preferences, groups);
        case _SidebarEditorPage.sections:
          break;
      }
    }
    final l = context.l10n;
    final enabled = editable && !_saving;
    final byFolder = <String?, List<NavigationSection>>{};
    for (final section in items) {
      (byFolder[preferences?.groupFor(section.id)?.id] ??= []).add(section);
    }
    return GlassDialog(
      key: const ValueKey('navigation-customization'),
      title: infrastructure ? l.layoutInfrastructure : l.navigationCustomize,
      content: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .68),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              !editable
                  ? l.navigationFutureVersion
                  : infrastructure
                  ? l.infrastructureMenuHint
                  : l.navigationDragHint,
            ),
            if (editable && !infrastructure)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: GlassButton.plain(
                  key: const ValueKey('create-nav-folder'),
                  label: l.navigationNewFolder,
                  icon: Icons.create_new_folder_outlined,
                  onPressed: enabled && groups.length < NavigationPreferences.maxGroups
                      ? () => _editFolder(null)
                      : null,
                ),
              ),
            const SizedBox(height: GlassSpacing.s4),
            Flexible(
              child: Material(
                type: MaterialType.transparency,
                child: ListView(
                  controller: _list,
                  shrinkWrap: true,
                  children: [
                    for (int i = 0; i < groups.length; i++) ...[
                      _folderRow(groups, i, enabled),
                      ..._sectionRows(byFolder[groups[i].id] ?? const [], preferences, groups[i].id, enabled),
                    ],
                    if (groups.isNotEmpty)
                      _NavDropTarget(
                        key: const ValueKey('target-nav-ungrouped'),
                        accepts: (drag) => enabled && !drag.folder && preferences?.groupFor(drag.id) != null,
                        drop: (drag) => _moveSection(drag.id, null),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                          child: Text(l.navigationUngrouped, style: GlassTokens.of(context).typography.bodyEmph),
                        ),
                      ),
                    ..._sectionRows(byFolder[null] ?? const [], preferences, null, enabled),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      primaryAction: GlassButton(
        label: MaterialLocalizations.of(context).closeButtonLabel,
        onPressed: () => Navigator.of(context).pop(),
      ),
      secondaryActions: [
        GlassButton(
          key: const ValueKey('navigation-restore-defaults'),
          label: l.navigationRestore,
          icon: Icons.restore_rounded,
          onPressed: enabled
              ? () => _write(
                  () => infrastructure
                      ? _controller.changeInfrastructure(_profile, (_) => _defaultInfrastructure)
                      : _controller.restore(_profile),
                )
              : null,
        ),
      ],
    );
  }

  Widget _folderRow(List<NavigationGroup> groups, int index, bool enabled) {
    final group = groups[index];
    final label = group.name;
    return _NavDropTarget(
      key: ValueKey('target-nav-folder-${group.id}'),
      accepts: (drag) => enabled && (!drag.folder || drag.id != group.id),
      drop: (drag) => drag.folder ? _reorderFolders(groups, drag.id, index) : _moveSection(drag.id, group.id),
      child: Row(
        key: ValueKey('order-nav-folder-${group.id}'),
        children: [
          _NavDragHandle(
            key: ValueKey('drag-nav-folder-${group.id}'),
            data: (folder: true, id: group.id),
            label: label,
            enabled: enabled,
          ),
          navigationFolderGlyph(group.icon, size: 19),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: GlassTokens.of(context).typography.bodyEmph,
            ),
          ),
          GlassIconButton(
            key: ValueKey('edit-nav-folder-${group.id}'),
            icon: Icons.edit_outlined,
            tooltip: context.l10n.navigationEditFolder,
            onPressed: enabled ? () => _editFolder(group) : null,
            style: GlassIconButtonStyle.plain,
          ),
        ],
      ),
    );
  }

  Iterable<Widget> _sectionRows(
    List<NavigationSection> items,
    NavigationPreferences? preferences,
    String? folder,
    bool enabled,
  ) sync* {
    final editable = preferences?.supported ?? true;
    final siblings = [for (final item in items) item.id];
    final infrastructure = ref.read(infrastructureMenuProvider);
    for (final item in items) {
      final label = shellBranchLabel(item.branch, context.l10n);
      yield _NavDropTarget(
        key: ValueKey('order-nav-${item.id}'),
        accepts: (drag) => enabled && !drag.folder && drag.id != item.id,
        drop: (drag) {
          final old = siblings.indexOf(drag.id);
          final next = siblings.indexOf(item.id);
          if (infrastructure) {
            final order = [...siblings]
              ..remove(drag.id)
              ..insert(next, drag.id);
            return _write(
              () => _controller.changeInfrastructure(_profile, (menu) => menu.reorder(order, _controller._sectionIds)),
            );
          }
          // Moving down drops after the target, moving up drops before it.
          final anchor = old >= 0 && old < next ? siblings.elementAtOrNull(next + 1) : item.id;
          return _moveSection(drag.id, folder, beforeId: anchor);
        },
        child: Padding(
          padding: EdgeInsetsDirectional.only(start: folder == null ? 0 : 18),
          child: Row(
            children: [
              if (editable)
                _NavDragHandle(
                  key: ValueKey('drag-nav-${item.id}'),
                  data: (folder: false, id: item.id),
                  label: label,
                  enabled: enabled,
                ),
              Expanded(
                child: CheckboxListTile(
                  key: ValueKey('pin-nav-${item.id}'),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  secondary: navigationSectionIcon(item),
                  title: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
                  value: preferences?.visible(item.id, defaultVisible: item.defaultPinned) ?? item.defaultPinned,
                  onChanged: !enabled
                      ? null
                      : (value) => _write(
                          () => infrastructure
                              ? _controller.changeInfrastructure(
                                  _profile,
                                  (menu) => menu.withVisibility(item.id, value!),
                                )
                              : _controller.setVisible(_profile, item.id, value!),
                        ),
                ),
              ),
              if (editable && !infrastructure)
                GlassIconButton(
                  key: ValueKey('move-nav-${item.id}'),
                  icon: Icons.drive_file_move_outline,
                  tooltip: context.l10n.navigationMoveToFolder,
                  style: GlassIconButtonStyle.plain,
                  onPressed: !enabled
                      ? null
                      : () => setState(() {
                          _movingSection = item.id;
                          _page = _SidebarEditorPage.moveSection;
                        }),
                ),
            ],
          ),
        ),
      );
    }
  }

  Widget _folderPage(List<NavigationGroup> groups) {
    final l = context.l10n;
    final id = _editingFolder;
    final index = groups.indexWhere((group) => group.id == id);
    if (_page == _SidebarEditorPage.deleteFolder && id != null) {
      return GlassDialog(
        title: l.navigationDeleteFolder,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            Text(index < 0 ? _name.text : groups[index].name, style: GlassTokens.of(context).typography.bodyEmph),
            Text(l.navigationDeleteFolderHint),
          ],
        ),
        secondaryActions: [
          GlassButton(
            label: l.commonCancel,
            onPressed: _saving ? null : () => setState(() => _page = _SidebarEditorPage.folder),
          ),
        ],
        primaryAction: GlassButton.destructive(
          key: const ValueKey('confirm-delete-nav-folder'),
          label: l.commonDelete,
          onPressed: _saving ? null : () => _write(() => _controller.deleteGroup(_profile, id), returnToSections: true),
        ),
      );
    }
    final canSave = !_saving && NavigationGroup.validName(_name.text);
    return GlassDialog(
      title: id == null ? l.navigationNewFolder : l.navigationEditFolder,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Text(l.commonName),
            GlassField(
              fieldKey: const ValueKey('name-nav-folder'),
              controller: _name,
              autofocus: true,
              semanticLabel: l.commonName,
              enabled: !_saving,
              inputFormatters: [LengthLimitingTextInputFormatter(NavigationGroup.maxNameLength)],
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) {
                if (canSave) unawaited(_saveFolder());
              },
            ),
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(l.navigationFolderIcon),
                navigationFolderGlyph(_icon, size: 18),
                GlassButton.plain(
                  key: const ValueKey('choose-nav-folder-symbol'),
                  label: l.keepassNerdIconTitle,
                  icon: Icons.search_rounded,
                  onPressed: _saving ? null : () => setState(() => _page = _SidebarEditorPage.symbols),
                ),
              ],
            ),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                for (final entry in navigationFolderIcons.entries)
                  GlassIconButton(
                    key: ValueKey('icon-nav-folder-${entry.key}'),
                    icon: entry.value,
                    selected: _icon == entry.key,
                    tooltip: navigationFolderIconLabel(l, entry.key),
                    onPressed: _saving ? null : () => setState(() => _icon = entry.key),
                  ),
              ],
            ),
            if (id != null)
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  GlassIconButton(
                    icon: Icons.arrow_upward_rounded,
                    tooltip: l.navigationMoveUp,
                    onPressed: !_saving && index > 0 ? () => _reorderFolders(groups, id, index - 1) : null,
                  ),
                  GlassIconButton(
                    icon: Icons.arrow_downward_rounded,
                    tooltip: l.navigationMoveDown,
                    onPressed: !_saving && index >= 0 && index < groups.length - 1
                        ? () => _reorderFolders(groups, id, index + 1)
                        : null,
                  ),
                  GlassButton.plain(
                    key: ValueKey('delete-nav-folder-$id'),
                    label: l.navigationDeleteFolder,
                    icon: Icons.delete_outline_rounded,
                    onPressed: _saving ? null : () => setState(() => _page = _SidebarEditorPage.deleteFolder),
                  ),
                ],
              ),
          ],
        ),
      ),
      secondaryActions: [GlassButton(label: l.commonCancel, onPressed: _saving ? null : _back)],
      primaryAction: GlassButton.prominent(
        key: const ValueKey('save-nav-folder'),
        label: id == null ? l.commonCreate : l.commonSave,
        onPressed: canSave ? _saveFolder : null,
      ),
    );
  }

  Widget _movePage(
    NavigationSection section,
    List<NavigationSection> items,
    NavigationPreferences? preferences,
    List<NavigationGroup> groups,
  ) {
    final l = context.l10n;
    final origin = preferences?.groupFor(section.id)?.id;
    final siblings = items.where((item) => preferences?.groupFor(item.id)?.id == origin).map((i) => i.id).toList();
    final index = siblings.indexOf(section.id);
    Widget destination(String? id, String name, Widget icon) => ListTile(
      key: ValueKey(id == null ? 'move-dest-nav-ungrouped' : 'move-dest-nav-folder-$id'),
      leading: icon,
      title: Text(name),
      trailing: id == origin ? const Icon(Icons.check_rounded) : null,
      onTap: _saving
          ? null
          : id == origin
          ? _back
          : () => _moveSection(section.id, id, done: true),
    );
    return GlassDialog(
      title: l.navigationMoveToFolder,
      content: SingleChildScrollView(
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      shellBranchLabel(section.branch, l),
                      style: GlassTokens.of(context).typography.bodyEmph,
                    ),
                  ),
                  GlassIconButton(
                    icon: Icons.arrow_upward_rounded,
                    tooltip: l.navigationMoveUp,
                    onPressed: !_saving && index > 0
                        ? () => _moveSection(section.id, origin, beforeId: siblings[index - 1], done: true)
                        : null,
                  ),
                  GlassIconButton(
                    icon: Icons.arrow_downward_rounded,
                    tooltip: l.navigationMoveDown,
                    onPressed: !_saving && index < siblings.length - 1
                        ? () => _moveSection(
                            section.id,
                            origin,
                            beforeId: siblings.elementAtOrNull(index + 2),
                            done: true,
                          )
                        : null,
                  ),
                ],
              ),
              destination(null, l.navigationUngrouped, const Icon(Icons.view_list_outlined)),
              for (final group in groups) destination(group.id, group.name, navigationFolderGlyph(group.icon)),
            ],
          ),
        ),
      ),
      primaryAction: GlassButton(label: l.commonCancel, onPressed: _saving ? null : _back),
    );
  }
}

class _NavDropTarget extends StatelessWidget {
  const _NavDropTarget({super.key, required this.accepts, required this.drop, required this.child});
  final bool Function(_NavDrag) accepts;
  final Future<void> Function(_NavDrag) drop;
  final Widget child;

  @override
  Widget build(BuildContext context) => DragTarget<_NavDrag>(
    onWillAcceptWithDetails: (details) => accepts(details.data),
    onAcceptWithDetails: (details) => unawaited(drop(details.data)),
    builder: (context, candidates, _) => DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        color: candidates.isEmpty ? null : Theme.of(context).colorScheme.primary.withValues(alpha: .14),
      ),
      child: child,
    ),
  );
}

class _NavDragHandle extends StatefulWidget {
  const _NavDragHandle({super.key, required this.data, required this.label, required this.enabled});
  final _NavDrag data;
  final String label;
  final bool enabled;

  @override
  State<_NavDragHandle> createState() => _NavDragHandleState();
}

class _NavDragHandleState extends State<_NavDragHandle> with AutomaticKeepAliveClientMixin {
  EdgeDraggingAutoScroller? _scroller;
  @override
  bool get wantKeepAlive => _scroller != null;

  @override
  void dispose() {
    _scroller?.stopAutoScroll();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Draggable<_NavDrag>(
      data: widget.data,
      maxSimultaneousDrags: widget.enabled ? 1 : 0,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      onDragStarted: () {
        _scroller = EdgeDraggingAutoScroller(Scrollable.of(context), velocityScalar: 12);
        updateKeepAlive();
      },
      onDragUpdate: (details) =>
          _scroller?.startAutoScrollIfNecessary(Rect.fromCenter(center: details.globalPosition, width: 6, height: 48)),
      onDragEnd: (_) {
        _scroller?.stopAutoScroll();
        _scroller = null;
        updateKeepAlive();
      },
      feedback: Material(
        elevation: 3,
        borderRadius: BorderRadius.circular(6),
        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6), child: Text(widget.label)),
      ),
      child: const MouseRegion(
        cursor: SystemMouseCursors.grab,
        child: Padding(padding: EdgeInsets.all(8), child: Icon(Icons.drag_indicator_rounded, size: 18)),
      ),
    );
  }
}
