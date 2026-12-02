part of 'shell.dart';

/// Projects the ordered, accessible sections into custom folders and the root.
/// Desktop passes pinned sections; mobile More also includes unpinned routes.
List<Widget> _navigationTree(
  BuildContext context,
  WidgetRef ref, {
  required String? profileId,
  required NavigationPreferences? preferences,
  required Iterable<NavigationSection> available,
  required ShellBranch active,
  required Widget Function(NavigationSection) buildItem,
  bool compact = false,
  bool mobile = false,
}) {
  final items = preferences?.ordered(available, (item) => item.id) ?? available.toList();
  final folders = {
    if (preferences != null && preferences.supported)
      for (final folder in preferences.groups) folder: <NavigationSection>[],
  };
  final root = <NavigationSection>[];
  for (final item in items) {
    final folder = preferences?.groupFor(item.id);
    (folders[folder] ?? root).add(item);
  }

  final tokens = GlassTokens.of(context);
  final starts = {
    for (final (index, item) in root.indexed)
      if (index == 0 || navigationArea(root[index - 1].branch) != navigationArea(item.branch))
        index: navigationArea(item.branch),
  };
  // Preserve custom ordering even when sections of different areas interleave.
  final showAreas = !mobile && starts.values.toSet().length == starts.length;
  return [
    for (final entry in folders.entries)
      if (entry.value.isNotEmpty) ...[
        _NavigationFolderHeader(
          key: ValueKey('${mobile ? 'mobile-nav' : 'nav'}-folder-${entry.key.id}'),
          folder: entry.key,
          compact: compact,
          mobile: mobile,
          selected: entry.key.collapsed && entry.value.any((item) => item.branch == active),
          onToggle: profileId == null
              ? null
              : () => runWithFeedback(
                  context,
                  () => ref
                      .read(navigationPreferencesControllerProvider)
                      .setGroupCollapsed(profileId, entry.key.id, !entry.key.collapsed),
                ),
        ),
        if (!entry.key.collapsed)
          for (final item in entry.value)
            if (mobile || compact)
              Padding(
                key: ValueKey('navigation-child-${item.id}'),
                padding: EdgeInsetsDirectional.only(start: mobile ? GlassSpacing.s12 : 0),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: BorderDirectional(start: BorderSide(color: tokens.surfaces.separator)),
                  ),
                  child: Padding(
                    padding: EdgeInsetsDirectional.only(start: mobile ? GlassSpacing.s8 : 0),
                    child: buildItem(item),
                  ),
                ),
              )
            else
              buildItem(item),
      ],
    for (final (index, item) in root.indexed) ...[
      if (starts[index] case final area? when showAreas)
        if (compact)
          if (index > 0 || folders.values.any((children) => children.isNotEmpty))
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: GlassSpacing.s4, vertical: GlassSpacing.s8),
              child: Divider(height: 1),
            )
          else
            const SizedBox(height: GlassSpacing.s4)
        else
          _NavigationSectionHeading(label: navigationAreaLabel(area, context.l10n)),
      buildItem(item),
    ],
  ];
}

class _NavigationSectionHeading extends StatelessWidget {
  const _NavigationSectionHeading({required this.label, this.trailing});

  final String label;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        GlassSpacing.s8,
        GlassSpacing.s12,
        GlassSpacing.s4,
        GlassSpacing.s4,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tokens.typography.caption.copyWith(color: tokens.secondaryLabel),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

class _NavigationFolderHeader extends StatelessWidget {
  const _NavigationFolderHeader({
    required this.folder,
    required this.compact,
    required this.mobile,
    required this.selected,
    required this.onToggle,
    super.key,
  });

  final NavigationGroup folder;
  final bool compact, mobile, selected;
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final glyph = navigationFolderGlyph(folder.icon);
    final disclosure = folder.collapsed ? Icons.chevron_right_rounded : Icons.expand_more_rounded;
    if (!mobile && !compact) {
      final tokens = GlassTokens.of(context);
      return Semantics(
        header: true,
        expanded: !folder.collapsed,
        child: GlassInteractive(
          onPressed: onToggle,
          selected: selected,
          builder: (_, state) => GlassFocusRing(
            visible: state.focusVisible,
            shape: GlassRadii.shape(tokens.radii.row),
            child: _NavigationSectionHeading(
              label: folder.name,
              trailing: IconTheme(
                data: IconThemeData(
                  size: 14,
                  color: selected || state.hovered || state.focusVisible
                      ? tokens.palette.accent
                      : tokens.secondaryLabel,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    glyph,
                    const SizedBox(width: GlassSpacing.s4),
                    Icon(disclosure),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    return Semantics(
      expanded: !folder.collapsed,
      child: mobile
          ? ListTile(
              minVerticalPadding: 14,
              selected: selected,
              leading: glyph,
              title: Text(folder.name),
              trailing: Icon(disclosure),
              onTap: onToggle,
            )
          : GlassSidebarItem(
              icon: Icons.folder_outlined,
              label: folder.name,
              compact: compact,
              selected: selected,
              leading: Stack(
                clipBehavior: Clip.none,
                children: [
                  glyph,
                  PositionedDirectional(end: -5, bottom: -3, child: Icon(disclosure, size: 10)),
                ],
              ),
              onPressed: onToggle,
            ),
    );
  }
}
