import 'package:consolecrypt/app/commands.dart';
import 'package:consolecrypt/automation/ansible_code_editor.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/editor/editor_toolbar_button.dart';
import 'package:consolecrypt/editor/workspace_code_editor.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Both workspaces bind the same commands to their own project and save policy.
/// Document shortcuts stay inside the code field so they never intercept typing
/// in a project filter, terminal or search dialog.
class WorkspaceEditorActions {
  WorkspaceEditorActions({
    required this.enabled,
    required this.openPalette,
    required this.source,
    this.createFile,
    this.refresh,
    this.quick,
    this.search,
    this.save,
    this.compare,
    this.split,
    this.splitOpen = false,
  });

  final bool enabled, splitOpen;
  final AnsibleCodeEditorState? Function()? source;
  final VoidCallback openPalette;
  final VoidCallback? createFile, refresh, quick, search, save, compare, split;

  Map<AppCommandId, VoidCallback> get actions => {
    AppCommandId.editorCommands: openPalette,
    AppCommandId.editorQuick: ?quick,
    AppCommandId.editorSearchFiles: ?search,
    AppCommandId.editorSave: ?save,
    AppCommandId.editorCompare: ?compare,
    AppCommandId.editorSplit: ?split,
  };

  void populate(EditorCommandList palette, {VoidCallback? beforeEditing}) {
    for (final entry in actions.entries) {
      if (entry.key != AppCommandId.editorCommands) {
        if (entry.key == AppCommandId.editorSplit && splitOpen) {
          palette.add(palette.l.editorUnsplit, entry.value, palette.commands[entry.key]?.shortcutLabel ?? '');
        } else {
          palette.command(entry.key, entry.value);
        }
      }
    }
    beforeEditing?.call();
    if (source?.call() case final editor?) palette.document(editor);
    if (createFile != null) palette.add(palette.l.editorNew, createFile!);
    if (refresh != null) palette.add(palette.l.sftpRefresh, refresh!);
  }

  Widget shortcuts(Map<AppCommandId, AppCommand> commands, Widget child) => CallbackShortcuts(
    bindings: {
      if (enabled) ...{
        for (final entry in actions.entries) ?commands[entry.key]?.keyboardActivator: entry.value,
        if (commands.isEmpty && save != null) ...{
          const SingleActivator(LogicalKeyboardKey.keyS, control: true): save!,
          const SingleActivator(LogicalKeyboardKey.keyS, meta: true): save!,
        },
      },
    },
    child: Focus(autofocus: true, child: child),
  );
}

/// Add common buttons here. Host-specific tools occupy the two optional slots.
class WorkspaceEditorToolbar extends StatelessWidget {
  const WorkspaceEditorToolbar({
    super.key,
    required this.actions,
    this.leading = const [],
    this.afterSave = const [],
    this.compareAi,
    this.saveKey,
  });

  final WorkspaceEditorActions actions;
  final List<Widget> leading, afterSave;
  final VoidCallback? compareAi;
  final Key? saveKey;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final buttons = actions.actions;
    Widget button(AppCommandId id, IconData icon, String label, {Key? key, VoidCallback? invoke}) =>
        EditorToolbarButton(
          key: ValueKey(id),
          buttonKey: key,
          icon: icon,
          tooltip: label,
          onPressed: actions.enabled ? invoke ?? buttons[id] : null,
        );
    return Wrap(
      alignment: WrapAlignment.end,
      spacing: 4,
      runSpacing: 4,
      children: [
        ...leading,
        if (actions.createFile != null)
          EditorToolbarButton(
            tooltip: l.editorNew,
            icon: Icons.note_add_outlined,
            onPressed: actions.enabled ? actions.createFile : null,
          ),
        if (actions.refresh != null)
          EditorToolbarButton(
            tooltip: l.sftpRefresh,
            icon: Icons.refresh,
            onPressed: actions.enabled ? actions.refresh : null,
          ),
        if (actions.quick != null) ...[
          button(AppCommandId.editorSave, Icons.save_outlined, l.commonSave, key: saveKey),
          ...afterSave,
          const SizedBox(height: 32, child: VerticalDivider(width: 10, indent: 6, endIndent: 6)),
        ],
        button(AppCommandId.editorCommands, Icons.more_horiz, l.editorCommands),
        button(AppCommandId.editorQuick, Icons.manage_search, l.editorQuick),
        button(AppCommandId.editorSearchFiles, Icons.find_in_page_outlined, l.editorSearchFiles),
        button(
          AppCommandId.editorFind,
          Icons.search,
          l.editorFind,
          invoke: actions.source == null ? null : () => actions.source?.call()?.find(),
        ),
        if (compareAi != null)
          EditorToolbarButton(
            icon: Icons.auto_fix_high_outlined,
            tooltip: l.editorCompareAi,
            onPressed: actions.enabled ? compareAi : null,
          ),
        button(
          AppCommandId.editorSplit,
          actions.splitOpen ? Icons.close_fullscreen : Icons.vertical_split_outlined,
          actions.splitOpen ? l.editorUnsplit : l.terminalSplitRight,
        ),
        button(AppCommandId.editorCompare, Icons.difference_outlined, l.editorCompare),
      ],
    );
  }
}

