part of 'glass_tab_strip.dart';

/// Terminal tabs as a column at the left edge of the terminal (the vertical
/// form of [GlassTabStrip]): a static `glass.thin` panel with one row per tab
/// (status dot, title, subtitle, close) and "+" with the fold toggle at the
/// bottom. The 8 px gap on its right edge resizes the column; dragging it far
/// to the left, a double click on it, or the toggle fold the column to
/// numbered icons with the status dot and the title in a tooltip.
///
/// Keyboard: ↑/↓ and Home/End move the focus between tabs, Enter/Space switch
/// to the focused tab, Shift+F10 or the Menu key open its context menu.
class GlassTabColumn extends StatefulWidget {
  const GlassTabColumn({
    required this.tabs,
    required this.activeIndex,
    required this.onSelect,
    super.key,
    this.groups,
    this.searchHint,
    this.heading,
    this.navigation,
    this.width = defaultWidth,
    this.minWidth = defaultMinWidth,
    this.maxWidth = defaultMaxWidth,
    this.collapsed = false,
    this.onClose,
    this.onContextMenu,
    this.onAdd,
    this.onResize,
    this.onCollapsedChanged,
    this.onReorder,
  });

  static const double defaultWidth = 176;
  static const double defaultMinWidth = 160;
  static const double defaultMaxWidth = 420;

  /// Panel width when folded to icons.
  static const double collapsedWidth = 44;

  /// The resize gap right of the panel (part of the widget's width).
  static const double handleWidth = GlassSpacing.s4;

  final List<GlassTab> tabs;
  final String? searchHint;
  final String? heading;
  final Widget? navigation;
  final List<({String id, String label})>? groups;
  final int? activeIndex;
  final ValueChanged<int> onSelect;
  final ValueChanged<int>? onClose;

  /// Secondary click / long press / keyboard menu on a tab, with the global
  /// anchor position.
  final void Function(int index, Offset position)? onContextMenu;
  final VoidCallback? onAdd;

  /// Moves the tab at `from` to `to`: drag and drop, or Alt+↑/↓ (desktop).
  final void Function(int from, int to)? onReorder;

  /// Panel width when expanded, kept within [minWidth]–[maxWidth]. A
  /// [maxWidth] below [minWidth] (no room beside the terminal) shows the
  /// column folded without a way to expand it.
  final double width;
  final double minWidth;
  final double maxWidth;
  final bool collapsed;

  /// The new expanded width after a drag or an accessibility increment.
  final ValueChanged<double>? onResize;

  /// Folded or expanded by the toggle, a drag or a double click on the edge.
  final ValueChanged<bool>? onCollapsedChanged;

  @override
  State<GlassTabColumn> createState() => _GlassTabColumnState();
}

typedef _ColumnLayout = ({double width, bool collapsed});

class _GlassTabColumnState extends State<GlassTabColumn> {
  static const _step = 20.0;

  final _scroll = ScrollController();
  String _query = '';
  final _closedGroups = <String>{};
  final _rowKeys = <GlobalKey>[];
  final _focusNodes = <FocusNode>[];

  /// Panel width under the pointer while the edge is dragged.
  double? _dragWidth;

  /// The last change, shown until the owner passes the new values back.
  _ColumnLayout? _local;
  bool _handleHovered = false;

  bool get _noRoom => widget.maxWidth < widget.minWidth;

  double get _maxWidth => _noRoom ? widget.minWidth : widget.maxWidth;

  double get _expandedWidth => (_local?.width ?? widget.width).clamp(widget.minWidth, _maxWidth);

  bool get _collapsed => _noRoom || (_local?.collapsed ?? widget.collapsed);

  @override
  void initState() {
    super.initState();
    _syncChildren();
    _reveal(widget.activeIndex);
  }

  @override
  void didUpdateWidget(GlassTabColumn oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncChildren();
    if (oldWidget.searchHint != widget.searchHint ||
        oldWidget.collapsed != widget.collapsed ||
        (oldWidget.maxWidth >= oldWidget.minWidth) != (widget.maxWidth >= widget.minWidth)) {
      _query = '';
    }
    if (oldWidget.width != widget.width || oldWidget.collapsed != widget.collapsed) _local = null;
    if (oldWidget.activeIndex != widget.activeIndex || oldWidget.tabs.length != widget.tabs.length) {
      final active = widget.activeIndex;
      final groups = widget.groups;
      if (active != null && groups != null && active >= 0 && active < groups.length) {
        _closedGroups.remove(groups[active].id);
      }
      _reveal(active);
    }
  }

