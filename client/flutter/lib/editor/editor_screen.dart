import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:consolecrypt/app/commands.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/automation/ansible_code_editor.dart';
import 'package:consolecrypt/core/bridge/mapping.dart' show hostFromJson, hostToJson;
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/settings.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/util/formatting.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/core/widgets/native_drag_drop.dart';
import 'package:consolecrypt/core/widgets/sudo_password_dialog.dart';
import 'package:consolecrypt/editor/editor_ai.dart';
import 'package:consolecrypt/editor/editor_extensions.dart';
import 'package:consolecrypt/editor/editor_language.dart';
import 'package:consolecrypt/editor/editor_picker.dart';
import 'package:consolecrypt/editor/editor_resume.dart';
import 'package:consolecrypt/editor/editor_sftp_requests.dart';
import 'package:consolecrypt/editor/editor_toolbar_button.dart';
import 'package:consolecrypt/editor/git_panel.dart';
import 'package:consolecrypt/editor/large_file_viewer.dart';
import 'package:consolecrypt/editor/merge_editor.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/editor/project_git.dart';
import 'package:consolecrypt/editor/project_move_dialog.dart';
import 'package:consolecrypt/editor/project_search.dart';
import 'package:consolecrypt/editor/project_terminal.dart';
import 'package:consolecrypt/editor/project_tree.dart';
import 'package:consolecrypt/editor/quick_open.dart';
import 'package:consolecrypt/editor/ssh_folder_picker.dart';
import 'package:consolecrypt/editor/ssh_project.dart';
import 'package:consolecrypt/editor/text_changes.dart';
import 'package:consolecrypt/editor/workspace_code_editor.dart';
import 'package:consolecrypt/editor/workspace_editor_toolbar.dart';
import 'package:consolecrypt/hosts/host_picker.dart';
import 'package:consolecrypt/sftp/sftp_providers.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

part 'editor_tools.dart';
part 'editor_workspace_state.dart';

final editorGitProvider = Provider<ProjectGit Function(ProjectFiles)>((ref) => ProjectGit.new);

final editorFolderPickerProvider = Provider<Future<String?> Function()>(
  (ref) =>
      () => getDirectoryPath(canCreateDirectories: true),
);

class _Document {
  _Document(this.files, this.source, {this.viewSize})
    : controller = TextEditingController(text: source.text),
      saved = source.text;
  final int? viewSize;
  bool get readOnly => viewSize != null;
  ProjectFiles files;
  ProjectText source;
  String get name => files.paths.basename(source.path);
  final editorKey = GlobalKey<AnsibleCodeEditorState>();
  final TextEditingController controller;
  String saved;
  final versions = <({DateTime at, SecretBox box})>[];
  bool manualSave = false;
  bool dirty = false;
  bool pendingCreation = false;
  bool aiDraft = false;
  // Session-only baseline. Never overwrite pre-existing unsaved work on review.
  String? beforeAi;
  bool markdownPreview = true;
  Timer? autoSaveTimer;
  bool autoSaveDue = false;

  void cancelAutoSave() {
    autoSaveTimer?.cancel();
    autoSaveTimer = null;
    autoSaveDue = false;
  }

  void dispose() {
    cancelAutoSave();
    controller.dispose();
  }
}

class _Folder {
  _Folder(this.project) : branches = project.branches();
  final ProjectFiles project;
  final chatHistory = EditorChatHistory();
  final documents = <_Document>[];
  final expanded = <String>{};
  _Document? active, beside;
  int revision = 0;
  ProjectChange? change;
  bool showTree = true;
  Future<ProjectBranches?> branches;

  String get name {
    final basename = project.paths.basename(project.root);
    return basename.isEmpty ? project.root : basename;
  }

  _Document? findDocument(ProjectFiles files, String path) =>
      documents.where((doc) => _sameHost(doc.files, files) && files.paths.equals(doc.source.path, path)).firstOrNull;

  bool matches(ProjectFiles other) => _sameHost(project, other) && project.paths.equals(project.root, other.root);

  void dispose() {
    for (final doc in documents) {
      doc.dispose();
    }
    unawaited(project.close());
  }
}

bool _sameHost(ProjectFiles a, ProjectFiles b) =>
    a is SshProject ? b is SshProject && a.host.id == b.host.id : b is! SshProject;

String _errorMessage(AppLocalizations l, Object error) => switch (error) {
  AppException() => errorMessage(l, error),
  PathExistsException(:final path) => l.errorReasonAlreadyExists(p.basename(path ?? '')),
  EditorIssue.invalidName => l.editorInvalidName,
  EditorIssue.changed => l.editorChanged,
  EditorIssue.unsupported => l.editorUnsupported,
  EditorIssue.binaryFile => l.editorBinaryFile,
  EditorIssue.invalidUtf8 => l.editorInvalidUtf8,
  EditorIssue.editLimit => l.editorEditLimit,
  EditorIssue.gitMissing => l.editorNoGitTool,
  EditorIssue.outside => l.editorOutside,
  EditorIssue.sudoUnavailable => l.editorSudoUnavailable,
  EditorIssue.sudoPolicyDenied => l.editorSudoPolicyDenied,
  _ => error.toString(),
};

