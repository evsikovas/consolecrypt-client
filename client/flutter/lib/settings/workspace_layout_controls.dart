import 'package:consolecrypt/app/commands.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/settings.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/settings/settings_search.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

extension LayoutLabels on WorkspaceLayout {
  String title(AppLocalizations l) =>
      name ??
      switch (preset) {
        WorkspacePreset.classic => l.layoutClassic,
        WorkspacePreset.developer => l.layoutDeveloper,
        WorkspacePreset.infrastructure => l.layoutInfrastructure,
        WorkspacePreset.minimal => l.layoutMinimal,
      };
  String hint(AppLocalizations l) => switch (preset) {
    WorkspacePreset.classic => l.layoutClassicHint,
    WorkspacePreset.developer => l.layoutDeveloperHint,
    WorkspacePreset.infrastructure => l.layoutInfrastructureHint,
    WorkspacePreset.minimal => l.layoutMinimalHint,
  };
}

class WorkspaceLayoutMenu extends ConsumerWidget {
  const WorkspaceLayoutMenu({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final layouts = ref.watch(localSettingsProvider).value?.workspaceLayouts ?? const WorkspaceLayouts();
    final shortcut = commandFor(AppCommandId.cycleWorkspace, ref.watch(appCommandsProvider)).shortcutLabel;
    return GlassMenuButton<String>(
      entries: [
        for (final e in layouts.items.entries)
          GlassMenuItem(value: e.key, label: e.value.title(l), checked: e.key == layouts.active),
      ],
      onSelected: (id) {
        if (!context.mounted) return;
        final service = ref.read(settingsServiceProvider);
        runWithFeedback(context, () => service.updateLocal(service.currentLocal.switchLayout(id)));
      },
      builder: (context, open) => GlassIconButton(
        key: const ValueKey('workspace-layout-menu'),
        icon: Icons.space_dashboard_outlined,
        tooltip: [l.layoutChoose, layouts.current.title(l), if (shortcut.isNotEmpty) shortcut].join(' · '),
        onPressed: open,
      ),
    );
  }
}

class WorkspaceLayoutControls extends ConsumerStatefulWidget {
  const WorkspaceLayoutControls({super.key});
  @override
  ConsumerState<WorkspaceLayoutControls> createState() => _LayoutControlsState();
}

class _LayoutControlsState extends ConsumerState<WorkspaceLayoutControls> {
  bool expanded = false;
  void save(LocalSettings Function(LocalSettings) update) {
    final service = ref.read(settingsServiceProvider);
    runWithFeedback(context, () => service.updateLocal(update(service.currentLocal)));
  }

  Future<void> nameLayout(WorkspaceLayouts book, {bool rename = false}) async {
    final l = context.l10n;
    final title = (await showTextInputDialog(
      context,
      title: rename ? l.commonRename : l.layoutNew,
      label: l.commonName,
      initial: rename ? book.current.name! : '',
    ))?.trim();
    if (!mounted ||
        title == null ||
        book.active != ref.read(settingsServiceProvider).currentLocal.workspaceLayouts.active) {
      return;
    }
    if (title.isEmpty ||
        title.length > 48 ||
        book.items.entries.any(
          (e) => (!rename || book.active != e.key) && e.value.title(l).toLowerCase() == title.toLowerCase(),
        )) {
      showSnack(context, l.layoutNameError, error: true);
      return;
    }
    if (rename) {
      save((local) => local.changeLayout({'name': title}));
    } else {
      save((local) => local.switchLayout('custom-${DateTime.now().microsecondsSinceEpoch}', copyAs: title));
    }
  }