  void _syncChildren() {
    while (_rowKeys.length < widget.tabs.length) {
      _rowKeys.add(GlobalKey());
      _focusNodes.add(FocusNode());
    }
    while (_rowKeys.length > widget.tabs.length) {
      _rowKeys.removeLast();
      // The row using it unmounts in this frame.
      final node = _focusNodes.removeLast();
      WidgetsBinding.instance.addPostFrameCallback((_) => node.dispose());
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    for (final node in _focusNodes) {
      node.dispose();
    }
    super.dispose();
  }

  /// Scrolls the row into view (only as far as needed).
  void _reveal(int? index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || index == null || index < 0 || index >= _rowKeys.length) return;
      final row = _rowKeys[index].currentContext;
      if (row == null || !row.mounted) return;
      unawaited(Scrollable.ensureVisible(row, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd));
      unawaited(Scrollable.ensureVisible(row, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart));
    });
  }

  void _focus(int index) {
    if (widget.tabs.isEmpty) return;
    final i = index.clamp(0, widget.tabs.length - 1);
    _focusNodes[i].requestFocus();
    _reveal(i);
  }

  void _menuFor(int index) {
    final box = _rowKeys[index].currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    widget.onContextMenu?.call(index, box.localToGlobal(box.size.bottomCenter(Offset.zero)));
  }

  /// Dragging below the middle between the folded and the minimum width folds.
  _ColumnLayout _preview(double width) => width < (GlassTabColumn.collapsedWidth + widget.minWidth) / 2
      ? (width: _expandedWidth, collapsed: true)
      : (width: width.clamp(widget.minWidth, _maxWidth), collapsed: false);

  void _commit(_ColumnLayout next) {
    final width = _expandedWidth;
    final collapsed = _collapsed;
    setState(() => _local = next);
    if (!next.collapsed && next.width != width) widget.onResize?.call(next.width);
    if (next.collapsed != collapsed) widget.onCollapsedChanged?.call(next.collapsed);
  }

  void _toggle() => _commit((width: _expandedWidth, collapsed: !_collapsed));

  void _dragStart(DragStartDetails _) =>
      setState(() => _dragWidth = _collapsed ? GlassTabColumn.collapsedWidth : _expandedWidth);

  void _dragUpdate(DragUpdateDetails details) {
    final width = _dragWidth;
    if (width != null) setState(() => _dragWidth = width + details.delta.dx);
  }

  void _dragEnd(DragEndDetails _) {
    final width = _dragWidth;
    if (width == null) return;
    _dragWidth = null;
    _commit(_preview(width));
  }

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    final strings = GlassStrings.of(context);
    final view = switch (_dragWidth) {
      final width? => _preview(width),
      null => (width: _expandedWidth, collapsed: _collapsed),
    };
    final folded = view.collapsed;
    final twoLines = widget.tabs.any((tab) => tab.subtitle != null);
    final menu = widget.onContextMenu;
    final groups = folded ? null : widget.groups;
    assert(groups == null || groups.length == widget.tabs.length);
    final children = <int?, List<int>>{};
    for (final (i, tab) in widget.tabs.indexed) {
      (children[tab.parentIndex] ??= []).add(i);
    }
    final depth = List.filled(widget.tabs.length, 0);
    final order = <int>[];
    void visit(int? parent, int level) {
      for (final i in children[parent] ?? const <int>[]) {
        order.add(i);
        depth[i] = level;
        visit(i, level + 1);
      }
    }

    visit(null, 0);
    final search = !folded && widget.searchHint != null;
    if (search && _query.isNotEmpty) {
      order.removeWhere((index) {
        final tab = widget.tabs[index];
        return ![
          tab.title,
          tab.subtitle,
          groups?[index].label,
        ].whereType<String>().any((s) => s.toLowerCase().contains(_query));
      });
    }
    final members = <String, List<int>>{};
    if (groups != null) {
      for (final i in order) {
        (members[groups[i].id] ??= []).add(i);
      }
    }
    final visible = groups == null
        ? order
        : [
            for (final entry in members.entries)
              if (!_closedGroups.contains(entry.key)) ...entry.value,
          ];
    void focusRelative(int i, int delta) {
      if (visible.isNotEmpty) _focus(visible[(visible.indexOf(i) + delta).clamp(0, visible.length - 1)]);
    }

    void move(int from, int to) {
      if (widget.tabs[from].parentIndex == widget.tabs[to].parentIndex &&
          (groups == null || groups[from].id == groups[to].id)) {
        widget.onReorder?.call(from, to);
      }
    }

    void moveRelative(int i, int delta) {
      final siblings = children[widget.tabs[i].parentIndex]!
          .where((j) => groups == null || groups[i].id == groups[j].id)
          .toList();
      final to = siblings.indexOf(i) + delta;
      if (to >= 0 && to < siblings.length) move(i, siblings[to]);
    }

    final rows = [
      for (final (i, tab) in widget.tabs.indexed)
        KeyedSubtree(
          key: _rowKeys[i],
          child: GestureDetector(
            key: tab.key,
            behavior: HitTestBehavior.translucent,
            onSecondaryTapUp: menu == null ? null : (details) => menu(i, details.globalPosition),
            onLongPressStart: menu == null ? null : (details) => menu(i, details.globalPosition),
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.arrowDown): () => focusRelative(i, 1),
                const SingleActivator(LogicalKeyboardKey.arrowUp): () => focusRelative(i, -1),
                const SingleActivator(LogicalKeyboardKey.home): () => _focus(visible.first),
                const SingleActivator(LogicalKeyboardKey.end): () => _focus(visible.last),
                if (menu != null) ...{
                  const SingleActivator(LogicalKeyboardKey.f10, shift: true): () => _menuFor(i),
                  const SingleActivator(LogicalKeyboardKey.contextMenu): () => _menuFor(i),
                },
                if (widget.onReorder != null) ...{
                  const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () {
                    moveRelative(i, -1);
                  },
                  const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () {
                    moveRelative(i, 1);
                  },
                },
              },
              child: GlassTabDrag(
                index: i,
                axis: Axis.vertical,
                onReorder: widget.onReorder == null ? null : move,
                child: _ColumnTab(
                  tab: tab,
                  number: i + 1,
                  active: i == widget.activeIndex,
                  folded: folded,
                  twoLines: twoLines,
                  grouped: groups != null,
                  depth: depth[i],
                  focusNode: _focusNodes[i],
                  onSelect: () => widget.onSelect(i),
                  onClose: widget.onClose == null ? null : () => widget.onClose!(i),
                ),
              ),
            ),
          ),
        ),
    ];
    final Widget? add = widget.onAdd == null
        ? null
        : GlassIconButton(
            key: const ValueKey('glass-tab-add'),
            icon: Icons.add_rounded,
            tooltip: strings.newTab,
            size: GlassSizes.tab,
            iconSize: GlassSizes.iconRow,
            onPressed: widget.onAdd,
          );
    final Widget? toggle = widget.onCollapsedChanged == null || _noRoom
        ? null
        : GlassIconButton(
            key: const ValueKey('glass-tab-column-toggle'),
            icon: folded ? Icons.keyboard_double_arrow_right_rounded : Icons.keyboard_double_arrow_left_rounded,
            tooltip: folded ? strings.tabColumnExpand : strings.tabColumnCollapse,
            style: GlassIconButtonStyle.plain,
            size: GlassSizes.tab,
            iconSize: GlassSizes.iconRow,
            onPressed: _toggle,
          );
    final footer = folded
        ? Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ?add,
              if (add != null && toggle != null) const SizedBox(height: GlassSpacing.s4),
              ?toggle,
            ],
          )
        : Row(children: [if (widget.heading == null) ?add, const Spacer(), ?toggle]);
    final panel = GlassSurface(
      key: const ValueKey('glass-tab-column'),
      variant: GlassVariant.thin,
      shape: GlassRadii.shape(widget.heading == null ? tokens.radii.card : 0),
      shadows: widget.heading == null,
      tint: widget.heading == null ? null : Theme.of(context).colorScheme.surfaceContainerLow,
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        label: strings.openTerminalTabs(widget.tabs.length),
        child: Padding(
          padding: const EdgeInsets.all(GlassSpacing.s4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (search)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: TextField(
                    key: const ValueKey('layout-session-search'),
                    decoration: InputDecoration(
                      hintText: widget.searchHint,
                      isDense: true,
                      prefixIcon: const Icon(Icons.search, size: 16),
                    ),
                    onChanged: (text) => setState(() => _query = text.trim().toLowerCase()),
                  ),
                ),
              if (!folded && widget.heading != null)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(8, 4, 0, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          widget.heading!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: tokens.typography.bodyEmph,
                        ),
                      ),
                      ?add,
                      ?toggle,
                    ],
                  ),
                ),
              Expanded(
                child: FocusTraversalGroup(
                  child: SingleChildScrollView(
                    key: const ValueKey('glass-tab-column-scroll'),
                    controller: _scroll,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: groups == null
                          ? [for (final i in order) rows[i]]
                          : [
                              for (final entry in members.entries) ...[
                                Semantics(
                                  expanded: !_closedGroups.contains(entry.key),
                                  button: true,
                                  child: InkWell(
                                    onTap: () => setState(() {
                                      if (!_closedGroups.remove(entry.key)) _closedGroups.add(entry.key);
                                    }),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                                      child: Row(
                                        children: [
                                          Icon(
                                            _closedGroups.contains(entry.key)
                                                ? Icons.chevron_right_rounded
                                                : Icons.expand_more_rounded,
                                            size: 16,
                                            color: tokens.secondaryLabel,
                                          ),
                                          const SizedBox(width: 4),
                                          Expanded(
                                            child: Text(
                                              groups[entry.value.first].label,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: tokens.typography.callout.copyWith(color: tokens.secondaryLabel),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                                if (!_closedGroups.contains(entry.key))
                                  for (final i in entry.value) rows[i],
                              ],
                            ],
                    ),
                  ),
                ),
              ),
              if (!folded && widget.navigation != null && MediaQuery.sizeOf(context).height >= 340) widget.navigation!,
              if ((folded || widget.heading == null) && (add != null || toggle != null))
                Padding(
                  padding: const EdgeInsets.only(top: GlassSpacing.s4),
                  child: footer,
                ),
            ],
          ),
        ),
      ),
    );
    final resizable = !_noRoom;
    final handle = Semantics(
      label: strings.tabColumnResize,
      onIncrease: resizable
          ? () => _commit((
              width: folded ? _expandedWidth : (_expandedWidth + _step).clamp(widget.minWidth, _maxWidth),
              collapsed: false,
            ))
          : null,
      onDecrease: resizable && !folded
          ? () => _commit(_preview(_expandedWidth - _step < widget.minWidth ? 0 : _expandedWidth - _step))
          : null,
      child: MouseRegion(
        cursor: resizable ? SystemMouseCursors.resizeColumn : MouseCursor.defer,
        onEnter: (_) => setState(() => _handleHovered = true),
        onExit: (_) => setState(() => _handleHovered = false),
        child: GestureDetector(
          key: const ValueKey('glass-tab-column-resize'),
          behavior: HitTestBehavior.opaque,
          // The edge follows the pointer from the press, slop included.
          dragStartBehavior: DragStartBehavior.down,
          onHorizontalDragStart: resizable ? _dragStart : null,
          onHorizontalDragUpdate: resizable ? _dragUpdate : null,
          onHorizontalDragEnd: resizable ? _dragEnd : null,
          onHorizontalDragCancel: resizable ? () => setState(() => _dragWidth = null) : null,
          onDoubleTap: resizable && widget.onCollapsedChanged != null ? _toggle : null,
          child: Center(
            child: Container(
              width: 2,
              height: 40,
              decoration: BoxDecoration(
                color: resizable && (_handleHovered || _dragWidth != null)
                    ? tokens.surfaces.separator
                    : const Color(0x00000000),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        ),
      ),
    );
    return SizedBox(
      width: (folded ? GlassTabColumn.collapsedWidth : view.width) + GlassTabColumn.handleWidth,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: panel),
          SizedBox(width: GlassTabColumn.handleWidth, child: handle),
        ],
      ),
    );
  }
}

