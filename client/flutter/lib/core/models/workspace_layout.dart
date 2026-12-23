part of 'settings.dart';

enum WorkspacePreset { classic, developer, infrastructure, minimal }

/// Only presentation preferences. No host, vault, project path or session identifiers.
final class WorkspaceLayout {
  const WorkspaceLayout(
    this.preset, {
    this.name,
    this.theme,
    this.tree = false,
    this.metrics = true,
    this.dock = false,
    this.ai = false,
    this.treeWidth = 240,
    this.dockHeight = 268,
    this.editorHeight,
    this.editorWidth = 256,
    this.toolWidth = 420,
    this.chatWidth = 420,
    this.collapsed = false,
    this.left = false,
    this.grouped = false,
    this.columnWidth = 216,
    this.columnCollapsed = false,
    this.edge = true,
    this.integrated = true,
    this.beside,
  });
  final WorkspacePreset preset;
  final String? name;
  final AppThemeMode? theme;
  final bool tree, metrics, dock, ai, collapsed, left, grouped, columnCollapsed, edge, integrated;
  final bool? beside;
  final double? editorHeight;
  final double treeWidth, dockHeight, editorWidth, toolWidth, chatWidth, columnWidth;
  static const defaults = {
    'classic': WorkspaceLayout(
      WorkspacePreset.classic,
      edge: false,
      integrated: false,
      chatWidth: 520,
      columnWidth: LocalSettings.terminalTabColumnDefault,
    ),
    'developer': WorkspaceLayout(
      WorkspacePreset.developer,
      theme: AppThemeMode.light,
      collapsed: true,
      ai: true,
      chatWidth: 384,
    ),
    'infrastructure': WorkspaceLayout(
      WorkspacePreset.infrastructure,
      theme: AppThemeMode.dark,
      collapsed: true,
      tree: true,
      dock: true,
    ),
    'minimal': WorkspaceLayout(
      WorkspacePreset.minimal,
      theme: AppThemeMode.dark,
      collapsed: true,
      left: true,
      grouped: true,
    ),
  };
  Map<String, Object?> toJson() => {
    'preset': preset.name,
    'name': name,
    'theme': theme?.name,
    'tree': tree,
    'metrics': metrics,
    'dock': dock,
    'ai': ai,
    'treeWidth': treeWidth,
    'dockHeight': dockHeight,
    'editorHeight': editorHeight,
    'editorWidth': editorWidth,
    'toolWidth': toolWidth,
    'chatWidth': chatWidth,
    'collapsed': collapsed,
    'left': left,
    'grouped': grouped,
    'columnWidth': columnWidth,
    'columnCollapsed': columnCollapsed,
    'edge': edge,
    'integrated': integrated,
    'beside': beside,
  };
  WorkspaceLayout withValues(Map<String, Object?> values) {
    bool flag(String key, bool fallback) => values[key] is bool ? values[key]! as bool : fallback;
    double size(String key, double fallback, double min, double max) {
      final v = values[key];
      return v is num && v.isFinite ? v.toDouble().clamp(min, max) : fallback;
    }

    final title = values['name'];
    return WorkspaceLayout(
      preset,
      theme: AppThemeMode.values.where((mode) => mode.name == values['theme']).firstOrNull ?? theme,
      name: title is String && title.trim().isNotEmpty && title.length <= 48 ? title.trim() : name,
      tree: flag('tree', tree),
      metrics: flag('metrics', metrics),
      dock: flag('dock', dock),
      ai: flag('ai', ai),
      collapsed: flag('collapsed', collapsed),
      left: flag('left', left),
      grouped: flag('grouped', grouped),
      columnCollapsed: flag('columnCollapsed', columnCollapsed),
      edge: flag('edge', edge),
      integrated: flag('integrated', integrated),
      beside: values.containsKey('beside') ? (values['beside'] is bool ? values['beside'] as bool : null) : beside,
      treeWidth: size('treeWidth', treeWidth, 192, 368),
      dockHeight: size('dockHeight', dockHeight, 180, 640),
      editorHeight: values['editorHeight'] is num ? size('editorHeight', editorHeight ?? 240, 120, 640) : editorHeight,
      editorWidth: size('editorWidth', editorWidth, 140, 640),
      toolWidth: size('toolWidth', toolWidth, 360, 560),
      chatWidth: size('chatWidth', chatWidth, 360, 720),
      columnWidth: size(
        'columnWidth',
        columnWidth,
        LocalSettings.terminalTabColumnMin,
        LocalSettings.terminalTabColumnMax,
      ),
    );
  }