  Future<void> remove(WorkspaceLayouts book) async {
    final l = context.l10n;
    if (await showConfirmDialog(
          context,
          title: l.layoutRemove,
          message: book.current.title(l),
          confirmLabel: l.commonDelete,
          destructive: true,
        ) &&
        mounted) {
      save(
        (local) =>
            local.workspaceLayouts.active == book.active ? local.switchLayout('classic', removeCurrent: true) : local,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final local = ref.watch(localSettingsProvider).value ?? const LocalSettings();
    final book = local.workspaceLayouts;
    final layout = book.current.capture(local);
    final l = context.l10n;
    final theme = Theme.of(context);
    final tokens = GlassTokens.of(context);
    void change(String key, Object value) => save((s) => s.changeLayout({key: value}));
    Widget toggle(String key, String label, bool value) => SwitchListTile.adaptive(
      key: ValueKey('layout-option-$key'),
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(label),
      value: value,
      onChanged: (v) => save((s) => s.changeLayout({key: v, if (key == 'collapsed') 'beside': v})),
    );
    Widget slider(String key, String label, double value, double min, double max) => Row(
      children: [
        Expanded(child: Text(label)),
        Expanded(
          child: Slider(
            key: ValueKey('layout-size-$key'),
            value: value,
            min: min,
            max: max,
            divisions: ((max - min) / 4).round(),
            onChanged: (v) => change(key, v.roundToDouble()),
          ),
        ),
        SizedBox(width: 40, child: Text(value.round().toString(), textAlign: TextAlign.end)),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 32),
        SettingsSearchLabel(
          label: '${l.layoutTitle} · ${l.layoutChoose}',
          child: Text(l.layoutTitle, style: tokens.typography.bodyEmph),
        ),
        const SizedBox(height: 4),
        Text(l.layoutLocal, style: tokens.typography.callout.copyWith(color: tokens.secondaryLabel)),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, box) {
            final columns = (box.maxWidth / (172 * MediaQuery.textScalerOf(context).scale(1))).floor().clamp(1, 4);
            final width = (box.maxWidth - (columns - 1) * 8) / columns;
            return Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final e in book.items.entries)
                  Builder(
                    builder: (context) {
                      final selected = e.key == book.active;
                      final item = selected ? layout : e.value;
                      final accent = theme.colorScheme.primary;
                      return Semantics(
                        selected: selected,
                        button: true,
                        child: SizedBox(
                          width: width,
                          child: Material(
                            color: selected ? accent.withValues(alpha: .08) : Colors.transparent,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                              side: BorderSide(color: selected ? accent : theme.dividerColor),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              key: ValueKey('layout-select-${e.key}'),
                              onTap: () => save((s) => s.switchLayout(e.key)),
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _Preview(layout: item),
                                    const SizedBox(height: 8),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            item.title(l),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: tokens.typography.bodyEmph,
                                          ),
                                        ),
                                        if (selected) Icon(Icons.check_rounded, color: accent, size: 16),
                                      ],
                                    ),
                                    if (item.name == null)
                                      Text(
                                        item.hint(l),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: tokens.typography.caption.copyWith(color: tokens.secondaryLabel),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
              ],
            );
          },
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 12,
          runSpacing: 4,
          children: [
            TextButton.icon(
              key: const ValueKey('layout-options'),
              onPressed: () => setState(() => expanded = !expanded),
              icon: Icon(expanded ? Icons.expand_less : Icons.expand_more),
              label: Text(l.layoutOptions),
            ),
            TextButton.icon(
              key: const ValueKey('layout-copy'),
              onPressed: () => nameLayout(book),
              icon: const Icon(Icons.copy_outlined),
              label: Text(l.layoutNew),
            ),
            if (layout.name != null) ...[
              TextButton(onPressed: () => nameLayout(book, rename: true), child: Text(l.commonRename)),
              TextButton(onPressed: () => remove(book), child: Text(l.commonDelete)),
            ],
          ],
        ),
        if (expanded) ...[
          toggle('collapsed', l.layoutCompact, layout.collapsed),
          toggle('left', l.layoutLeft, layout.left),
          toggle('tree', l.layoutTree, layout.tree),
          if (layout.tree) ...[
            toggle('metrics', l.layoutMetrics, layout.metrics),
            slider('treeWidth', l.layoutTreeSize, layout.treeWidth, 192, 368),
          ],
          toggle('dock', l.layoutDock, layout.dock),
          if (layout.dock) slider('dockHeight', l.layoutDockSize, layout.dockHeight, 180, 640),
          toggle('ai', l.layoutAI, layout.ai),
          slider('chatWidth', l.layoutChatSize, layout.chatWidth, 360, 720),
          slider('toolWidth', l.layoutToolSize, layout.toolWidth, 360, 560),
          slider('editorHeight', l.layoutEditorSize, layout.editorHeight ?? 240, 120, 640),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              key: const ValueKey('layout-reset'),
              onPressed: () => save((s) => s.resetLayout()),
              icon: const Icon(Icons.restore),
              label: Text(l.layoutReset),
            ),
          ),
        ],
        const Divider(height: 24),
      ],
    );
  }
}

class _Preview extends StatelessWidget {
  const _Preview({required this.layout});
  final WorkspaceLayout layout;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget pane(int flex, {bool main = false}) => Expanded(
      flex: flex,
      child: ColoredBox(color: main ? colors.primary.withValues(alpha: .32) : colors.onSurface.withValues(alpha: .13)),
    );
    return SizedBox(
      height: 56,
      child: Row(
        spacing: 3,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          pane(layout.collapsed ? 1 : 4),
          if (layout.tree || layout.left || layout.preset == WorkspacePreset.developer) pane(4),
          Expanded(
            flex: 14,
            child: Column(
              spacing: 3,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!layout.left) pane(1),
                pane(5, main: true),
                if (layout.dock || layout.preset == WorkspacePreset.developer) pane(3),
              ],
            ),
          ),
          if (layout.ai) pane(5),
        ],
      ),
    );
  }
}
