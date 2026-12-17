part of 'automation_screen.dart';

/// Only files from the selected Ansible revision can enter a search.
class _AutomationSearch extends SearchableProject {
  _AutomationSearch(this.files, this.load) : super('/project', p.posix);
  final Set<String> files;
  final Future<String> Function(String path) load;

  @override
  Future<List<ProjectEntry>> children(String path) async => [
    for (final name in files) (path: '$root/$name', directory: false),
  ];

  @override
  Future<ProjectText> read(String path) async {
    checkChild(path);
    final relative = paths.relative(path, from: root);
    if (!files.contains(relative)) throw EditorIssue.outside;
    final text = maskAutomationPasswords(await load(relative));
    return ProjectText(path, utf8.encode(text), text);
  }
}

typedef _Tool = ({String id, String label, IconData icon, VoidCallback invoke});
final _railProvider = Provider.autoDispose((ref) {
  ref.watch(automationScopeProvider);
  ref.watch(automationServiceProvider);
  final actions = ValueNotifier<List<_Tool>>(const []);
  ref.onDispose(actions.dispose);
  return actions;
});

class AutomationToolRailItems extends ConsumerWidget {
  const AutomationToolRailItems({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) => ValueListenableBuilder(
    valueListenable: ref.watch(_railProvider),
    builder: (_, tools, _) => Column(
      children: [
        for (final (index, tool) in tools.indexed) ...[
          if (index == 0 || index == 3) const Divider(height: 12),
          GlassSidebarItem(
            key: ValueKey('automation-rail-${tool.id}'),
            icon: tool.icon,
            label: tool.label,
            compact: true,
            onPressed: tool.invoke,
          ),
          const SizedBox(height: GlassSpacing.s8),
        ],
      ],
    ),
  );
}

extension _AutomationEditorTools on _ProjectWorkspaceState {
  String? get _path => file?.path ?? newPath;
  bool get _ready => current && workspacePage == 0 && !busy && project?.readOnly == false && revision != null;
  Set<String> get _paths => {
    for (final entry in revision!.entries)
      if (!entry.directory) entry.path,
    ?_path,
  };

  // Tabs are references. Switching reuses the existing save/discard guard
  // and re-reads via AutomationService, without retaining revealed passwords.
  void _syncTabs() {
    if (_tabProject != project?.id || revision == null) {
      _tabs.clear();
      _tabProject = project?.id;
      _activePath = null;
    }
    if (_activePath != _path || _tabRevision != revision) {
      _tabRevision = revision;
      if (_tabs.isNotEmpty && revision != null) _tabs.retainWhere(_paths.contains);
    }
    if (_activePath != _path) {
      _activePath = _path;
      _editorKey = GlobalKey<AnsibleCodeEditorState>();
      _maskedKey = GlobalKey<AnsibleCodeEditorState>();
      _preview = true;
      if (_path case final path? when !_tabs.contains(path)) _tabs.add(path);
    }
  }

  void _remapTabs(AutomationFileDrag source, String? target) {
    for (var i = _tabs.length - 1; i >= 0; i--) {
      final path = _tabs[i];
      if (path != source.path && !(source.directory && path.startsWith('${source.path}/'))) continue;
      if (target == null) {
        _tabs.removeAt(i);
      } else {
        _tabs[i] = target + path.substring(source.path.length);
      }
    }
  }

  Future<void> _closeTab(String path) async {
    if (!_ready || !_tabs.contains(path)) return;
    if (_path == path) {
      final id = project!.id;
      if (_tabs.length > 1) {
        final index = _tabs.indexOf(path);
        final next = _tabs[index == _tabs.length - 1 ? index - 1 : index + 1];
        await _read(next);
        if (!_ready || project!.id != id || _path != next) return;
      } else {
        if (!await _leaveFile() || !_ready || project!.id != id || _path != path) return;
        _updateTools(() {
          file = null;
          newPath = null;
          aiDraft = null;
          repairOrigin = null;
          requirementsSavedPending = false;
          _showPhoneEditor = false;
          editor.clear();
          dirty = false;
        });
      }
    }
    _updateTools(() => _tabs.remove(path));
  }

  Widget _fileTabs() {
    final paths = _tabs.toList();
    return GlassTabStrip(
      tabs: [
        for (final path in paths)
          GlassTab(
            key: ValueKey('automation-tab-$path'),
            title: '${p.posix.basename(path)}${path == _path && dirty ? ' •' : ''}',
            tooltip: path,
          ),
      ],
      activeIndex: paths.indexOf(_path!),
      onSelect: (i) {
        if (_ready && _path != paths[i]) unawaited(_read(paths[i]));
      },
      onClose: busy ? null : (i) => unawaited(_closeTab(paths[i])),
    );
  }

  _AutomationSearch _searchSource(bool Function() valid) {
    final id = project!.id;
    return _AutomationSearch(_paths, (name) async {
      if (!valid()) throw EditorIssue.changed;
      final result = await widget.service.readFile(id, name);
      if (!valid() || result.path != name) throw EditorIssue.changed;
      return result.text;
    });
  }

  Future<void> _quickOpen() async {
    if (!_ready) return;
    final token = request, tree = revision;
    bool valid() => _ready && token == request && tree == revision;
    final source = _searchSource(valid);
    final initial = [for (final tab in _tabs) '${source.root}/$tab'];
    final selected = await _dialog<String>((_) => QuickOpen(project: source, initial: initial, expanded: const []));
    if (selected == null || !valid()) return;
    final path = source.paths.relative(selected, from: source.root);
    if (path != _path) {
      await _read(path);
    } else {
      _updateTools(() => _showPhoneEditor = true);
    }
  }

  AnsibleCodeEditorState? get _code => _maskedKey.currentState ?? _editorKey.currentState;