class EditorScreen extends ConsumerStatefulWidget {
  const EditorScreen({super.key});
  @override
  ConsumerState<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends ConsumerState<EditorScreen> {
  late final EditorAiBinding _aiTarget;
  late final _captureAi = _captureEditorTurn;
  final folders = <_Folder>[];
  _Folder? selected;
  bool busy = false;
  final _view = EditorViewOptions();
  EditorExtension? extensionData;
  void _updateTools(VoidCallback update) => setState(update);
  double? _treeWidth;
  String? _dragLayout;
  final _terminalOverrides = [terminalTabsProvider.overrideWith(TerminalTabsController.new)];

  late final EditorResume resume;
  SecretKeyData? _resumeKey;
  Object? _resumeError;

  @override
  void initState() {
    super.initState();
    _aiTarget = ref.read(editorAiTargetProvider);
    resume = ref.read(editorResumeProvider);
    ref.listenManual(localSettingsProvider.select((s) => s.value?.editorAutoSaveDelay), (_, _) {
      for (final doc in folders.expand((folder) => folder.documents)) {
        _scheduleAutoSave(doc);
      }
    });
    ref.listenManual(editorSftpRequestsProvider, (_, requests) {
      if (requests.isNotEmpty) scheduleMicrotask(_handleSftpRequest);
    });
    ref.listenManual(editorCloseTabRequestsProvider, (_, _) {
      final folder = selected;
      final doc = folder?.active;
      if (folder != null && doc != null) unawaited(_close(folder, doc));
    });
    ref.listenManual(appStageProvider, (previous, next) {
      if (next != AppStage.unlocked) {
        for (final doc in folders.expand((folder) => folder.documents)) {
          doc.cancelAutoSave();
        }
        final key = _resumeKey;
        _resumeKey = null;
        if (key == null) return;
        try {
          if (next == AppStage.locked && ref.read(activeProfileProvider)?.id == resume.owner) {
            if (folders.isEmpty) {
              resume.clear();
            } else {
              resume.save(key, _workspaceSnapshot(folders, selected));
            }
          }
        } finally {
          key.destroy();
        }
      }
    });
    busy = true;
    unawaited(_restoreWorkspace());
  }

  Future<void> _restoreWorkspace() async {
    final profile = resume.owner;
    if (profile == null) return;
    SecretKeyData? key;
    try {
      final vault = ref.read(vaultServiceProvider);
      final bytes = await vault.editorResumeKey(profile, resume.nonce);
      key = SecretKeyData(bytes, overwriteWhenDestroyed: true);
      if (!mounted ||
          !vault.currentStatus.isUnlocked ||
          ref.read(activeProfileProvider)?.id != profile ||
          ref.read(appStageProvider) != AppStage.unlocked) {
        return;
      }
      final state = resume.open(key);
      if (state != null) {
        folders.addAll(_restoreFolders(state, ref));
        selected = _atIndex(folders, state['selected'] as int);
        resume.clear();
      }
      _resumeKey = key;
      key = null;
      _resumeError = null;
      for (final doc in folders.expand((folder) => folder.documents)) {
        _scheduleAutoSave(doc);
      }
    } catch (error) {
      if (mounted) _resumeError = error;
    } finally {
      key?.destroy();
      if (mounted) {
        setState(() => busy = false);
        _handleSftpRequest();
      }
    }
  }

  Future<void> _run(Future<void> Function() task) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await task();
    } catch (error) {
      if (mounted) showSnack(context, _errorMessage(context.l10n, error), error: true);
    } finally {
      if (mounted) {
        setState(() => busy = false);
        _handleSftpRequest();
        _saveDueDocument();
      }
    }
  }

  void _handleSftpRequest() {
    if (!mounted || busy || _resumeKey == null || ref.read(editorSftpRequestsProvider).isEmpty) return;
    final request = ref.read(editorSftpRequestsProvider.notifier).takeFirst();
    unawaited(
      _run(() async {
        final path = request.path;
        _Folder? target;
        for (final folder in folders) {
          final project = folder.project;
          if (project is! SshProject ||
              project.host.id != request.host.id ||
              !project.paths.isWithin(project.root, path)) {
            continue;
          }
          if (folder.findDocument(project, path) != null) {
            target = folder;
            break;
          }
          if (target == null || project.root.length > target.project.root.length) target = folder;
        }
        if (target == null) {
          final project = SshProject.resume(
            p.posix.dirname(path),
            request.host,
            ref.read(sftpServiceProvider),
            ref.read(sftpBrowserServiceProvider),
          );
          _openFolder(project);
          target = selected!;
        } else {
          setState(() => selected = target);
        }
        await _open(target, path);
      }),
    );
  }

  Future<bool> _discard(Iterable<_Document> docs) async {
    final names = docs.where((d) => d.dirty).map((d) => d.name).toList();
    if (names.isEmpty) return true;
    final l = context.l10n;
    return showConfirmDialog(
      context,
      title: l.editorUnsaved,
      message: names.join('\n'),
      confirmLabel: l.editorDiscard,
      destructive: true,
    );
  }

  void _refresh(_Folder folder) {
    setState(() {
      folder.revision++;
      folder.branches = folder.project.branches();
    });
  }

  Future<void> _project() => _run(() async {
    final path = await ref.read(editorFolderPickerProvider)();
    if (!mounted || path == null) return;
    final next = await ProjectFiles.open(path);
    _openFolder(next);
  });

  Future<void> _remoteProject() => _run(() async {
    final host = await showHostPicker(context, title: context.l10n.editorOpenSsh);
    if (!mounted || host == null) return;
    final sftp = ref.read(sftpServiceProvider), browser = ref.read(sftpBrowserServiceProvider);
    final session = await sftp.connect(host.id);
    var adopted = false;
    try {
      final home = await sftp.remoteHome(session);
      if (!mounted) return;
      final root = await showDialog<String>(
        context: context,
        builder: (_) => SshFolderPicker(host: host.name, home: home, session: session, browser: browser),
      );
      if (!mounted || root == null) return;
      final next = SshProject(root, host, session, sftp, browser);
      adopted = _openFolder(next);
    } finally {
      if (!adopted) await sftp.disconnect(session);
    }
  });

  bool _openFolder(ProjectFiles project) {
    if (!mounted) return false;
    for (final folder in folders) {
      if (folder.matches(project)) {
        setState(() => selected = folder);
        return false;
      }
    }
    final folder = _Folder(project);
    setState(() {
      folders.add(folder);
      selected = folder;
    });
    return true;
  }

  Future<void> _closeFolder(_Folder folder) => _run(() async {
    if (!await _discard(folder.documents) || !mounted) return;
    setState(() {
      final index = folders.indexOf(folder);
      folders.removeAt(index);
      for (final f in folders) {
        if (folder.documents.contains(f.beside)) f.beside = null;
      }
      if (selected == folder) selected = folders.isEmpty ? null : folders[index.clamp(0, folders.length - 1)];
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => folder.dispose());
  });

  Future<_Document?> _loadDocument(ProjectFiles files, String path) async {
    final key = _resumeKey;
    final result = await files.readForOpen(path);
    if (!mounted || key == null || key != _resumeKey) return null;
    if (result.text case final text?) return _Document(files, text);
    final size = result.size;
    final l = context.l10n;
    final open = await showConfirmDialog(
      context,
      title: l.editorViewLarge,
      message: l.editorViewDetails(files.paths.basename(path), formatBytes(l, size)),
      confirmLabel: l.commonOpen,
    );
    if (!open || !mounted || key != _resumeKey) return null;
    return _Document(files, ProjectText.decode(path, Uint8List(0)), viewSize: size);
  }

  Future<void> _open(_Folder folder, String path, {ProjectFiles? origin}) async {
    final files = origin ?? folder.project;
    final existing = folder.findDocument(files, path);
    final doc = existing ?? await _loadDocument(files, path);
    if (doc == null) return;
    if (!mounted || _resumeKey == null || !folders.contains(folder)) {
      if (existing == null) doc.dispose();
      return;
    }
    setState(() {
      if (existing == null) folder.documents.add(doc);
      if (folder.beside == doc) folder.beside = folder.active;
      folder.active = doc;
      folder.showTree = false;
    });
  }

  Future<void> _eachDroppedFile(List<String> paths, Future<void> Function(String) action) async {
    final errors = <String>[];
    for (final path in paths) {
      if (!mounted) return;
      try {
        await action(path);
      } catch (error) {
        if (mounted) errors.add('${p.basename(path)} — ${_errorMessage(context.l10n, error)}');
      }
    }
    if (errors.isNotEmpty && mounted) showSnack(context, errors.join('\n'), error: true);
  }

  Future<void> _openDropped(_Folder? workspace, List<String> paths) => _run(
    () => _eachDroppedFile(paths, (path) async {
      await requireRegularFile(path);
      final canonical = await File(path).resolveSymbolicLinks();
      if (!mounted) return;
      final parent = LocalProjectFiles(p.dirname(canonical));
      if (workspace == null) {
        _openFolder(parent);
        workspace = selected!;
      }
      final folder = workspace!, project = folder.project;
      final origin = project is LocalProjectFiles && project.paths.isWithin(project.root, canonical) ? project : parent;
      await _open(folder, canonical, origin: origin);
    }),
  );

  Future<void> _relocate(ProjectFiles project, ProjectEntry entry, String to) async {
    if (entry.path == to) return;
    final change = ProjectChange(entry, to);
    for (final tab in folders) {
      for (final doc in tab.documents.where((d) => _sameHost(d.files, project))) {
        final path = doc.source.path;
        if (!change.affects(project.paths, path) &&
            (project.paths.equals(to, path) || entry.directory && project.paths.isWithin(to, path))) {
          throw AppException(
            AppErrorCode.conflict,
            'Destination already open', // l10n-ignore: internal diagnostic; alreadyExists is localized
            reason: AppErrorReason.alreadyExists,
            args: {'name': project.paths.basename(path)},
          );
        }
      }
    }
    await project.relocate(entry, to);
    if (!mounted) return;
    for (final tab in folders) {
      final other = tab.project;
      if (_sameHost(project, other)) {
        other.root = change.remap(other.paths, other.root)!;
      }
      for (final doc in tab.documents.where((d) => _sameHost(d.files, project))) {
        if (!change.affects(project.paths, doc.source.path)) continue;
        final result = change.remap(project.paths, doc.source.path)!;
        doc.source = ProjectText(result, doc.source.bytes, doc.source.original);
        final original = doc.files;
        if (!original.paths.isWithin(original.root, result)) {
          final parent = original.paths.dirname(result);
          doc.files = original is SshProject ? original.at(parent) : LocalProjectFiles(parent);
        }
      }
      if (_sameHost(project, other)) {
        tab.change = change;
        _refresh(tab);
      }
    }
  }

  Future<void> _delete(ProjectFiles project, ProjectEntry entry) async {
    final change = ProjectChange(entry, null);
    final closing = folders
        .where((f) => _sameHost(f.project, project) && change.affects(project.paths, f.project.root))
        .toSet();
    final removing = <_Document>{
      for (final tab in folders)
        for (final doc in tab.documents)
          if (closing.contains(tab) || _sameHost(doc.files, project) && change.affects(project.paths, doc.source.path))
            doc,
    };
    final l = context.l10n;
    final dirty = removing.where((doc) => doc.dirty).map((doc) => doc.source.path).toSet();
    final confirmed = await showConfirmDialog(
      context,
      title: l.sftpDeleteTitle(project.paths.basename(entry.path)),
      message: [
        entry.directory ? l.editorDeleteFolder : l.editorDeleteFile,
        entry.path,
        if (dirty.isNotEmpty) ...[l.editorUnsaved, ...dirty],
      ].join('\n'),
      confirmLabel: l.commonDelete,
      destructive: true,
    );
    if (!mounted || !confirmed) return;
    await project.remove(entry);
    if (!mounted) return;
    folders.removeWhere(closing.contains);
    if (closing.contains(selected)) selected = folders.lastOrNull;
    final detached = <_Document>[];
    for (final tab in folders) {
      detached.addAll(tab.documents.where(removing.contains));
      tab.documents.removeWhere(removing.contains);
      if (removing.contains(tab.beside) || closing.any((f) => f.documents.contains(tab.beside))) tab.beside = null;
      if (removing.contains(tab.active)) tab.active = tab.documents.lastOrNull;
      if (_sameHost(project, tab.project)) {
        tab.change = change;
        _refresh(tab);
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final doc in detached) {
        doc.dispose();
      }
      for (final tab in closing) {
        tab.dispose();
      }
    });
  }

  Future<void> _treeAction(_Folder folder, ProjectEntry entry, ProjectAction action) => _run(() async {
    final project = folder.project, paths = project.paths, l = context.l10n;
    final parent = paths.dirname(entry.path);
    switch (action) {
      case ProjectAction.open:
        await _open(folder, entry.path);
      case ProjectAction.copyPath:
      case ProjectAction.copyRelativePath:
        final text = action == ProjectAction.copyPath ? entry.path : paths.relative(entry.path, from: project.root);
        await copyPlainWithNotice(context, ref, text, what: l.sftpCopyWhatPath);
      case ProjectAction.delete:
        await _delete(project, entry);
      case ProjectAction.move:
        final directory = await showDialog<String>(
          context: context,
          builder: (_) => ProjectMoveDialog(project: project, entry: entry),
        );
        if (mounted && directory != null) {
          await _relocate(project, entry, paths.join(directory, paths.basename(entry.path)));
        }
      case ProjectAction.rename:
      case ProjectAction.duplicate:
      case ProjectAction.newFile:
      case ProjectAction.newFolder:
        final title = switch (action) {
          ProjectAction.rename => l.commonRename,
          ProjectAction.duplicate => l.sftpActionDuplicate,
          ProjectAction.newFolder => l.sftpNewFolder,
          _ => l.sftpActionNewFile,
        };
        final sibling = action == ProjectAction.rename || action == ProjectAction.duplicate;
        final basename = paths.basename(entry.path);
        final suffix = entry.directory ? '' : paths.extension(basename);
        final initial = action == ProjectAction.duplicate
            ? '${basename.substring(0, basename.length - suffix.length)}-copy$suffix'
            : basename;
        final name = await showTextInputDialog(
          context,
          title: title,
          label: l.commonName,
          initial: sibling ? initial : '',
          confirmLabel: sibling ? title : l.commonCreate,
        );
        if (!mounted || name == null) return;
        final target = project.namedChild(sibling || !entry.directory ? parent : entry.path, name);
        if (action == ProjectAction.rename) {
          await _relocate(project, entry, target);
        } else {
          if (action == ProjectAction.duplicate) {
            await project.duplicate(entry, name);
          } else if (action == ProjectAction.newFolder) {
            await project.createDirectory(target);
          } else {
            await project.createPath(target);
          }
          if (!mounted) return;
          for (final tab in folders.where(
            (f) => _sameHost(f.project, project) && paths.isWithin(f.project.root, target),
          )) {
            _refresh(tab);
          }
          if (action == ProjectAction.newFile) await _open(folder, target);
        }
    }
  });

  Future<void> _import(_Folder folder, List<String> paths, String directory) => _run(() async {
    await _eachDroppedFile(paths, (path) => folder.project.importFile(path, directory));
    if (mounted) _refresh(folder);
  });

  Widget _openDropTarget(_Folder? folder, Widget child) => OsFileDropTarget(
    key: const ValueKey('editor-open-drop'),
    enabled: !busy && selected == folder,
    onDrop: (paths, _) {
      if (mounted && selected == folder) _openDropped(folder, paths);
    },
    child: DragTarget<ProjectFileDrag>(
      onWillAcceptWithDetails: (d) => !busy && folder != null && identical(d.data.project, folder.project),
      onAcceptWithDetails: (d) => _run(() => _open(folder!, d.data.path)),
      builder: (_, _, _) => child,
    ),
  );

  Future<void> _newFile(_Folder folder) => _run(() async {
    final current = folder.project;
    final String path;
    if (current is SshProject || AppPlatform.isAndroid) {
      final name = await showTextInputDialog(context, title: context.l10n.editorNew, label: context.l10n.commonName);
      if (!mounted || name == null) return;
      path = current.namedChild(current.root, name);
    } else {
      final location = await getSaveLocation(initialDirectory: current.root);
      if (!mounted || location == null) return;
      path = location.path;
    }
    final file = await current.createPath(path);
    if (!mounted) return;
    _refresh(folder);
    await _open(folder, file);
  });

  Future<void> _save(_Folder folder) => _run(() async {
    final doc = folder.active;
    if (doc != null && doc.dirty) await _writeDocument(doc);
  });

  EditorAiTurn _captureEditorTurn(bool attach, String directory) {
    final folder = selected;
    if (folder == null || _resumeKey == null) throw EditorIssue.changed;
    final project = folder.project;
    final active = folder.active;
    if (directory != project.root) project.checkChild(directory);
    final attached =
        attach &&
            active != null &&
            !active.readOnly &&
            identical(active.files, project) &&
            project.paths.isWithin(directory, active.source.path)
        ? active
        : null;
    final originalText = attached?.controller.text;
    final originalPath = attached?.source.path;
    final relative = originalPath == null
        ? null
        : project.paths.split(project.paths.relative(originalPath, from: directory)).join('/');
    final owner = resume.owner;
    void check() {
      if (!mounted ||
          busy ||
          _resumeKey == null ||
          !identical(folder, selected) ||
          ref.read(appStageProvider) != AppStage.unlocked ||
          ref.read(activeProfileProvider)?.id != owner ||
          (attached != null &&
              (!identical(attached, folder.active) ||
                  attached.source.path != originalPath ||
                  attached.controller.text != originalText))) {
        throw EditorIssue.changed;
      }
    }

    return EditorAiTurn(
      path: relative,
      text: originalText,
      stage: (edits, isCurrent) async {
        final staged = <({_Document? doc, String path, String content})>[];
        for (final edit in edits) {
          check();
          if (!isCurrent()) throw EditorIssue.changed;
          if (attached != null && edit.path == relative) {
            staged.add((doc: attached, path: originalPath!, content: edit.content));
          } else {
            final prefix = directory == project.root
                ? ''
                : '${project.paths.split(project.paths.relative(directory, from: project.root)).join('/')}/'; // l10n-ignore: runtime filesystem path
            final path = await editorDraftPath(project, '$prefix${edit.path}');
            if (!project.paths.isWithin(directory, path)) throw EditorIssue.outside;
            if (folder.findDocument(project, path) != null) throw EditorIssue.changed;
            staged.add((doc: null, path: path, content: edit.content));
          }
        }
        check();
        if (!isCurrent() || staged.any((e) => e.doc == null && folder.findDocument(project, e.path) != null)) {
          throw EditorIssue.changed;
        }
        final created = <_Document>[];
        setState(() {
          _Document? first;
          for (final edit in staged) {
            final doc =
                edit.doc ?? (_Document(project, ProjectText.decode(edit.path, Uint8List(0)))..pendingCreation = true);
            if (edit.doc == null) {
              folder.documents.add(doc);
              created.add(doc);
            }
            doc.cancelAutoSave();
            doc.beforeAi = edit.doc == null ? null : doc.controller.text;
            doc.controller.text = edit.content;
            doc.dirty = doc.pendingCreation || edit.content != doc.saved;
            doc.aiDraft = doc.dirty;
            first ??= doc;
          }
          folder.active = first;
          folder.showTree = false;
          busy = created.isNotEmpty;
        });
        if (created.isEmpty) return;
        void verifyAccess() {
          if (!mounted ||
              !isCurrent() ||
              !identical(folder, selected) ||
              _resumeKey == null ||
              ref.read(appStageProvider) != AppStage.unlocked ||
              ref.read(activeProfileProvider)?.id != owner) {
            throw EditorIssue.changed;
          }
        }

        try {
          for (final doc in created) {
            verifyAccess();
            await _writeDocument(doc, automatic: true, verifyAccess: verifyAccess);
          }
        } finally {
          if (mounted) {
            setState(() => busy = false);
            _handleSftpRequest();
            _saveDueDocument();
          }
        }
      },
    );
  }

  void _scheduleAutoSave(_Document doc) {
    doc.cancelAutoSave();
    final delay = ref.read(settingsServiceProvider).currentLocal.editorAutoSaveDelay;
    if (!doc.dirty || doc.aiDraft || doc.manualSave || delay == null || _resumeKey == null) return;
    doc.autoSaveTimer = Timer(delay, () {
      doc.autoSaveDue = true;
      _saveDueDocument();
    });
  }

  // Use the same serialized edit operation as manual saves, renames and closes.
  void _saveDueDocument() {
    if (!mounted ||
        busy ||
        _resumeKey == null ||
        ref.read(appStageProvider) != AppStage.unlocked ||
        ref.read(activeProfileProvider)?.id != resume.owner ||
        !ref.read(settingsServiceProvider).currentLocal.editorAutoSave) {
      return;
    }
    final next = folders.expand((folder) => folder.documents).where((doc) => doc.autoSaveDue && doc.dirty).firstOrNull;
    if (next == null) return;
    unawaited(
      _run(() async {
        try {
          await _writeDocument(next, automatic: true);
        } catch (error) {
          if (mounted && _resumeKey != null) {
            showSnack(context, '${next.name} · ${_errorMessage(context.l10n, error)}', error: true);
          }
        }
      }),
    );
  }

  Future<void> _writeDocument(_Document doc, {bool automatic = false, void Function()? verifyAccess}) async {
    if (doc.readOnly) throw EditorIssue.editLimit;
    doc.cancelAutoSave();
    final text = doc.controller.text;
    final files = doc.files;
    late final ProjectText result;
    try {
      if (doc.pendingCreation) {
        final relative = files.paths.split(files.paths.relative(doc.source.path, from: files.root)).join('/');
        final path = await editorDraftPath(files, relative, createParents: true, verifyAccess: verifyAccess);
        verifyAccess?.call();
        await files.createPath(path);
        doc.pendingCreation = false;
        final folder = folders.where((f) => f.documents.contains(doc)).firstOrNull;
        if (mounted && folder != null) _refresh(folder);
      }
      verifyAccess?.call();
      result = await files.save(doc.source, text);
    } on EditorIssue catch (issue) {
      if (issue == EditorIssue.changed && !automatic && mounted && _visible(doc)) {
        await _compare(doc, disk: true);
        return;
      }
      rethrow;
    } on AppException catch (error) {
      if (automatic || error.code != AppErrorCode.forbidden || files is! SshProject) rethrow;
      final saved = await _retrySudo(files, doc.source, text);
      if (saved == null) return;
      result = saved;
    }
    if (!mounted) return;
    if (doc.saved != text) _rememberVersion(doc, doc.saved);
    setState(() {
      doc.manualSave = false;
      doc.source = result;
      doc.saved = text;
      doc.aiDraft = false;
      doc.beforeAi = null;
      doc.dirty = doc.controller.text != text;
    });
    // The user can undo to the *old* baseline while a write is in flight.
    if (doc.dirty && doc.autoSaveTimer == null) _scheduleAutoSave(doc);
  }

  Future<ProjectText?> _retrySudo(SshProject files, ProjectText source, String text) async {
    bool current() =>
        mounted &&
        _resumeKey != null &&
        ref.read(activeProfileProvider)?.id == resume.owner &&
        ref.read(appStageProvider) == AppStage.unlocked;
    var retry = false;
    while (current()) {
      final secret = await showAppDialog<SecretText>(
        context,
        secure: true,
        builder: (_) => SudoPasswordDialog(host: files.host.name, path: source.path, retry: retry),
      );
      if (secret == null) return null;
      try {
        if (!current()) return null;
        return await files.save(source, text, sudoPassword: secret);
      } on AppException catch (error) {
        if (error.code == AppErrorCode.unsupported) throw EditorIssue.sudoUnavailable;
        if (error.code == AppErrorCode.forbidden && error.reason == null) throw EditorIssue.sudoPolicyDenied;
        if (error.code != AppErrorCode.invalidCredentials) rethrow;
        retry = true;
      } finally {
        secret.wipe();
      }
    }
    return null;
  }

  Future<void> _close(_Folder folder, _Document doc) => _run(() async {
    if (doc.dirty) {
      final l = context.l10n;
      final save = await showConfirmDialog(
        context,
        title: l.automationUnsaved,
        message: doc.source.path,
        confirmLabel: l.commonSave,
      );
      if (!mounted || !save) return;
      await _writeDocument(doc);
      // The buffer can still be edited while a remote save is in flight.
      if (!mounted || doc.dirty) return;
    }
    setState(() {
      folder.documents.remove(doc);
      for (final f in folders) {
        if (f.beside == doc) f.beside = null;
      }
      if (folder.active == doc) folder.active = folder.documents.lastOrNull;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => doc.dispose());
  });

  Future<void> _quick(_Folder folder, [String? directory]) => _run(() async {
    final path = await showAppDialog<String>(
      context,
      builder: (_) => QuickOpen(
        project: folder.project,
        directory: directory,
        initial: [
          if (directory == null)
            for (final doc in folder.documents)
              if (identical(doc.files, folder.project) && !doc.pendingCreation) doc.source.path,
        ],
        expanded: folder.expanded.toList(),
      ),
    );
    if (path != null && mounted && selected == folder && _resumeKey != null) await _open(folder, path);
  });

  Future<void> _compare(_Document doc, {bool disk = false, bool ai = false}) async {
    final after = doc.controller.text;
    final external = disk ? await doc.files.read(doc.source.path) : null;
    final before = external != null
        ? external.text
        : ai
        ? doc.beforeAi!
        : doc.saved;
    if (!mounted || _resumeKey == null) return;
    if (doc.controller.text != after || !_visible(doc)) throw EditorIssue.changed;
    final l = context.l10n;
    final hunk = await showAppDialog<Object>(
      context,
      builder: (ctx) => GlassDialog(
        title: disk
            ? l.editorCompareRemote
            : ai
            ? l.editorCompareAi
            : l.editorCompare,
        width: 800,
        content: SizedBox(
          height: 480,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (disk) Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(l.editorChanged)),
              Expanded(
                child: TextChanges(
                  before: before,
                  after: after,
                  caption: doc.source.path,
                  onRevert: disk || doc.editorKey.currentState == null ? null : (h) => closeDialog<Object>(ctx, h),
                ),
              ),
            ],
          ),
        ),
        secondaryActions: [
          if (disk) GlassButton(label: l.editorMerge, onPressed: () => closeDialog<Object>(ctx, true)),
        ],
        primaryAction: GlassButton(label: l.commonClose, onPressed: () => closeDialog<Object>(ctx)),
      ),
    );
    if (external != null && hunk == true && mounted && _resumeKey != null && _visible(doc)) {
      final result = await showAppDialog<String>(
        context,
        builder: (_) => MergeEditor(base: doc.saved, mine: after, disk: external.text),
      );
      if (result != null) _restoreDraft(doc, after, result, external);
      return;
    }
    if (hunk is! Hunk ||
        !mounted ||
        _resumeKey == null ||
        selected?.active != doc ||
        doc.controller.text != after ||
        (ai ? doc.beforeAi : doc.saved) != before) {
      return;
    }
    doc.editorKey.currentState?.replaceBuffer(revertHunk(before, after, hunk));
  }

  Future<void> _git(_Folder folder, {bool branchesFirst = false}) => _run(() async {
    final project = folder.project;
    final key = _resumeKey;
    bool current() => mounted && key != null && identical(key, _resumeKey) && selected == folder;
    if (!current()) return;

    final git = ref.read(editorGitProvider)(project);
    // A project can be a subdirectory. Switching branches also changes siblings
    // that are open in another editor tab on the same machine.
    var root = project.root;
    if (folders
        .expand((f) => f.documents)
        .any((d) => _sameHost(project, d.files) && !project.paths.isWithin(root, d.source.path))) {
      try {
        final prefix = await git.prefix();
        for (final _ in prefix.split('/').where((part) => part.isNotEmpty)) {
          root = project.paths.dirname(root);
        }
      } catch (_) {
        // Status in the panel will report a missing Git executable or repository.
      }
      if (!mounted || !current()) return;
    }
    List<(_Folder, _Document)> openDocuments() => [
      for (final tab in folders)
        for (final doc in tab.documents)
          if (_sameHost(project, doc.files) && project.paths.isWithin(root, doc.source.path)) (tab, doc),
    ];
    Future<bool> reload() async {
      var complete = true;
      for (final (tab, doc) in openDocuments()) {
        if (!current()) return false;
        if (doc.readOnly || doc.dirty || !tab.documents.contains(doc)) continue;
        ProjectText? source;
        try {
          source = await doc.files.read(doc.source.path);
        } catch (_) {
          complete = false;
        }
        if (!current()) return false;
        final index = tab.documents.indexOf(doc);
        if (index < 0 || doc.dirty) continue;
        if (source != null && source.original == doc.source.original) continue;
        // Start a fresh undo stack when the file changed on another branch.
        final next = source == null ? null : _Document(doc.files, source);
        if (next != null) {
          next.controller.selection = TextSelection.collapsed(
            offset: doc.controller.selection.extentOffset.clamp(0, next.saved.length),
          );
          next.markdownPreview = doc.markdownPreview;
        }
        setState(() {
          if (next == null) {
            tab.documents.removeAt(index);
          } else {
            tab.documents[index] = next;
          }
          if (tab.active == doc) tab.active = next ?? tab.documents.lastOrNull;
          for (final other in folders) {
            if (other.beside == doc) other.beside = next;
          }
        });
        WidgetsBinding.instance.addPostFrameCallback((_) => doc.dispose());
      }
      return complete;
    }

    await showAppDialog<void>(
      context,
      barrierDismissible: false,
      secure: true,
      builder: (_) => GitPanel(
        git: git,
        title: project is SshProject ? '${project.host.name} · ${folder.name}' : folder.name,
        dirty: openDocuments().any((item) => item.$2.dirty),
        active: current,
        onWorktreeChanged: reload,
        branchesFirst: branchesFirst,
      ),
    );
    if (current()) {
      for (final tab in folders) {
        if (_sameHost(project, tab.project) &&
            (project.paths.equals(root, tab.project.root) || project.paths.isWithin(root, tab.project.root))) {
          _refresh(tab);
        }
      }
    }
  });

  @override
  void dispose() {
    _aiTarget.detach(_captureAi);
    _resumeKey?.destroy();
    for (final folder in folders) {
      folder.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final folder = selected;
    final active = folder?.active;
    final commands = ref.watch(editorCommandsProvider);
    if (!busy && ref.watch(editorToolRequestProvider) != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || busy) return;
        final tool = ref.read(editorToolRequestProvider);
        if (tool == null) return;
        ref.read(editorToolRequestProvider.notifier).clear();
        if (_resumeKey == null || ref.read(routerProvider).state.matchedLocation != AppRoutes.editor) return;
        final project = selected;
        if (project == null || tool == EditorTool.palette) {
          unawaited(_commands(project));
        } else if (tool == EditorTool.quick) {
          unawaited(_quick(project));
        } else {
          unawaited(_search(project));
        }
      });
    }
    return _editorActions(folder).shortcuts(commands, _body(folder, active));
  }

  WorkspaceEditorActions _editorActions(_Folder? folder) {
    final doc = folder?.active;
    final source = doc != null && !doc.readOnly && (editorLanguage(doc.name) != 'markdown' || !doc.markdownPreview);
    return WorkspaceEditorActions(
      enabled: !busy && _resumeKey != null,
      openPalette: () => _commands(folder),
      source: source ? () => doc.editorKey.currentState : null,
      createFile: folder == null ? null : () => _newFile(folder),
      refresh: folder == null ? null : () => _refresh(folder),
      quick: folder == null ? null : () => _quick(folder),
      search: folder == null ? null : () => _search(folder),
      save: folder != null && doc?.dirty == true ? () => _save(folder) : null,
      compare: doc != null && doc.dirty ? () => _run(() => _compare(doc)) : null,
      splitOpen: folder?.beside != null,
      split: folder != null && doc != null
          ? () => setState(() => folder.beside = folder.beside == null ? doc : null)
          : null,
    );
  }

  Widget _projectActions(_Folder? folder, {bool compact = false}) {
    final l = context.l10n;
    final doc = folder?.active;
    return WorkspaceEditorToolbar(
      actions: _editorActions(folder),
      compareAi: doc != null && doc.aiDraft && doc.beforeAi != null ? () => _run(() => _compare(doc, ai: true)) : null,
      leading: [
        if (folder != null) ...[
          if (compact)
            EditorToolbarButton(
              tooltip: l.editorFiles,
              selected: folder.showTree,
              onPressed: () => setState(() => folder.showTree = !folder.showTree),
              icon: Icons.folder_outlined,
            ),
          EditorToolbarButton(
            tooltip: l.editorOpen,
            onPressed: busy ? null : _project,
            icon: Icons.folder_open_outlined,
          ),
          EditorToolbarButton(
            tooltip: l.editorOpenSsh,
            onPressed: busy ? null : _remoteProject,
            icon: Icons.dns_outlined,
          ),
        ],
      ],
      afterSave: [
        if (folder != null) ...[
          if (folder.documents.where((doc) => doc.aiDraft && doc.dirty).length > 1)
            EditorToolbarButton(
              tooltip: l.editorAiSaveFiles,
              icon: Icons.save_as_outlined,
              onPressed: busy
                  ? null
                  : () => _run(() async {
                      for (final doc in folder.documents.where((d) => d.aiDraft && d.dirty).toList()) {
                        if (!mounted || selected != folder || _resumeKey == null) return;
                        await _writeDocument(doc);
                        if (doc.dirty) return;
                      }
                    }),
            ),
          EditorToolbarButton(
            key: const ValueKey('editor-git'),
            tooltip: 'Git · ${l.editorGitChanges}', // l10n-ignore: Git
            icon: Icons.account_tree_outlined,
            onPressed: busy ? null : () => _git(folder),
          ),
        ],
      ],
    );
  }

  Widget _body(_Folder? folder, _Document? active) {
    final l = context.l10n, theme = Theme.of(context);
    final EditorAiTarget? target = folder == null
        ? null
        : (
            project: folder.project,
            history: folder.chatHistory,
            activePath: active != null && !active.readOnly && identical(active.files, folder.project)
                ? active.source.path
                : null,
            capture: _captureAi,
          );
    if (_aiTarget.value != target) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _aiTarget.value = target;
      });
    }
    if (_resumeError case final error?) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_errorMessage(l, error)),
            TextButton.icon(
              onPressed: busy
                  ? null
                  : () {
                      setState(() => busy = true);
                      unawaited(_restoreWorkspace());
                    },
              icon: const Icon(Icons.refresh),
              label: Text(l.commonRetry),
            ),
          ],
        ),
      );
    }
    Widget choose() => TextButton.icon(
      onPressed: busy ? null : _project,
      icon: const Icon(Icons.folder_open_outlined, size: 18),
      label: Text(l.editorOpen),
    );
    if (folder == null) {
      return _openDropTarget(
        null,
        Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Align(alignment: AlignmentDirectional.centerEnd, child: _projectActions(null)),
            ),
            const Divider(height: 1),
            Expanded(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.code_rounded, size: 36),
                    const SizedBox(height: 12),
                    Text(l.editorTitle, style: theme.textTheme.headlineSmall),
                    const SizedBox(height: 8),
                    Text(l.editorStart),
                    const SizedBox(height: 16),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 12,
                      children: [
                        choose(),
                        TextButton.icon(
                          onPressed: busy ? null : _remoteProject,
                          icon: const Icon(Icons.dns_outlined, size: 18),
                          label: Text(l.editorOpenSsh),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        final compact = box.maxWidth < 650;
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: GlassTabStrip(
                tabs: [
                  for (final item in folders)
                    GlassTab(
                      key: ObjectKey(item),
                      title: item.name,
                      subtitle: item.project is SshProject ? (item.project as SshProject).host.name : null,
                      tooltip: item.project.root,
                    ),
                ],
                activeIndex: folders.indexOf(folder),
                onSelect: (i) => setState(() => selected = folders[i]),
                onClose: busy ? null : (i) => _closeFolder(folders[i]),
                minInlineWidth: folders.length > 1 ? 920 : 720,
                trailing: _projectActions(folder, compact: compact),
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: IndexedStack(
                sizing: StackFit.expand,
                index: folders.indexOf(folder),
                children: [
                  for (final item in folders)
                    ExcludeFocus(
                      key: ObjectKey(item),
                      excluding: item != folder,
                      child: TickerMode(enabled: item == folder, child: _workspace(item, box, compact)),
                    ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _workspace(_Folder folder, BoxConstraints box, bool compact) {
    final l = context.l10n;
    final current = folder.project;
    final active = folder.active;
    const minTree = 140.0;
    final maxTree = (box.maxWidth - 320 - 12).clamp(minTree, double.infinity);
    final layouts = ref.watch(localSettingsProvider).value?.workspaceLayouts;
    final saved = layouts?.current.editorWidth;
    final defaultTree = saved == null || saved == 256 && layouts?.active == 'classic'
        ? (box.maxWidth * .22).clamp(185.0, 300.0)
        : saved;
    double treeWidth() => ((_dragLayout == layouts?.active ? _treeWidth : null) ?? defaultTree).clamp(minTree, maxTree);
    void resize(double delta) => setState(() {
      _treeWidth = (treeWidth() + delta).clamp(minTree, maxTree.clamp(minTree, 640.0));
      _dragLayout = layouts?.active;
    });
    void saveWidth() {
      final settings = ref.read(settingsServiceProvider);
      if (_treeWidth != null && settings.currentLocal.workspaceLayouts.active == _dragLayout) {
        settings.updateLocal(settings.currentLocal.changeLayout({'editorWidth': _treeWidth})).ignore();
      }
      setState(() => _treeWidth = null);
    }

    final tree = ProjectTree(
      project: current,
      expandedPaths: folder.expanded,
      active: active != null && (active.files is SshProject) == (current is SshProject) ? active.source.path : null,
      enabled: !busy && folder == selected,
      change: folder.change,
      onAction: (entry, action) => _treeAction(folder, entry, action),
      onMove: (path, directory) => _run(
        () => _relocate(current, (
          path: path,
          directory: false,
        ), current.paths.join(directory, current.paths.basename(path))),
      ),
      onImport: (paths, directory) => _import(folder, paths, directory),
      revision: folder.revision,
      onOpen: (path) => _run(() => _open(folder, path)),
    );
    return Column(
      children: [
        Expanded(
          child: Row(
            children: [
              if (!compact) ...[
                SizedBox(
                  width: treeWidth(),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: tree),
                      if (layouts?.current.preset == WorkspacePreset.developer && box.maxHeight >= 320) ...[
                        const Divider(height: 1),
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: TextButton.icon(
                            key: const ValueKey('developer-git'),
                            onPressed: busy ? null : () => _git(folder),
                            icon: const Icon(Icons.account_tree_outlined, size: 16),
                            label: Text(
                              'Git · ${l.editorGitChanges}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ), // l10n-ignore: Git
                          ),
                        ),
                        if (folder.documents.any((d) => d.dirty))
                          ConstrainedBox(
                            constraints: BoxConstraints(maxHeight: box.maxHeight * .28),
                            child: ListView(
                              shrinkWrap: true,
                              primary: false,
                              children: [
                                Text(l.editorUnsaved, style: Theme.of(context).textTheme.labelSmall),
                                for (final doc in folder.documents.where((d) => d.dirty))
                                  Row(
                                    children: [
                                      Expanded(
                                        child: TextButton(
                                          onPressed: () => setState(() {
                                            if (folder.beside == doc) folder.beside = folder.active;
                                            folder.active = doc;
                                          }),
                                          child: Text(doc.name, overflow: TextOverflow.ellipsis, maxLines: 1),
                                        ),
                                      ),
                                      IconButton(
                                        icon: const Icon(Icons.difference_outlined, size: 16),
                                        tooltip: l.editorCompare,
                                        onPressed: busy ? null : () => _run(() => _compare(doc)),
                                      ),
                                    ],
                                  ),
                              ],
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
                Semantics(
                  label: l.keepassResizeGroups,
                  onIncrease: () {
                    resize(24);
                    saveWidth();
                  },
                  onDecrease: () {
                    resize(-24);
                    saveWidth();
                  },
                  child: MouseRegion(
                    cursor: SystemMouseCursors.resizeColumn,
                    child: GestureDetector(
                      key: const ValueKey('editor-tree-divider'),
                      behavior: HitTestBehavior.opaque,
                      dragStartBehavior: DragStartBehavior.down,
                      onHorizontalDragUpdate: (d) => resize(d.delta.dx),
                      onHorizontalDragEnd: (_) => saveWidth(),
                      onHorizontalDragCancel: () => setState(() => _treeWidth = null),
                      child: const VerticalDivider(width: 12, thickness: 1),
                    ),
                  ),
                ),
              ],
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ProviderScope(
                      key: ObjectKey(current),
                      overrides: _terminalOverrides,
                      child: ProjectTerminal(
                        onMoveToTerminal: (source, tab) {
                          if (source.moveEditorTabTo(tab, ref.read(terminalTabsProvider.notifier))) {
                            ref.read(routerProvider).go(AppRoutes.terminal);
                          }
                        },
                        directory: current.root,
                        active: folder == selected,
                        host: current is SshProject ? current.host : null,
                        child: _openDropTarget(folder, _codeArea(folder, l, Theme.of(context))),
                      ),
                    ),
                    if (compact)
                      Offstage(
                        offstage: !folder.showTree,
                        child: Material(color: Theme.of(context).colorScheme.surface, child: tree),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              Expanded(
                child:
                    active != null &&
                        identical(active.files, current) &&
                        current.paths.dirname(active.source.path) != current.root
                    ? _crumbs(folder, active)
                    : Text(
                        active == null
                            ? current.paths.basename(current.root)
                            : identical(active.files, current)
                            ? current.paths.relative(active.source.path, from: current.root)
                            : active.source.path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
              if (!compact && active != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(editorLanguage(active.name) ?? l.editorPlain),
                ),
              FutureBuilder<ProjectBranches?>(
                future: folder.branches,
                builder: (context, snap) => Tooltip(
                  message: l.editorBranches,
                  child: TextButton.icon(
                    onPressed: busy ? null : () => _git(folder, branchesFirst: true),
                    icon: const Icon(Icons.account_tree_outlined, size: 16),
                    label: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: box.maxWidth * 0.32),
                      child: Text(snap.data?.current ?? l.editorBranches, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _codeArea(_Folder folder, AppLocalizations l, ThemeData theme) {
    final doc = folder.active;
    final documents = folder.documents;
    if (doc == null) {
      return Center(
        child: Wrap(
          alignment: WrapAlignment.center,
          children: [
            TextButton.icon(
              onPressed: busy ? null : () => _quick(folder),
              icon: const Icon(Icons.manage_search, size: 18),
              label: Text(l.editorQuick),
            ),
            TextButton.icon(
              onPressed: busy ? null : () => _search(folder),
              icon: const Icon(Icons.search, size: 18),
              label: Text(l.editorSearchFiles),
            ),
          ],
        ),
      );
    }
    return Column(
      children: [
        SizedBox(
          height: 36,
          child: Row(
            children: [
              Expanded(
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  children: [
                    for (final item in documents)
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: item == doc ? theme.colorScheme.surface : Colors.transparent,
                          border: Border(
                            bottom: BorderSide(
                              color: item == doc ? theme.colorScheme.primary : Colors.transparent,
                              width: 2,
                            ),
                          ),
                        ),
                        child: Row(
                          children: [
                            TextButton(
                              style: TextButton.styleFrom(
                                foregroundColor: item == doc
                                    ? theme.colorScheme.onSurface
                                    : theme.colorScheme.onSurfaceVariant,
                              ),
                              onPressed: () => setState(() {
                                if (folder.beside == item) folder.beside = folder.active;
                                folder.active = item;
                              }),
                              child: Tooltip(
                                message: item.source.path,
                                child: Text((item.dirty ? '• ' : '') + item.name),
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.close, size: 14),
                              tooltip: l.commonClose,
                              onPressed: busy ? null : () => _close(folder, item),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: WorkspaceEditorPanes(
            primary: IndexedStack(
              index: documents.indexOf(doc),
              sizing: StackFit.expand,
              children: [for (final item in documents) _editor(folder, item, l)],
            ),
            secondary: switch (folder.beside) {
              final other? when folders.any((f) => f.documents.contains(other)) => _side(folder, other, l),
              _ => null,
            },
          ),
        ),
      ],
    );
  }

  Widget _editor(_Folder folder, _Document item, AppLocalizations l, {TextEditingController? mirror}) {
    final side = mirror != null;
    if (item.viewSize case final size?) {
      return LargeFileViewer(
        key: ValueKey((item, item.source.path)),
        files: item.files,
        path: item.source.path,
        initialSize: size,
        active: selected == folder && (side || folder.active == item) && _resumeKey != null,
      );
    }
    return WorkspaceCodeEditor(
      key: ObjectKey(item),
      editorKey: side ? null : item.editorKey,
      view: _view,
      snippets: extensionData?.snippetsFor(item.name) ?? const {},
      grammar: extensionData?.grammarFor(item.name),
      baseline: (side || item == folder.active && folder == selected) && item.dirty ? item.saved : null,
      fieldKey: side ? ObjectKey(item.controller) : ValueKey(item.source.path),
      path: item.name,
      initialMarkdownPreview: !side && item.markdownPreview,
      onMarkdownPreview: side ? null : (value) => setState(() => item.markdownPreview = value),
      onOpenFileLink: side
          ? null
          : (href) => _run(() async {
              final origin = item.files;
              final path = resolveMarkdownFile(origin.paths, origin.root, item.source.path, href);
              if (path != null) await _open(folder, path, origin: origin);
            }),
      controller: mirror ?? item.controller,
      maxBytes: editorFileLimit,
      limitMessage: l.editorEditLimit,
      onCopySelection: (value) => copyPrivateWithNotice(context, ref, value, notify: false),
      onChanged: (value) {
        final dirty = item.pendingCreation || value != item.saved;
        final restored = item.aiDraft && (!dirty || value == item.beforeAi);
        if (dirty != item.dirty || restored) {
          setState(() {
            item.dirty = dirty;
            if (restored) {
              item.aiDraft = false;
              item.beforeAi = null;
            }
          });
        }
        _scheduleAutoSave(item);
      },
    );
  }
}
