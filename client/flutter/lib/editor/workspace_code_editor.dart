import 'package:consolecrypt/automation/ansible_code_editor.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/editor/editor_extensions.dart';
import 'package:consolecrypt/editor/editor_language.dart';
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

/// Both workspaces supply their own canonical buffer and clipboard policy.
class WorkspaceCodeEditor extends ConsumerWidget {
  const WorkspaceCodeEditor({
    super.key,
    required this.controller,
    this.editorKey,
    this.editShortcuts,
    this.baseline,
    this.minimap = false,
    this.sticky = true,
    this.guides = true,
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
  final Map<ShortcutActivator, VoidCallback> Function(AnsibleCodeEditorState)? editShortcuts;
  final bool minimap, sticky, guides;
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
    final source = AnsibleCodeEditor(
      key: editorKey,
      editShortcuts: editShortcuts,
      baseline: baseline,
      minimap: minimap,
      sticky: sticky,
      guides: guides,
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