  // Capture controls also edited via existing sidebar and terminal menus.
  WorkspaceLayout capture(LocalSettings local) => withValues({
    'theme': local.themeMode.name,
    'collapsed': local.sidebarCollapsed,
    'beside': local.sidebarCollapsedBesideTabs,
    'left': local.terminalTabPlacement == TerminalTabPlacement.left,
    'columnWidth': local.terminalTabColumnWidth,
    'columnCollapsed': local.terminalTabColumnCollapsed,
    'grouped': local.terminalTabGrouped,
    'edge': local.sidebarStyle == SidebarStyle.edgeToEdge,
    'integrated': local.workspacePanelStyle == WorkspacePanelStyle.expanded,
  });
}

final class WorkspaceLayouts {
  const WorkspaceLayouts({this.active = 'classic', this.items = WorkspaceLayout.defaults});
  final String active;
  final Map<String, WorkspaceLayout> items;
  WorkspaceLayout get current => items[active]!;
  String get next {
    final keys = items.keys.toList();
    return keys[(keys.indexOf(active) + 1) % keys.length];
  }

  Map<String, Object?> toJson() => {'active': active, 'items': items.map((id, v) => MapEntry(id, v.toJson()))};
  static WorkspaceLayouts decode(Object? raw) {
    if (raw is! Map<String, dynamic>) return const WorkspaceLayouts();
    final all = {...WorkspaceLayout.defaults};
    final entries = raw['items'];
    if (entries is Map<String, dynamic>) {
      for (final entry in entries.entries) {
        final id = entry.key, v = entry.value;
        if (v is! Map<String, dynamic>) continue;
        final builtIn = WorkspaceLayout.defaults[id];
        if (builtIn == null && !RegExp(r'^custom-[0-9]{1,20}$').hasMatch(id)) continue;
        final base = builtIn ?? WorkspaceLayout.defaults[v['preset']];
        if (base == null) continue;
        final value = base.withValues(v);
        if (builtIn != null || value.name != null) all[id] = value;
      }
    }
    final id = raw['active'];
    return WorkspaceLayouts(active: id is String && all.containsKey(id) ? id : 'classic', items: all);
  }
}

extension WorkspacePreferences on LocalSettings {
  LocalSettings changeLayout(Map<String, Object?> values) {
    final book = workspaceLayouts;
    final current = book.current.capture(this).withValues(values);
    return _applyLayout(book.active, {...book.items, book.active: current});
  }

  LocalSettings switchLayout(String id, {String? copyAs, bool removeCurrent = false}) {
    final book = workspaceLayouts;
    final current = book.current.capture(this);
    final items = {...book.items, book.active: current};
    if (copyAs != null && !items.containsKey(id)) items[id] = current.withValues({'name': copyAs});
    if (!items.containsKey(id)) return this;
    if (removeCurrent && current.name != null && id != book.active) items.remove(book.active);
    return _applyLayout(id, items);
  }

  LocalSettings resetLayout() {
    final book = workspaceLayouts;
    final base = WorkspaceLayout.defaults[book.current.preset.name]!;
    return _applyLayout(book.active, {
      ...book.items,
      book.active: base.withValues({'name': book.current.name}),
    });
  }

  LocalSettings _applyLayout(String id, Map<String, WorkspaceLayout> items) {
    final layout = items[id]!;
    return copyWith(
      workspaceLayouts: WorkspaceLayouts(active: id, items: items),
      themeMode: layout.theme ?? themeMode,
      sidebarCollapsed: layout.collapsed,
      sidebarCollapsedBesideTabs: layout.beside,
      clearSidebarBeside: layout.beside == null,
      terminalTabPlacement: layout.left ? TerminalTabPlacement.left : TerminalTabPlacement.top,
      terminalTabGrouped: layout.grouped,
      terminalTabColumnWidth: layout.columnWidth,
      terminalTabColumnCollapsed: layout.columnCollapsed,
      sidebarStyle: layout.edge ? SidebarStyle.edgeToEdge : SidebarStyle.floating,
      workspacePanelStyle: layout.integrated ? WorkspacePanelStyle.expanded : WorkspacePanelStyle.floating,
    );
  }
}
