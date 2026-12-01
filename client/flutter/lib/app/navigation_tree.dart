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
            Padding(
              key: ValueKey('navigation-child-${item.id}'),
              padding: EdgeInsetsDirectional.only(
                start: compact
                    ? 0
                    : mobile
                    ? GlassSpacing.s12
                    : GlassSpacing.s24,
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: BorderDirectional(start: BorderSide(color: tokens.surfaces.separator)),
                ),
                child: Padding(
                  padding: EdgeInsetsDirectional.only(start: compact ? 0 : GlassSpacing.s8),
                  child: buildItem(item),
                ),
              ),
            ),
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
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              GlassSpacing.s8,
              GlassSpacing.s12,
              GlassSpacing.s4,
              GlassSpacing.s4,
            ),
            child: Text(
              navigationAreaLabel(area, context.l10n),
              style: tokens.typography.caption.copyWith(color: tokens.secondaryLabel),
            ),
          ),
      buildItem(item),
    ],
  ];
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
    final icon = navigationFolderIcon(folder.icon);
    final disclosure = folder.collapsed ? Icons.chevron_right_rounded : Icons.expand_more_rounded;
    return Semantics(
      expanded: !folder.collapsed,
      child: mobile
          ? ListTile(
              minVerticalPadding: 14,
              selected: selected,
              leading: Icon(icon),
              title: Text(folder.name),
              trailing: Icon(disclosure),
              onTap: onToggle,
            )
          : GlassSidebarItem(
              icon: icon,
              label: folder.name,
              compact: compact,
              selected: selected,
              leading: compact
                  ? Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Icon(icon),
                        PositionedDirectional(end: -5, bottom: -3, child: Icon(disclosure, size: 10)),
                      ],
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(disclosure, size: 14),
                        const SizedBox(width: GlassSpacing.s4),
                        Icon(icon),
                      ],
                    ),
              onPressed: onToggle,
            ),
    );
  }
}
