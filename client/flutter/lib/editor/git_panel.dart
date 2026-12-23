import 'dart:async';

import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/editor/editor_toolbar_button.dart';
import 'package:consolecrypt/editor/git_diff.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/editor/project_git.dart';
import 'package:material_ui/material_ui.dart';

enum _View { changes, branches, history }

// RSCode SCM's resource groups, input and history adapted to a Flutter workspace.
// The panel owns its selection and message only for the current project.
class GitPanel extends StatefulWidget {
  const GitPanel({
    required this.git,
    required this.title,
    required this.dirty,
    required this.active,
    required this.onWorktreeChanged,
    this.branchesFirst = false,
    super.key,
  });
  final ProjectGit git;
  final String title;
  final bool dirty, branchesFirst;
  final bool Function() active;
  final Future<bool> Function() onWorktreeChanged;
  @override
  State<GitPanel> createState() => _GitPanelState();
}

class _GitPanelState extends State<GitPanel> {
  final message = TextEditingController();
  late _View view;
  GitStatus? status;
  ProjectBranches? branches;
  List<GitCommit> history = [];
  String? error, notice, caption;
  String preview = '';
  List<DiffLine> patch = [];
  Object? selected;
  bool busy = false, writing = false;
  bool get current => mounted && widget.active();

  @override
  void initState() {
    super.initState();
    view = widget.branchesFirst ? _View.branches : _View.changes;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (current) unawaited(_load());
    });
  }

  @override
  void dispose() {
    message.dispose();
    super.dispose();
  }

  String _describe(Object e) {
    final l = context.l10n;
    if (e == EditorIssue.gitMissing) return l.editorGitMissing;
    if (e == EditorIssue.unsupported) return l.editorUnsupported;
    if (e == EditorIssue.binaryFile) return l.editorBinaryFile;
    if (e == EditorIssue.invalidUtf8) return l.editorInvalidUtf8;
    if (e == EditorIssue.editLimit) return l.editorEditLimit;
    if (e == EditorIssue.outside) return l.editorOutside;
    return switch (e is GitIssue ? e.code : '') {
      'missing' => l.editorGitMissing,
      'noRepo' => l.editorNoGit,
      'identity' => l.editorGitIdentity,
      'auth' => l.editorGitAuth,
      'upstream' => l.editorGitUpstream,
      'diverged' => l.editorGitDiverged,
      'conflict' => l.editorGitConflict,
      'branch' => l.editorGitBranchError,
      'encoding' => l.editorGitEncoding,
      'changed' => l.editorGitChanged,
      _ => l.editorGitFailed,
    };
  }

  void _clear() {
    selected = null;
    caption = null;
    preview = '';
    patch = [];
  }

  Future<void> _refresh() async {
    _clear();
    branches = null;
    history = [];
    status = null;
    final state = GitStatus.parse(await widget.git.run(GitAction.status));
    if (!current) return;
    status = state;
    if (view == _View.branches) branches = await widget.git.project.branches();
    if (view == _View.history && !state.unborn) history = parseGitHistory(await widget.git.run(GitAction.history));
  }

  Future<void> _perform(Future<void> Function() work, {bool write = false}) async {
    if (!current || busy) return;
    setState(() {
      busy = true;
      writing = write;
      error = null;
      notice = null;
    });
    try {
      await work();
    } catch (e) {
      if (current) {
        final problem = _describe(e);
        if (write) {
          try {
            await _refresh();
          } catch (_) {
            /* Keep the original operation error. */
          }
        }
        error = problem;
      }
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          writing = false;
        });
      }
    }
  }

  Future<void> _load([_View? target]) => _perform(() async {
    if (target != null) view = target;
    await _refresh();
  });

  Future<void> _inspect(Object item, String label, Future<String> Function() read) => _perform(() async {
    selected = item;
    caption = label;
    preview = '';
    patch = [];
    final text = await read();
    if (current && selected == item) {
      preview = text;
      patch = parseGitDiff(text, untracked: item is GitFile && item.code == '?');
    }
  });

  Future<void> _discard(GitFile file, int line) async {
    if (!current || busy || widget.dirty || selected != file || status == null) return;
    final l = context.l10n;
    final start = patch.indexWhere((row) => row.block == line);
    if (start == -1) return;
    final changes = patch
        .skip(start)
        .takeWhile((row) => (row.before == null) != (row.after == null) || row.text.startsWith('\\'))
        .toList();
    final original = preview;
    final snapshot = status!;
    final ok = await showConfirmDialog(
      context,
      title: l.editorGitDiscardBlock,
      message: [file.path, l.editorGitDiscardHint].join('\n'),
      confirmLabel: l.editorGitDiscardBlock,
      secure: true,
      extra: SizedBox(
        height: (changes.length * 32.0).clamp(64.0, 180.0),
        child: GitDiffView(rows: changes, discard: null),
      ),
      destructive: true,
    );
    if (!ok || !current || widget.dirty || selected != file || preview != original || status != snapshot) return;
    await _perform(() async {
      if (await widget.git.run(GitAction.status) != snapshot.raw) throw const GitIssue('changed');
      if (!current || widget.dirty) return;
      await widget.git.discardBlock(file, original, line);
      if (!current) return;
      final loaded = await widget.onWorktreeChanged();
      if (!current) return;
      await _refresh();
      if (!current) return;
      notice = loaded ? l.editorGitDone : l.editorGitReload;
      if (status!.files.contains(file)) {
        final next = await widget.git.preview(file);
        if (!current) return;
        selected = file;
        caption = file.path;
        preview = next;
        patch = parseGitDiff(next);
      }
    }, write: true);
  }

  Future<void> _update(GitAction action, {String value = '', String? confirm, String? detail}) async {
    if (busy || !current || status == null) return;
    final l = context.l10n;
    final worktree = const {GitAction.switchBranch, GitAction.track, GitAction.create, GitAction.pull}.contains(action);
    if (worktree && widget.dirty) {
      setState(() => error = l.editorGitDraft);
      return;
    }
    if (confirm != null) {
      final ok = await showConfirmDialog(
        context,
        title: confirm,
        message: [widget.title, status!.branch, detail ?? value].where((s) => s.isNotEmpty).join('\n'),
        confirmLabel: confirm,
      );
      if (!ok || !current) return;
    }
    await _perform(() async {
      if (confirm != null && await widget.git.run(GitAction.status) != status!.raw) {
        throw const GitIssue('changed');
      }
      if (!current) return;
      await widget.git.run(action, value);
      if (!current) return;
      if (action == GitAction.commit) message.clear();
      final reloaded = !worktree || await widget.onWorktreeChanged();
      if (!current) return;
      await _refresh();
      notice = reloaded ? l.editorGitDone : l.editorGitReload;
    }, write: true);
  }

  Future<void> _newBranch() async {
    final l = context.l10n;
    final value = await showTextInputDialog(context, title: l.editorGitNewBranch, label: l.commonName);
    if (current && value != null && value.trim().isNotEmpty) {
      await _update(GitAction.create, value: value.trim());
    }
  }

  Widget _bar() {
    final l = context.l10n;
    final state = status;
    final disabled = busy || state == null;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final (section, label) in [
          (_View.changes, l.editorGitChanges),
          (_View.branches, l.editorBranches),
          (_View.history, l.editorGitHistory),
        ])
          GlassButton(
            key: ValueKey('git-tab-${section.name}'),
            style: section == view ? GlassButtonStyle.prominent : GlassButtonStyle.plain,
            label: label,
            onPressed: busy ? null : () => _load(section),
          ),
        const SizedBox(width: 6),
        GlassButton(
          label: l.editorGitFetch,
          icon: Icons.cloud_download_outlined,
          onPressed: disabled ? null : () => _update(GitAction.fetch),
        ),
        GlassButton(
          label: l.editorGitPull,
          icon: Icons.south,
          onPressed: disabled || widget.dirty || state.detached
              ? null
              : () => _update(GitAction.pull, confirm: l.editorGitPull, detail: l.editorGitConfirmPull),
        ),
        GlassButton(
          label: l.editorGitPush,
          icon: Icons.north,
          onPressed: disabled || state.unborn || state.detached
              ? null
              : () => state.tracking
                    ? _update(GitAction.push, confirm: l.editorGitPush, detail: l.editorGitConfirmPush)
                    : _update(GitAction.publish, confirm: l.editorGitPush, detail: l.editorGitPublish),
        ),
        EditorToolbarButton(tooltip: l.sftpRefresh, icon: Icons.refresh, onPressed: busy ? null : _load),
      ],
    );
  }

  Widget _changes() {
    final l = context.l10n;
    final state = status!;
    final rows = <Object>[];
    for (final group in GitGroup.values) {
      final items = state.files.where((f) => f.group == group);
      if (items.isNotEmpty) rows.addAll([group, ...items]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GlassField(
          controller: message,
          placeholder: l.editorGitMessage,
          enabled: !busy,
          fieldKey: const ValueKey('git-message'),
          maxLines: 2,
        ),
        const SizedBox(height: 6),
        ValueListenableBuilder(
          valueListenable: message,
          builder: (context, value, _) => GlassButton(
            key: const ValueKey('git-commit'),
            label: l.editorGitCommit,
            icon: Icons.check,
            expand: true,
            onPressed: !busy && state.canCommit && value.text.trim().isNotEmpty
                ? () => _update(
                    GitAction.commit,
                    value: value.text,
                    confirm: l.editorGitCommit,
                    detail: '${l.editorGitConfirmCommit}\n${value.text}',
                  )
                : null,
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: rows.isEmpty
              ? Center(child: Text(l.editorGitClean))
              : ListView.builder(
                  itemCount: rows.length,
                  itemBuilder: (context, index) {
                    final row = rows[index];
                    if (row is GitGroup) {
                      final label = switch (row) {
                        GitGroup.conflicts => l.editorGitConflicts,
                        GitGroup.staged => l.editorGitStaged,
                        GitGroup.working => l.editorGitWorking,
                      };
                      return _heading('$label · ${state.files.where((f) => f.group == row).length}');
                    }
                    final item = row as GitFile;
                    final staged = item.group == GitGroup.staged;
                    return _row(
                      item,
                      item.path,
                      () => _inspect(item, item.path, () => widget.git.preview(item)),
                      prefix: item.code,
                      action: EditorToolbarButton(
                        icon: staged ? Icons.remove : Icons.add,
                        tooltip: staged ? l.editorGitUnstage : l.editorGitStage,
                        onPressed: busy
                            ? null
                            : () => _update(staged ? GitAction.unstage : GitAction.stage, value: item.path),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _heading(String title) => Padding(
    padding: const EdgeInsets.fromLTRB(8, 12, 4, 6),
    child: Text(title, style: GlassTokens.of(context).typography.bodyEmph),
  );

  Widget _row(Object item, String title, VoidCallback? open, {String? prefix, String? subtitle, Widget? action}) {
    final theme = Theme.of(context);
    return Material(
      color: item == selected ? theme.colorScheme.primary.withValues(alpha: .14) : Colors.transparent,
      child: InkWell(
        onTap: busy ? null : open,
        child: Padding(
          padding: const EdgeInsetsDirectional.only(start: 8),
          child: Row(
            children: [
              if (prefix != null)
                SizedBox(
                  width: 25,
                  child: Text(
                    prefix,
                    style: TextStyle(
                      fontFamily: AppPlatform.monospaceFamily,
                      color: prefix == 'D' ? theme.colorScheme.error : theme.colorScheme.primary,
                    ),
                  ),
                ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 7),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Tooltip(
                        message: title,
                        child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                      if (subtitle != null)
                        Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodySmall),
                    ],
                  ),
                ),
              ),
              ?action,
            ],
          ),
        ),
      ),
    );
  }

  Widget _branches() {
    final l = context.l10n;
    final refs = branches;
    if (refs == null) return const SizedBox.shrink();
    Widget branch(String name, bool remote) {
      final checked = !remote && name == refs.current;
      final label = remote ? l.editorGitTrack : l.editorGitSwitch;
      final open = busy || widget.dirty || checked
          ? null
          : () => _update(remote ? GitAction.track : GitAction.switchBranch, value: name, confirm: label);
      return _row(
        name,
        name,
        open,
        action: checked
            ? const Padding(padding: EdgeInsets.all(8), child: Icon(Icons.check, size: 16))
            : EditorToolbarButton(icon: Icons.call_split, tooltip: label, onPressed: open),
      );
    }

    return ListView(
      children: [
        GlassButton(
          label: l.editorGitNewBranch,
          icon: Icons.add,
          onPressed: busy || widget.dirty || status!.unborn ? null : _newBranch,
        ),
        for (final (remote, names) in [(false, refs.local), (true, refs.remote)])
          if (names.isNotEmpty) ...[
            _heading(remote ? l.editorRemote : l.editorLocal),
            for (final name in names) branch(name, remote),
          ],
      ],
    );
  }

  Widget _history() {
    if (history.isEmpty) return Center(child: Text(context.l10n.editorGitEmpty));
    return ListView.builder(
      itemCount: history.length,
      itemBuilder: (context, i) {
        final item = history[i];
        final short = item.id.substring(0, 8);
        return _row(
          item,
          item.subject,
          () => _inspect(item, '$short · ${item.subject}', () => widget.git.run(GitAction.show, item.id)),
          subtitle: '$short · ${item.author} · ${item.date} ${item.refs}',
        );
      },
    );
  }

  Widget _patch(bool compact) {
    final l = context.l10n;
    final file = selected;
    if (caption == null) {
      return Center(
        child: Padding(padding: const EdgeInsets.all(16), child: Text(l.editorGitSelect)),
      );
    }
    return Column(
      children: [
        Row(
          children: [
            if (compact)
              EditorToolbarButton(
                tooltip: l.commonBack,
                icon: Icons.arrow_back,
                onPressed: busy ? null : () => setState(_clear),
              ),
            Expanded(child: SelectableText(caption!, style: GlassTokens.of(context).typography.bodyEmph, maxLines: 2)),
          ],
        ),
        const Divider(),
        Expanded(
          child: GitDiffView(
            key: ValueKey(file),
            rows: patch,
            discard: !busy && !widget.dirty && file is GitFile && file.group == GitGroup.working && file.code == 'M'
                ? (line) => _discard(file, line)
                : null,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final state = status;
    return PopScope(
      canPop: !writing,
      child: GlassDialog(
        width: 1000,
        title: 'Git · ${widget.title}', // l10n-ignore: Git
        icon: Icons.account_tree_outlined,
        titleAction: state == null
            ? null
            : Tooltip(
                message: state.branch,
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Text(state.branch.replaceFirst('...', ' → '), maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ),
        content: SizedBox(
          height: 590,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _bar(),
              const SizedBox(height: 8),
              if (busy) const LinearProgressIndicator(minHeight: 2) else const Divider(height: 2),
              if (widget.dirty) Text(l.editorGitDraft),
              if (error != null)
                Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error))
              else if (notice != null)
                Text(notice!),
              const SizedBox(height: 8),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, box) {
                    if (state == null) return const SizedBox.shrink();
                    final list = switch (view) {
                      _View.changes => _changes(),
                      _View.branches => _branches(),
                      _View.history => _history(),
                    };
                    if (view == _View.branches) return list;
                    if (box.maxWidth < 660) return caption == null ? list : _patch(true);
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(width: box.maxWidth * .37, child: list),
                        const VerticalDivider(width: 24),
                        Expanded(child: _patch(false)),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
        secondaryActions: [
          GlassButton.plain(label: l.commonClose, onPressed: writing ? null : () => closeDialog<void>(context)),
        ],
      ),
    );
  }
}
