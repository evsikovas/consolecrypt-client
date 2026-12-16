import 'package:consolecrypt/app/commands.dart';
import 'package:consolecrypt/automation/ansible_code_editor.dart';
import 'package:consolecrypt/automation/ansible_editor_controller.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/editor/edit_commands.dart';
import 'package:consolecrypt/editor/editor_extensions.dart';
import 'package:consolecrypt/editor/editor_find.dart';
import 'package:consolecrypt/editor/editor_language.dart';
import 'package:consolecrypt/editor/editor_picker.dart';
import 'package:consolecrypt/editor/markdown_document.dart';
import 'package:consolecrypt/terminal/terminal_fonts.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final editorFontProvider = Provider<TerminalFont>(
  (ref) => resolveTerminalFont(
    ref.watch(localSettingsProvider.select((value) => value.value?.editorFontFamily)),
    ref.watch(terminalFontCatalogProvider).value,
  ),
);

Map<AppCommandId, VoidCallback> _workspaceEditingActions(AnsibleCodeEditorState editor) {
  final buffer = editor.document;
  return {
    AppCommandId.editorFind: editor.find,
    if (!buffer.readOnly) AppCommandId.editorReplace: () => editor.find(FindMode.replace),
    AppCommandId.editorLine: () => editor.find(FindMode.line),
    if (!buffer.readOnly) AppCommandId.editorComplete: editor.suggest,
    AppCommandId.editorNextMatch: buffer.selectNext,
    if (!buffer.readOnly) ...{
      AppCommandId.editorMoveUp: () => buffer.lines(-1),
      AppCommandId.editorMoveDown: () => buffer.lines(1),
      AppCommandId.editorCopyUp: () => buffer.lines(-1, duplicate: true),
      AppCommandId.editorCopyDown: () => buffer.lines(1, duplicate: true),
      if (commentMarker(buffer.display.language) case final marker?)
        AppCommandId.editorComment: () => buffer.comment(marker),
    },
    AppCommandId.editorToggleFold: buffer.foldCurrent,
  };
}

/// The workspace decides which project operations are available. Editing
/// commands and their configured shortcuts follow the visible document.
class EditorCommandList {
  EditorCommandList(this.l, this.commands);
  final AppLocalizations l;
  final Map<AppCommandId, AppCommand> commands;
  final choices = <EditorChoice<VoidCallback>>[];

  void add(String name, VoidCallback action, [String detail = '']) =>
      choices.add((name: name, detail: detail, value: action));

  void command(AppCommandId id, VoidCallback action) {
    final item = commands[id];
    final label = item ?? appCommands.firstWhere((c) => c.id == id);
    add(label.label(l), action, item?.shortcutLabel ?? '');
  }

  void document(AnsibleCodeEditorState editor) {
    _workspaceEditingActions(editor).forEach(command);
    if (!editor.document.readOnly) add(l.editorSnippet, () => editor.suggest(snippetsOnly: true));
    add(l.editorFoldAll, editor.document.collapseAll);
    add(l.editorExpandAll, editor.document.expandAll);
  }
}

/// Per-workspace state, with one set of view commands for every host.
class EditorViewOptions {
  EditorViewOptions({this.minimap = false});
  bool minimap;
  bool sticky = true;
  bool guides = true;

  void populate(EditorCommandList palette, void Function(VoidCallback) update) {
    final l = palette.l;
    palette.add(l.editorMinimap, () => update(() => minimap = !minimap), minimap ? '✓' : '');
    palette.add(l.editorSticky, () => update(() => sticky = !sticky), sticky ? '✓' : '');
    palette.add(l.editorGuides, () => update(() => guides = !guides), guides ? '✓' : '');
  }
}

/// Both workspaces supply their own canonical buffer and clipboard policy.
class WorkspaceCodeEditor extends ConsumerWidget {
  const WorkspaceCodeEditor({
    super.key,
    required this.controller,
    this.editorKey,
    this.baseline,
    required this.view,
    this.snippets = const {},
    this.grammar,
    required this.path,
    required this.onCopySelection,
    this.readOnly = false,
    this.onChanged,
    this.onOpenFileLink,
    this.initialMarkdownPreview = true,
    this.onMarkdownPreview,
    this.foldTooltip,
    this.limitMessage,
    required this.fieldKey,
    required this.maxBytes,
  });
  final GlobalKey<AnsibleCodeEditorState>? editorKey;
  final EditorViewOptions view;
  final Map<String, String> snippets;
  final List<GrammarRule>? grammar;
  final TextEditingController controller;
  final String? path, limitMessage, baseline;
  final bool readOnly, initialMarkdownPreview;
  final ValueChanged<bool>? onMarkdownPreview;
  final int maxBytes;
  final Key fieldKey;
  final ValueChanged<String>? onChanged, onOpenFileLink;
  final String Function(bool, int)? foldTooltip;
  final Future<bool> Function(String) onCopySelection;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.read(settingsServiceProvider);
    final size =
        ref.watch(localSettingsProvider.select((s) => s.value?.editorFontSize)) ?? settings.currentLocal.editorFontSize;
    final font = ref.watch(editorFontProvider);
    final commands = ref.watch(editorCommandsProvider);
    final source = AnsibleCodeEditor(
      key: editorKey,
      editShortcuts: commands.isEmpty
          ? null
          : (editor) => {
              for (final entry in _workspaceEditingActions(editor).entries)
                ?commands[entry.key]?.keyboardActivator: entry.value,
            },
      baseline: baseline,
      minimap: view.minimap,
      sticky: view.sticky,
      guides: view.guides,
      snippets: snippets,
      grammar: grammar,
      controller: controller,
      path: path,
      fieldKey: fieldKey,
      readOnly: readOnly,
      onChanged: onChanged,
      onCopySelection: onCopySelection,
      foldTooltip: foldTooltip,
      limitMessage: limitMessage,
      maxBytes: maxBytes,
      softWrap:
          ref.watch(localSettingsProvider.select((s) => s.value?.editorSoftWrap)) ??
          settings.currentLocal.editorSoftWrap,
      fontSize: size,
      fontFamily: font.family,
      fontFallback: font.fallback,
      onZoom: (delta) {
        final current = settings.currentLocal;
        final next = (current.editorFontSize + delta).clamp(
          LocalSettings.editorMinFontSize,
          LocalSettings.editorMaxFontSize,
        );
        if (next != current.editorFontSize) settings.updateLocal(current.copyWith(editorFontSize: next));
      },
    );
    if (path == null || editorLanguage(path!) != 'markdown') return source;
    return MarkdownDocument(
      key: ValueKey(path),
      controller: controller,
      source: source,
      initialPreview: initialMarkdownPreview,
      onPreview: onMarkdownPreview,
      onCopy: onCopySelection,
      onOpenFileLink: onOpenFileLink,
      codeStyle: TextStyle(fontSize: size.toDouble(), fontFamily: font.family, fontFamilyFallback: font.fallback),
    );
  }
}