  Future<void> _searchFiles() async {
    if (!_ready) return;
    final token = request, id = project!.id, tree = revision;
    bool valid() => _ready && token == request && project!.id == id && tree == revision;
    final source = _searchSource(valid);
    final drafts = {if (_path case final path?) '${source.root}/$path': maskAutomationPasswords(editor.text)};
    final hit = await _dialog<ProjectMatch>((_) => ProjectSearch(project: source, drafts: drafts));
    if (hit == null || !valid()) return;
    final path = source.paths.relative(hit.path, from: source.root);
    if (path != _path) await _read(path);
    if (!_ready || project!.id != id || path != _path) return;
    _updateTools(() {
      _showPhoneEditor = true;
      _preview = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_ready || project!.id != id || path != _path || hit.offset > editor.text.length) return;
      if (maskAutomationPasswords(editor.text).startsWith(hit.matched, hit.offset)) {
        _code?.jump(hit.offset, end: hit.offset + hit.matched.length);
      }
    });
  }

  List<_Tool> _ansibleTools() {
    final l = context.l10n;
    final jobs = ref.read(automationJobServiceProvider);
    final runners = ref.read(automationRunnerServiceProvider);
    return [
      if (jobs != null) (id: 'run', label: l.automationRun, icon: Icons.play_arrow, invoke: () => _run(jobs)),
      if (runners != null)
        (
          id: 'runners',
          label: l.automationRunners,
          icon: Icons.settings_ethernet,
          invoke: () => _dialog<void>((_) => AutomationRunnersDialog(scope: widget.scope, service: runners)),
        ),
      if (widget.service case final AutomationSourceInventoryService service)
        (
          id: 'inventory',
          label: l.automationInventorySources,
          icon: Icons.playlist_add_check,
          invoke: () => _inventory(service),
        ),
      if (widget.service case final AutomationDependencyService service)
        (
          id: 'dependencies',
          label: l.automationDependencyTitle,
          icon: Icons.extension_outlined,
          invoke: () => _dependencies(service),
        ),
    ];
  }

  void _publishRail(bool Function() valid) {
    final rail = ref.watch(_railProvider);
    final l = context.l10n;
    // Text edits rebuild the workspace. Publish only when the command context changes.
    final snapshot = (rail, l, workspacePage, project?.id, project?.revision, project?.readOnly, revision, request);
    if (_railSnapshot == snapshot) return;
    _railSnapshot = snapshot;
    final tools = <_Tool>[
      if (workspacePage == 0 && project?.readOnly == false && revision != null) ...[
        (id: 'palette', label: l.editorCommands, icon: Icons.more_horiz, invoke: _palette),
        (id: 'quick', label: l.editorQuick, icon: Icons.manage_search, invoke: _quickOpen),
        (id: 'search', label: l.editorSearchFiles, icon: Icons.search, invoke: _searchFiles),
        ..._ansibleTools(),
      ],
    ];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!current || ref.read(_railProvider) != rail) return;
      rail.value = [
        for (final tool in tools)
          (
            id: tool.id,
            label: tool.label,
            icon: tool.icon,
            invoke: () {
              if (workspacePage == 0 && valid()) tool.invoke();
            },
          ),
      ];
    });
  }

  WorkspaceEditorActions _editorActions() {
    final source =
        _path != null && (!_phoneWorkspace || _showPhoneEditor) && (editorLanguage(_path!) != 'markdown' || !_preview);
    return WorkspaceEditorActions(
      enabled: _ready,
      source: source ? () => _code : null,
      openPalette: _palette,
      splitOpen: _splitOpen,
      split: _path == null ? null : () => _updateTools(() => _splitOpen = !_splitOpen),
      createFile: () => _newFile(),
      refresh: _refreshTree,
      quick: _quickOpen,
      search: _searchFiles,
      save: dirty ? _save : null,
      compare: file != null && editor.text != file!.text ? _compareSaved : null,
    );
  }

  // Refresh the tree only. Reloading a file has its own discard confirmation.
  Future<void> _refreshTree() async {
    if (!_ready) return;
    final id = project!.id, token = ++request;
    bool valid() => current && request == token && project?.id == id;
    _updateTools(() {
      busy = true;
      error = null;
    });
    try {
      final latest = await widget.service.files(id);
      if (valid()) _updateTools(() => revision = latest);
    } catch (failure) {
      if (valid()) _updateTools(() => error = failure);
    } finally {
      if (valid()) _updateTools(() => busy = false);
    }
  }

  Future<void> _compareSaved() async {
    final original = file;
    if (!_ready || original == null) return;
    // A comparison can stay open past the reveal timeout. Always mask both sides.
    final before = maskAutomationPasswords(original.text);
    final after = maskAutomationPasswords(editor.text);
    await _dialog<void>(
      (ctx) => GlassDialog(
        title: ctx.l10n.editorCompare,
        width: 800,
        content: SizedBox(
          height: 480,
          child: TextChanges(before: before, after: after, caption: original.path),
        ),
        secondaryActions: [GlassButton(label: ctx.l10n.commonClose, onPressed: () => closeDialog<void>(ctx))],
      ),
    );
  }

  Future<void> _palette() async {
    if (!_ready) return;
    final token = request, state = _code;
    final l = context.l10n;
    final palette = EditorCommandList(l, ref.read(editorCommandsProvider));
    _editorActions().populate(palette);
    _view.populate(palette, _updateTools);
    for (final tool in _ansibleTools()) {
      palette.add(tool.label, tool.invoke, 'Ansible');
    }
    final action = await _dialog<VoidCallback>((_) => EditorPicker(l.editorCommands, palette.choices));
    if (_ready && token == request && state == _code) action?.call();
  }
}