/// One row of [GlassTabColumn]: status dot, title and subtitle, close; folded
/// to its number with the dot (the title moves into the tooltip).
class _ColumnTab extends StatelessWidget {
  const _ColumnTab({
    required this.tab,
    required this.number,
    required this.active,
    required this.folded,
    required this.twoLines,
    required this.grouped,
    required this.depth,
    required this.focusNode,
    required this.onSelect,
    this.onClose,
  });

  final GlassTab tab;
  final int number;
  final bool active;
  final bool folded;
  final bool twoLines;
  final bool grouped;
  final int depth;
  final FocusNode focusNode;
  final VoidCallback onSelect;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    final p = tokens.palette;
    final shape = GlassRadii.shape(tokens.radii.row);
    final teamBar = tab.teamColor == null
        ? null
        : Container(
            width: 3,
            height: 16,
            decoration: BoxDecoration(color: tab.teamColor, borderRadius: BorderRadius.circular(2)),
          );
    final title = Text(
      tab.title,
      maxLines: depth > 0 && tab.subtitle == null ? 2 : 1,
      overflow: TextOverflow.ellipsis,
      style: tokens.typography.bodyEmph.copyWith(color: p.label),
    );
    final Widget content = folded
        ? Stack(
            children: [
              Center(
                child: Text('$number', style: tokens.typography.bodyEmph.copyWith(color: p.label)),
              ),
              PositionedDirectional(
                top: GlassSpacing.s6,
                end: GlassSpacing.s6,
                child: _StatusDot(state: tab.state, hostColor: tab.hostColor),
              ),
              if (teamBar != null) PositionedDirectional(start: 3, top: 10, child: teamBar),
            ],
          )
        : Padding(
            padding: EdgeInsetsDirectional.only(start: GlassSpacing.s8 + depth.clamp(0, 3) * 14, end: GlassSpacing.s4),
            child: Row(
              children: [
                if (teamBar != null) ...[teamBar, const SizedBox(width: GlassSpacing.s4)],
                if (grouped || depth > 0)
                  SizedBox(
                    width: 23,
                    height: 23,
                    child: Stack(
                      children: [
                        Center(
                          child: Icon(
                            depth > 0 ? Icons.layers_outlined : Icons.dns_outlined,
                            size: 18,
                            color: active ? Theme.of(context).colorScheme.primary : tokens.secondaryLabel,
                          ),
                        ),
                        PositionedDirectional(
                          top: 0,
                          end: 0,
                          child: _StatusDot(state: tab.state, hostColor: tab.hostColor),
                        ),
                      ],
                    ),
                  )
                else
                  _StatusDot(state: tab.state, hostColor: tab.hostColor),
                const SizedBox(width: GlassSpacing.s8),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      title,
                      if (tab.subtitle != null)
                        Text(
                          tab.subtitle!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: tokens.typography.callout.copyWith(color: tokens.secondaryLabel),
                        ),
                    ],
                  ),
                ),
                if (onClose != null)
                  GlassIconButton(
                    icon: Icons.close_rounded,
                    tooltip: GlassStrings.of(context).closeTab,
                    style: GlassIconButtonStyle.plain,
                    size: 20,
                    iconSize: 14,
                    onPressed: onClose,
                  ),
              ],
            ),
          );
    Widget row = GlassInteractive(
      focusNode: focusNode,
      onPressed: onSelect,
      selected: active,
      minHitSize: 0,
      semanticLabel: [tab.title, ?tab.subtitle, ?tab.tooltip].join(', '),
      builder: (context, state) {
        final bg = active
            ? tokens.surfaces.segmentThumb
            : state.hovered
            ? tokens.surfaces.fillHover
            : const Color(0x00000000);
        return GlassFocusRing(
          visible: state.focusVisible,
          shape: shape,
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: bg,
              shape: shape,
              shadows: active ? const [BoxShadow(color: Color(0x1F000000), offset: Offset(0, 1), blurRadius: 3)] : null,
            ),
            child: SizedBox(
              width: double.infinity,
              height: folded ? 36 : (twoLines || depth > 0 ? 44 : GlassSizes.sidebarRow),
              child: content,
            ),
          ),
        );
      },
    );
    // Folded rows carry the title in the tooltip; expanded rows the state.
    final tooltip = folded || depth > 0 ? [tab.title, ?tab.subtitle, ?tab.tooltip].join('\n') : tab.tooltip;
    if (tooltip != null) row = Tooltip(message: tooltip, child: row);
    if (tab.attention && !active) row = _AttentionPulse(shape: shape, child: row);
    return Padding(padding: const EdgeInsets.symmetric(vertical: 1), child: row);
  }
}
