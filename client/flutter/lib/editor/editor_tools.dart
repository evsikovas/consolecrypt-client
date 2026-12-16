part of 'editor_screen.dart';

extension _WorkspaceTools on _EditorScreenState {
  bool _visible(_Document doc) =>
      selected?.active == doc || selected?.beside == doc && folders.any((f) => f.documents.contains(doc));

  Future<void> _search(_Folder folder) => _run(() async {
    final match = await showAppDialog<ProjectMatch>(
      context,
      builder: (_) => ProjectSearch(
        project: folder.project,
        drafts: {
          for (final d in folder.documents)
            if (folder.matches(d.files)) d.source.path: d.controller.text,
        },
      ),
    );
    if (match == null || !mounted || selected != folder || _resumeKey == null) return;
    await _open(folder, match.path);
    if (!mounted || selected != folder || _resumeKey == null) return;
    final doc = folder.active!;
    bool matches() =>
        match.offset <= doc.controller.text.length && doc.controller.text.startsWith(match.matched, match.offset);
    if (!matches()) throw EditorIssue.changed;
    _updateTools(() => doc.markdownPreview = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && selected?.active == doc && matches()) {
        doc.editorKey.currentState?.jump(match.offset, end: match.offset + match.matched.length);
      }
    });
  });

  String _location(_Document d) {
    final files = d.files;
    return files is SshProject ? '${files.host.name} · ${d.source.path}' : d.source.path;
  }

  Future<void> _split(_Folder folder, _Document doc) => _run(() async {
    final items = <EditorChoice<_Document>>[
      for (final f in folders)
        for (final d in f.documents)
          if (d != doc) (name: d.name, detail: _location(d), value: d),
    ];
    if (items.isEmpty) {
      final path = await showAppDialog<String>(
        context,
        builder: (_) => QuickOpen(project: folder.project, initial: const [], expanded: folder.expanded.toList()),
      );
      if (!mounted || selected?.active != doc || _resumeKey == null || path == null) return;
      if (folder.findDocument(folder.project, path) == doc) return;
      final other = _Document(folder.project, await folder.project.read(path));
      if (!mounted || _resumeKey == null || selected?.active != doc) {
        other.dispose();
        return;
      }
      _updateTools(() {
        folder.documents.add(other);
        folder.beside = other;
      });
      return;
    }
    final other = await pickEditorItem(context, context.l10n.editorSplit, items);
    if (mounted && _resumeKey != null && other != null && selected?.active == doc) {
      _updateTools(() => folder.beside = other);
    }
  });

  Widget _side(_Folder folder, _Document other, AppLocalizations l) {
    void save() {
      if (other.dirty) unawaited(_run(() => _writeDocument(other)));
    }

    return CallbackShortcuts(
      bindings: {?ref.watch(editorCommandsProvider)[AppCommandId.editorSave]?.keyboardActivator: save},
      child: Column(
        children: [
          SizedBox(
            height: 36,
            child: Row(
              children: [
                const SizedBox(width: 12),
                Expanded(
                  child: Tooltip(
                    message: _location(other),
                    child: Text(
                      '${other.dirty ? '• ' : ''}${_location(other)}',
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                ),
                EditorToolbarButton(
                  icon: Icons.save_outlined,
                  tooltip: l.commonSave,
                  onPressed: busy || !other.dirty ? null : save,
                ),
                EditorToolbarButton(
                  icon: Icons.close,
                  tooltip: l.editorUnsplit,
                  onPressed: () => _updateTools(() => folder.beside = null),
                ),
              ],
            ),
          ),
          Expanded(child: _editor(folder, other, l, side: true)),
        ],
      ),
    );
  }

  Widget _crumbs(_Folder folder, _Document doc) {
    final paths = folder.project.paths, root = folder.project.root;
    final dirs = paths.split(paths.relative(paths.dirname(doc.source.path), from: root));
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: true,
      child: Row(
        children: [
          for (var i = 0; i < dirs.length; i++) ...[
            TextButton(
              onPressed: busy ? null : () => _quick(folder, paths.joinAll([root, ...dirs.take(i + 1)])),
              child: Text(dirs[i]),
            ),
            const Icon(Icons.chevron_right, size: 14),
          ],
          Text(doc.name),
        ],
      ),
    );
  }

  void _rememberVersion(_Document doc, String value) {
    final key = _resumeKey;
    if (key == null) return;
    final bytes = utf8.encode(value);
    try {
      final box = DartAesGcm.with256bits().encryptSync(bytes, secretKeyData: key);
      doc.versions.insert(0, (at: DateTime.now(), box: box));
      var size = 0;
      doc.versions.retainWhere((v) => (size += v.box.cipherText.length + 32) <= 8 * 1024 * 1024);
      if (doc.versions.length > 8) doc.versions.length = 8;
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  void _restoreDraft(_Document doc, String expected, String value, ProjectText? external) {
    if (!mounted || _resumeKey == null || !_visible(doc)) return;
    if (doc.controller.text != expected) throw EditorIssue.changed;
    final source = external ?? doc.source;
    if (value.contains('\u0000') || source.encode(value).length > editorFileLimit) throw EditorIssue.unsupported;
    if (expected != value) _rememberVersion(doc, expected);
    doc.cancelAutoSave();
    _updateTools(() {
      if (external != null) {
        doc.source = external;
        doc.saved = external.text;
      }
      doc.controller.value = TextEditingValue(text: value, selection: const TextSelection.collapsed(offset: 0));
      doc.dirty = doc.pendingCreation || value != doc.saved;
      doc.manualSave = doc.dirty;
      doc.aiDraft = false;
      doc.beforeAi = null;
    });
  }

  Future<void> _review(_Document doc, {bool history = false}) => _run(() async {
    final l = context.l10n;
    final after = doc.controller.text;
    late String before;
    if (history) {
      if (doc.versions.isEmpty) {
        showSnack(context, l.editorEmptyHistory);
        return;
      }
      final version = await pickEditorItem<SecretBox>(context, l.editorHistory, [
        for (final v in doc.versions)
          (name: v.at.toLocal().toString().split('.').first, detail: doc.name, value: v.box),
      ]);
      if (version == null || !mounted || _resumeKey == null || !_visible(doc)) return;
      final bytes = DartAesGcm.with256bits().decryptSync(version, secretKeyData: _resumeKey!);
      try {
        before = utf8.decode(bytes);
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
    } else {
      final head = await doc.files.head(doc.source.path);
      if (!mounted || _resumeKey == null || !_visible(doc)) return;
      if (head == null) {
        showSnack(context, l.editorNoHead);
        return;
      }
      before = head.text;
    }
    if (!mounted || _resumeKey == null || !_visible(doc)) return;
    final restore = await showAppDialog<bool>(
      context,
      builder: (ctx) => GlassDialog(
        title: history ? l.editorHistory : l.editorCompareHead,
        width: 800,
        content: SizedBox(
          height: 480,
          child: TextChanges(before: before, after: after, caption: doc.source.path),
        ),
        primaryAction: GlassButton(label: l.commonClose, onPressed: () => closeDialog<bool>(ctx)),
        secondaryActions: [
          if (history) GlassButton(label: l.editorRestoreDraft, onPressed: () => closeDialog(ctx, true)),
        ],
      ),
    );
    if (restore == true) _restoreDraft(doc, after, before, null);
  });

  Future<void> _loadExtension() => _run(() async {
    final path = await getDirectoryPath();
    if (path == null || !mounted || _resumeKey == null) return;
    final data = await EditorExtension.load(path);
    if (!mounted || _resumeKey == null) return;
    if (data == null) {
      showSnack(context, context.l10n.editorExtensionError, error: true);
      return;
    }
    _updateTools(() => extensionData = data);
    showSnack(context, p.basename(path));
  });

  Map<AppCommandId, VoidCallback> _editingActions(AnsibleCodeEditorState editor) {
    final buffer = editor.document;
    return {
      AppCommandId.editorFind: editor.find,
      AppCommandId.editorReplace: () => editor.find(FindMode.replace),
      AppCommandId.editorLine: () => editor.find(FindMode.line),
      AppCommandId.editorComplete: editor.suggest,
      AppCommandId.editorNextMatch: buffer.selectNext,
      AppCommandId.editorMoveUp: () => buffer.lines(-1),
      AppCommandId.editorMoveDown: () => buffer.lines(1),
      AppCommandId.editorCopyUp: () => buffer.lines(-1, duplicate: true),
      AppCommandId.editorCopyDown: () => buffer.lines(1, duplicate: true),
      if (commentMarker(buffer.display.language) case final marker?)
        AppCommandId.editorComment: () => buffer.comment(marker),
      AppCommandId.editorToggleFold: buffer.foldCurrent,
    };
  }

  Future<void> _commands(_Folder? folder) async {
    final l = context.l10n;
    final doc = folder?.active;
    final editor = doc?.editorKey.currentState;
    final commands = ref.read(editorCommandsProvider);
    final choices = <EditorChoice<VoidCallback>>[];
    void add(String name, VoidCallback action, [String detail = '']) =>
        choices.add((name: name, detail: detail, value: action));
    void command(AppCommandId id, VoidCallback action) {
      final item = commands[id]!;
      add(item.label(l), action, item.shortcutLabel);
    }

    if (folder != null) {
      command(AppCommandId.editorSearchFiles, () => _search(folder));
      command(AppCommandId.editorQuick, () => _quick(folder));
      if (doc != null) {
        command(AppCommandId.editorSplit, () => _split(folder, doc));
        if (folder.beside != null) add(l.editorUnsplit, () => _updateTools(() => folder.beside = null));
        if (doc.dirty) {
          command(AppCommandId.editorSave, () => _save(folder));
          command(AppCommandId.editorCompare, () => _run(() => _compare(doc)));
        }
        add(l.editorCompareHead, () => _review(doc));
        add(l.editorHistory, () => _review(doc, history: true));
        if (editor != null && (editorLanguage(doc.name) != 'markdown' || !doc.markdownPreview)) {
          _editingActions(editor).forEach(command);
          add(l.editorSnippet, () => editor.suggest(snippetsOnly: true));
          add(l.editorFoldAll, editor.document.collapseAll);
          add(l.editorExpandAll, editor.document.expandAll);
        }
      }
      add(l.editorNew, () => _newFile(folder));
      add(l.sftpRefresh, () => _refresh(folder));
      add('Git · ${l.editorGitChanges}', () => _git(folder)); // l10n-ignore: Git
      add(l.editorBranches, () => _git(folder, branchesFirst: true));
    }
    add(l.editorOpen, _project);
    add(l.editorOpenSsh, _remoteProject);
    add(l.editorMinimap, () => _updateTools(() => minimap = !minimap), minimap ? '✓' : '');
    add(l.editorSticky, () => _updateTools(() => sticky = !sticky), sticky ? '✓' : '');
    add(l.editorGuides, () => _updateTools(() => guides = !guides), guides ? '✓' : '');
    add(l.editorExtension, _loadExtension);
    if (extensionData != null) add(l.editorUnload, () => _updateTools(() => extensionData = null));
    final action = await pickEditorItem(context, l.editorCommands, choices);
    if (mounted &&
        selected == folder &&
        selected?.active == doc &&
        _resumeKey != null &&
        !busy &&
        editor == doc?.editorKey.currentState) {
      action?.call();
    }
  }
}
