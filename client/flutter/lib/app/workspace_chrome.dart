part of 'shell.dart';

void _openSection(WidgetRef ref, StatefulNavigationShell shell, ShellBranch section, bool overlay) {
  if (!ref.context.mounted) return;
  if (overlay) ref.read(workspaceToolsProvider.notifier).close();
  shell.goBranch(section.index);
}

class _InfrastructureRail extends ConsumerWidget {
  const _InfrastructureRail({required this.navigationShell, required this.overlay});
  final StatefulNavigationShell navigationShell;
  final bool overlay;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final sections = ref.watch(availableNavigationSectionsProvider);
    final preferences = ref.watch(navigationPreferencesProvider);
    final synced = ref.watch(activeProfileProvider)?.isSynced ?? false;
    final active = _navigationBranch(ShellBranch.values[navigationShell.currentIndex]);
    final tools = [
      ShellBranch.terminal,
      ShellBranch.hosts,
      ShellBranch.sftp,
      ShellBranch.tunnels,
      ShellBranch.docker,
      ShellBranch.kubernetes,
      ShellBranch.databases,
      ShellBranch.monitoring,
      ShellBranch.automation,
      ShellBranch.editor,
    ];
    void go(ShellBranch section) => _openSection(ref, navigationShell, section, overlay);
    return Material(
      key: const ValueKey('infrastructure-rail'),
      color: theme.colorScheme.surfaceContainerLow,
      child: NavigationContextArea(
        child: Column(
          children: [
            Expanded(
              child: ListView(
                primary: false,
                padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
                children: [
                  for (final branch in tools)
                    for (final item in sections)
                      if (item.branch == branch &&
                          (!item.syncedOnly || synced) &&
                          (item.branch == active ||
                              (preferences?.visible(item.id, defaultVisible: item.defaultPinned) ??
                                  item.defaultPinned)))
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: GlassSidebarItem(
                            key: ValueKey('nav-${item.id}'),
                            icon: item.icon,
                            leading: navigationSectionIcon(item),
                            label: shellBranchLabel(branch, l),
                            compact: true,
                            selected: branch == active,
                            onPressed: () => go(branch),
                          ),
                        ),
                  const Divider(height: 16),
                  GlassSidebarItem(
                    key: const ValueKey('nav-all-sections'),
                    icon: Icons.apps_rounded,
                    label: l.navigationAllSections,
                    compact: true,
                    onPressed: () => showAllNavigationSections(context, onSelect: go),
                  ),
                ],
              ),
            ),
            const SyncStatusPill(compact: true),
            Padding(
              padding: const EdgeInsets.all(4),
              child: GlassSidebarItem(
                key: const ValueKey('nav-settings'),
                icon: Icons.settings_outlined,
                label: l.navSettings,
                compact: true,
                selected: active == ShellBranch.settings,
                onPressed: () => go(ShellBranch.settings),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WorkspaceHeader extends ConsumerWidget {
  const _WorkspaceHeader({
    required this.navigationShell,
    required this.location,
    required this.preset,
    required this.compact,
    required this.compactTools,
    required this.overlay,
    required this.sessionHeader,
    required this.leadingInset,
    super.key,
  });
  final StatefulNavigationShell navigationShell;
  final String location;
  final WorkspacePreset preset;
  final bool compact, compactTools, overlay, sessionHeader;
  final double leadingInset;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final tokens = GlassTokens.of(context);
    final colors = Theme.of(context).colorScheme;
    final branch = ShellBranch.values[navigationShell.currentIndex];
    final title = shellTitle(l, branch, location, ref.watch(hostByIdProvider));
    final dev = preset == WorkspacePreset.developer;
    final infra = preset == WorkspacePreset.infrastructure;
    final tab = sessionHeader ? ref.watch(terminalTabsProvider).active : null;
    final commands = ref.watch(appCommandsProvider);
    final dispatcher = ref.read(appCommandDispatcherProvider);
    final width = MediaQuery.sizeOf(context).width - leadingInset;
    final wide = width >= 940;
    void all() => showAllNavigationSections(context, onSelect: (b) => _openSection(ref, navigationShell, b, overlay));
    void search() => dispatcher.invoke(AppCommandId.commandPalette);
    Widget button(String key, IconData icon, String hint, VoidCallback action) => GlassIconButton(
      key: ValueKey(key),
      style: GlassIconButtonStyle.plain,
      icon: icon,
      iconSize: 18,
      tooltip: hint,
      onPressed: action,
    );
    final brand = InkWell(
      key: const ValueKey('workspace-sections'),
      onTap: all,
      child: Tooltip(
        message: l.navigationAllSections,
        child: width >= 770 ? const BrandMark.wordmark(height: 24) : const BrandMark.mark(size: 24),
      ),
    );
    final toggle = button(
      'toggle-sidebar',
      Icons.view_sidebar_outlined,
      sidebarToggleTooltip(l, commands, collapsed: compact),
      () => ref.read(sidebarCollapsedProvider.notifier).toggle(),
    );
    final searchField = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: dev ? 460 : 560),
      child: _SearchCapsule(
        backdrop: BackdropMode.static,
        placeholder: dev ? l.commandPalette : l.shellSearchPlaceholder,
        shortcut: commandFor(AppCommandId.commandPalette, commands).shortcutLabel,
        onPressed: search,
      ),
    );
    final Widget section = TextButton.icon(
      key: const ValueKey('workspace-section-title'),
      icon: Icon(dev ? Icons.folder_open_outlined : Icons.apps_outlined, size: 16),
      label: dev && branch == ShellBranch.editor
          ? ValueListenableBuilder(
              valueListenable: ref.watch(editorAiTargetProvider),
              builder: (context, target, _) {
                final project = target?.project;
                final file = target?.activePath;
                final caption = project == null
                    ? title
                    : [
                        project.paths.basename(project.root),
                        if (file != null) project.paths.basename(file),
                      ].join('  /  ');
                return Text(caption, maxLines: 1, overflow: TextOverflow.ellipsis);
              },
            )
          : Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      onPressed: all,
    );
    final newConnection = button(
      'new-connection',
      Icons.add_rounded,
      l.shellNewConnection,
      () => showConnectionPicker(context, ref),
    );
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        if (tab != null) SessionHeaderActions(tab: tab),
        if (tab == null && (!dev && !infra || width < 620))
          button('open-palette', Icons.search, l.commandPalette, search),
        if (infra && wide)
          GlassButton.prominent(
            key: const ValueKey('new-connection'),
            icon: Icons.add_rounded,
            label: l.commonAdd,
            tooltip: l.shellNewConnection,
            onPressed: () => showConnectionPicker(context, ref),
          )
        else if (width >= 500)
          newConnection,
        if (compactTools) CompactToolMenu(session: branch == ShellBranch.terminal),
        if (width >= 440) const WorkspaceLayoutMenu(),
        if (width >= 540) const CriticalNoticeButton(),
        if (!infra && width >= 840) const SyncStatusPill(compact: true),
        if (compact && width >= 480) const ProfileSwitcher(compact: true),
        const _OverflowMenu(),
      ],
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: dev ? colors.surface : colors.surfaceContainerLow,
        border: Border(bottom: BorderSide(color: tokens.surfaces.separator)),
      ),
      child: GlassToolbar(
        leadingInset: leadingInset,
        leadingMaxWidth: 376,
        leading: [
          if (width >= 360) brand else button('workspace-sections', Icons.apps_rounded, l.navigationAllSections, all),
          if (MediaQuery.sizeOf(context).width >= GlassSizes.compactBreakpoint) toggle,
          if (dev && wide) section,
        ],
        center: tab != null
            ? Row(
                children: [
                  if (tab.host != null) ...[
                    Icon(Icons.dns_outlined, size: 16, color: tokens.secondaryLabel),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: Text(
                      tab.displayTitle,
                      style: tokens.typography.bodyEmph,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              )
            : (dev || infra) && width >= 620
            ? Align(alignment: dev ? Alignment.center : Alignment.centerLeft, child: searchField)
            : width >= 600
            ? Align(alignment: Alignment.centerLeft, child: section)
            : null,
        trailing: [actions],
      ),
    );
  }
}