/// Keep the primary editor mounted while the second pane opens or closes.
class WorkspaceEditorPanes extends StatefulWidget {
  const WorkspaceEditorPanes({super.key, required this.primary, this.secondary});
  final Widget primary;
  final Widget? secondary;

  @override
  State<WorkspaceEditorPanes> createState() => _WorkspaceEditorPanesState();
}

class _WorkspaceEditorPanesState extends State<WorkspaceEditorPanes> {
  double fraction = .5;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, box) {
      final horizontal = box.maxWidth >= 680;
      final extent = (horizontal ? box.maxWidth : box.maxHeight) - 8;
      final minimum = extent <= 0 ? .5 : ((horizontal ? 300 : 144) / extent).clamp(0.0, .5);
      final weight = (fraction.clamp(minimum, 1 - minimum) * 1000).round();
      void resize(DragUpdateDetails drag) {
        if (extent <= 0) return;
        setState(() => fraction = (weight / 1000 + drag.primaryDelta! / extent).clamp(minimum, 1 - minimum));
      }

      return Flex(
        direction: horizontal ? Axis.horizontal : Axis.vertical,
        children: [
          Expanded(flex: weight, child: widget.primary),
          if (widget.secondary case final side?) ...[
            MouseRegion(
              cursor: horizontal ? SystemMouseCursors.resizeColumn : SystemMouseCursors.resizeRow,
              child: GestureDetector(
                key: const ValueKey('workspace-editor-divider'),
                behavior: HitTestBehavior.opaque,
                onDoubleTap: () => setState(() => fraction = .5),
                onHorizontalDragUpdate: horizontal ? resize : null,
                onVerticalDragUpdate: horizontal ? null : resize,
                child: horizontal
                    ? const VerticalDivider(width: 8, thickness: 1)
                    : const Divider(height: 8, thickness: 1),
              ),
            ),
            Expanded(flex: 1000 - weight, child: side),
          ],
        ],
      );
    },
  );
}

/// Synchronize text only. Selecting or scrolling in one pane must not move
/// the other caret. A new source (including a mask change) gets a fresh view.
class WorkspaceEditorMirror extends StatefulWidget {
  WorkspaceEditorMirror({required this.source, required this.builder}) : super(key: ObjectKey(source));
  final TextEditingController source;
  final Widget Function(TextEditingController) builder;

  @override
  State<WorkspaceEditorMirror> createState() => _WorkspaceEditorMirrorState();
}

class _WorkspaceEditorMirrorState extends State<WorkspaceEditorMirror> {
  late final buffer = TextEditingController.fromValue(widget.source.value);
  void fromSource() => copyText(widget.source, buffer);
  void fromBuffer() => copyText(buffer, widget.source);
  void copyText(TextEditingController from, TextEditingController to) {
    if (from.text == to.text) return;
    final selection = to.selection;
    to.value = TextEditingValue(
      text: from.text,
      selection: selection.end <= from.text.length ? selection : TextSelection.collapsed(offset: from.text.length),
    );
  }

  @override
  void initState() {
    super.initState();
    widget.source.addListener(fromSource);
    buffer.addListener(fromBuffer);
  }

  @override
  void dispose() {
    widget.source.removeListener(fromSource);
    buffer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(buffer);
}
