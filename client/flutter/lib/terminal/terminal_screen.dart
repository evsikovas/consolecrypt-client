import 'dart:async';

import 'package:consolecrypt/ai/terminal_attachment.dart';
import 'package:consolecrypt/app/commands.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/navigation_customization.dart'
    show appearanceSettingsProvider, showAllNavigationSections;
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/sidebar_state.dart';
import 'package:consolecrypt/app/theme.dart';
import 'package:consolecrypt/app/workspace_tools.dart' show MobileSessionActions, SessionToolButton;
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/core/widgets/secret_field.dart';
import 'package:consolecrypt/core/widgets/security_widgets.dart';
import 'package:consolecrypt/core/widgets/workspace_frame.dart';
import 'package:consolecrypt/sftp/sftp_controller.dart';
import 'package:consolecrypt/teams/team_providers.dart';
import 'package:consolecrypt/terminal/infrastructure_workspace.dart';
import 'package:consolecrypt/terminal/terminal_context_menu.dart';
import 'package:consolecrypt/terminal/terminal_find.dart';
import 'package:consolecrypt/terminal/terminal_minimal_mode.dart';
import 'package:consolecrypt/terminal/terminal_pane.dart';
import 'package:consolecrypt/terminal/terminal_split_panes.dart';
import 'package:consolecrypt/terminal/terminal_status_bar.dart';
import 'package:consolecrypt/terminal/terminal_tab_subtitle.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:consolecrypt/terminal/terminal_target_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart';

class TerminalScreen extends ConsumerStatefulWidget {
  const TerminalScreen({super.key});

  @override
  ConsumerState<TerminalScreen> createState() => _TerminalScreenState();
}

class _TerminalScreenState extends ConsumerState<TerminalScreen> {
  /// Keeps the terminal panes (focus, selection, scroll) when the tabs move
  /// between the row and the column.
  final _card = GlobalKey();
  late final SidebarCollapsed _sidebar;

  @override
  void initState() {
    super.initState();
    _sidebar = ref.read(sidebarCollapsedProvider.notifier);
  }

  @override
  void dispose() {
    final sidebar = _sidebar;
    scheduleMicrotask(() => sidebar.setBesideTabs(false));
    super.dispose();
  }

  Future<void> _newTab() async {
    final profile = ref.read(activeProfileProvider)?.id;
    final target = await showTerminalTargetPicker(context);
    if (target == null ||
        !mounted ||
        profile != ref.read(activeProfileProvider)?.id ||
        ref.read(appStageProvider) != AppStage.unlocked) {
      return;
    }
    await runWithFeedback(context, () => ref.read(terminalTabsProvider.notifier).openTarget(target));
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(terminalTabsProvider);
    // Offstage shell branches disable tickers: that is "not on screen" for
    // the unseen-activity markers.
    final visible = TickerMode.valuesOf(context).enabled;
    final placement = AppWindowLayout.isPhone(context)
        ? TerminalTabPlacement.top
        : ref.watch(localSettingsProvider.select((s) => s.value?.terminalTabPlacement)) ?? TerminalTabPlacement.top;
    final column = placement == TerminalTabPlacement.left && state.tabs.isNotEmpty;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(terminalTabsProvider.notifier).setViewing(visible);
      // The app sidebar folds next to the tab column (the user's choice wins).
      _sidebar.setBesideTabs(visible && column);
    });
    final l10n = context.l10n;
    final minimal = ref.watch(terminalMinimalModeProvider);
    final macTitlebar = minimal && AppPlatform.isMacOS && GlassScope.of(context).unifiedTitlebar;
    final layout = ref.watch(localSettingsProvider.select((s) => s.value?.workspaceLayouts));
    final streamlined = layout?.current.preset == WorkspacePreset.minimal && !AppPlatform.isMobile;
    final flat = !minimal && WorkspaceFrame.flat(context);
    final pad = flat
        ? 0.0
        : minimal || streamlined
        ? 4.0
        : AppWindowLayout.isPhone(context)
        ? 6.0
        : pagePadding(context);
    final compactSidebar = ref.watch(sidebarCollapsedProvider);
    final leftPad = !flat && column && compactSidebar ? GlassSpacing.s4 : pad;
    Widget body;
    if (state.tabs.isEmpty) {
      body = Material(
        type: MaterialType.transparency,
        child: EmptyState(
          icon: Icons.terminal_rounded,
          title: l10n.terminalEmptyTitle,
          message: AppPlatform.isMobile
              ? l10n.terminalEmptyMessage(
                  commandFor(AppCommandId.newTerminalTab, ref.watch(appCommandsProvider)).shortcutLabel,
                )
              : l10n.terminalLocalEmptyMessage,
          action: Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: GlassSpacing.s8,
            children: [
              GlassButton.prominent(
                key: const ValueKey('terminal-connect'),
                size: GlassControlSize.lg,
                onPressed: _newTab,
                icon: Icons.add_rounded,
                label: AppPlatform.isMobile ? l10n.terminalConnectToHost : l10n.terminalLocalOpen,
              ),
              ?_agentRestoreButton(context, ref),
            ],
          ),
        ),
      );
      if (minimal) {
        body = Column(
          children: [
            if (macTitlebar)
              const GlassToolbar(trailing: [_TerminalMinimalButton()])
            else
              const Align(alignment: Alignment.centerRight, child: _TerminalMinimalButton()),
            Expanded(child: body),
          ],
        );
      }
    } else {
      final active = state.active!;
      final card = Expanded(
        child: _TerminalCard(key: _card, state: state, active: active),
      );
      // Tab strip above the card (or the tab column beside it), banners
      // between them, and the terminal card below (§4.9). Context
      // menus are transient user actions.
      body = Material(
        type: MaterialType.transparency,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            leftPad,
            macTitlebar || flat
                ? 0
                : minimal
                ? 4
                : GlassSpacing.s8,
            pad,
            minimal || flat ? pad : GlassSpacing.s6,
          ),
          child: column
              ? Column(
                  children: [
                    // Keep the native titlebar in window coordinates. A toolbar
                    // beside a folded tab column would start under the traffic
                    // lights, even though it clears the column itself.
                    if (macTitlebar)
                      GlassToolbar(
                        leadingInset: GlassScope.of(context).trafficLightsLeading,
                        leading: [if (active.host != null) _TerminalSftpButton(tab: active)],
                        trailing: [_SessionToolbar(tab: active)],
                      ),
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _TerminalTabs(
                            state: state,
                            active: active,
                            onNewTab: _newTab,
                            placement: placement,
                            // The terminal keeps at least 360 px beside the column
                            // (the shell sizes MediaQuery to the content area).
                            maxColumnWidth:
                                MediaQuery.sizeOf(context).width - 2 * pad - 360 - GlassTabColumn.handleWidth,
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (!macTitlebar && (minimal || WorkspaceFrame.of(context)?.sessionHeader != true))
                                  _SessionBar(tab: active),
                                SizedBox(height: minimal || flat ? 0 : GlassSpacing.s8),
                                _SessionBanners(tab: active),
                                card,
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (macTitlebar)
                      GlassToolbar(
                        leadingInset: GlassScope.of(context).trafficLightsLeading,
                        leadingMaxWidth: 0,
                        padding: const EdgeInsets.only(right: 40),
                        center: _TerminalTabs(state: state, active: active, onNewTab: _newTab, placement: placement),
                      )
                    else
                      _TerminalTabs(state: state, active: active, onNewTab: _newTab, placement: placement),
                    SizedBox(
                      height: flat
                          ? 0
                          : minimal
                          ? 4
                          : GlassSpacing.s8,
                    ),
                    _SessionBanners(tab: active),
                    card,
                    if (AppWindowLayout.isPhone(context)) _MobileTerminalKeys(tab: active),
                  ],
                ),
        ),
      );
    }
    if (!minimal && !AppPlatform.isMobile && layout != null && (layout.current.tree || layout.current.dock)) {
      body = InfrastructureWorkspace(key: ValueKey(layout.active), layout: layout.current, child: body);
    }
    // Streaming output repaints every frame: all chrome stays static while
    // the terminal is visible (§3 rule 1, §6.6).
    return GlassBlurSuppressor(
      budget: GlassScope.of(context).budget,
      child: minimal
          ? ColoredBox(
              key: const ValueKey('terminal-minimal-workspace'),
              color: _terminalBackground(ref, context),
              child: body,
            )
          : body,
    );
  }
}

Widget? _agentRestoreButton(BuildContext context, WidgetRef ref) {
  final saved = ref.watch(localSettingsProvider.select((s) => s.value?.agentTabs));
  if (saved == null || saved.isEmpty) return null;
  final profile = ref.watch(activeProfileProvider)?.id.value;
  final vault = ref.watch(vaultStatusProvider).value;
  if (profile == null || vault?.isUnlocked != true) return null;
  final prefix = '$profile/${vault!.vaultId?.value}/';
  final hosts = {for (final host in ref.watch(hostsProvider).value ?? const <Host>[]) host.id.value: host};
  final controller = ref.watch(terminalTabsProvider.notifier);
  ref.watch(terminalTabsProvider.select((s) => s.revision));
  final entries = <String, Host>{};
  for (final key in saved.keys.where((k) => k.startsWith(prefix))) {
    final parts = key.substring(prefix.length).split('/');
    if (parts.length == 2 && parts.last.isNotEmpty && !controller.hasAgentBookmark(key)) {
      final host = hosts[parts.first];
      if (host != null) entries[key] = host;
    }
  }
  if (entries.isEmpty) return null;
  final label = context.l10n.sessionAgentRestoreTab;
  Widget button(String tooltip, VoidCallback onPressed) => GlassIconButton(
    key: const ValueKey('restore-agent-tab'),
    icon: Icons.restore_rounded,
    tooltip: tooltip,
    style: GlassIconButtonStyle.plain,
    size: GlassSizes.tab,
    iconSize: GlassSizes.iconRow,
    onPressed: onPressed,
  );

  void restore(String key) {
    if (context.mounted) runWithFeedback(context, () => controller.restoreAgent(key, entries[key]!));
  }

  if (entries.length == 1) {
    final entry = entries.entries.single;
    return button('$label · ${entry.value.name}', () => restore(entry.key));
  }
  return GlassMenuButton<String>(
    entries: [
      for (final entry in entries.entries)
        GlassMenuItem(
          value: entry.key,
          label: entry.value.name,
          subtitle: entry.key.split('/').last.characters.take(8).toString(),
        ),
    ],
    onSelected: restore,
    builder: (_, open) => button(label, open),
  );
}

/// The open terminals as the tab strip above the terminal or, on desktop, as
/// the resizable tab column at its left edge (Settings → Terminal).
class _TerminalTabs extends ConsumerWidget {
  const _TerminalTabs({
    required this.state,
    required this.active,
    required this.onNewTab,
    required this.placement,
    this.maxColumnWidth = LocalSettings.terminalTabColumnMax,
  });

  final TerminalTabsState state;
  final TerminalTab active;
  final VoidCallback onNewTab;
  final TerminalTabPlacement placement;
  final double maxColumnWidth;

  static GlassTabState _state(TerminalTab tab) => switch (tab.state) {
    SessionConnectionState.connected => GlassTabState.connected,
    SessionConnectionState.connecting ||
    SessionConnectionState.reconnecting ||
    SessionConnectionState.awaitingHostKey ||
    SessionConnectionState.awaitingPassword => GlassTabState.reconnecting,
    SessionConnectionState.disconnected => GlassTabState.disconnected,
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = GlassStrings.of(context);
    final controller = ref.read(terminalTabsProvider.notifier);
    final subtitleMode =
        ref.watch(localSettingsProvider.select((s) => s.value?.terminalTabSubtitle)) ?? TerminalTabSubtitle.name;
    final grouped =
        (placement == TerminalTabPlacement.left || AppWindowLayout.isPhone(context)) &&
        (ref.watch(localSettingsProvider.select((s) => s.value?.terminalTabGrouped)) ?? false);
    final framed = WorkspaceFrame.of(context)?.preset;
    final sessionList = framed == WorkspacePreset.minimal;
    String titleFor(TerminalTab tab) =>
        (grouped || framed == WorkspacePreset.infrastructure) &&
            tab.sshParent == null &&
            tab.customTitle == null &&
            (tab.host?.name.trim().isNotEmpty ?? false)
        ? tab.host!.name
        : tab.displayTitle;
    String? subtitleFor(TerminalTab tab) {
      final subtitle = terminalTabSubtitle(context, tab, subtitleMode);
      if (subtitle != titleFor(tab)) return subtitle;
      return sessionList && tab.displayTitle != subtitle ? tab.displayTitle : null;
    }

    final indices = {for (final (i, tab) in state.tabs.indexed) tab: i};
    final tabs = [
      for (final (i, tab) in state.tabs.indexed)
        GlassTab(
          key: ValueKey('tab-${tab.target.label}-$i'),
          title: titleFor(tab),
          parentIndex: indices[tab.sshParent?.owner ?? tab.sshParent],
          teamColor: switch (tab.host) {
            final host? => teamColor(teamOf(ref, host.id)?.color),
            null => null,
          },
          attention: tab.anyAttention,
          subtitle: subtitleFor(tab),
          state: _state(tab),
          tooltip: switch (_state(tab)) {
            GlassTabState.connected => strings.tabConnected,
            GlassTabState.reconnecting => strings.tabReconnecting,
            GlassTabState.disconnected => strings.tabDisconnected,
            GlassTabState.none => null,
          },
        ),
    ];
    final activeIndex = state.activeIndex.clamp(0, state.tabs.length - 1);
    void menu(int i, Offset position) => unawaited(_tabMenu(context, ref, state.tabs[i], i, position));
    final folders = grouped ? ref.watch(groupByIdProvider) : null;
    final hosts = grouped ? ref.watch(hostByIdProvider) : null;
    ({String id, String label}) groupOf(TerminalTab tab) {
      if (tab.isLocal) return (id: 'local', label: context.l10n.terminalLocalComputer);
      final host = hosts?[tab.host?.id] ?? tab.host;
      final folder = folders?[host?.groupId];
      return folder == null
          ? (id: 'ungrouped', label: context.l10n.inventoryUngrouped)
          : (id: folder.id.value, label: folder.name);
    }

    if (placement == TerminalTabPlacement.left) {
      final layout = ref.watch(
        localSettingsProvider.select((s) => (s.value?.terminalTabColumnWidth, s.value?.terminalTabColumnCollapsed)),
      );
      final settings = ref.read(settingsServiceProvider);
      final simple =
          ref.watch(localSettingsProvider.select((s) => s.value?.workspaceLayouts.current.preset)) ==
          WorkspacePreset.minimal;
      return GlassTabColumn(
        heading: simple ? context.l10n.agentSessionList : null,
        navigation: simple ? const _SessionNavigation() : null,
        searchHint: simple ? context.l10n.commonSearch : null,
        groups: grouped ? state.tabs.map(groupOf).toList() : null,
        key: const ValueKey('terminal-tab-column'),
        tabs: tabs,
        activeIndex: activeIndex,
        width: layout.$1 ?? LocalSettings.terminalTabColumnDefault,
        minWidth: LocalSettings.terminalTabColumnMin,
        maxWidth: maxColumnWidth.clamp(0, LocalSettings.terminalTabColumnMax),
        collapsed: layout.$2 ?? false,
        onSelect: controller.activate,
        onClose: state.tabs.length > 1 ? (i) => controller.closeTab(state.tabs[i]) : null,
        onContextMenu: menu,
        onAdd: onNewTab,
        onReorder: controller.moveTab,
        onResize: (width) => runWithFeedback(
          context,
          () => settings.updateLocal(settings.currentLocal.copyWith(terminalTabColumnWidth: width)),
        ),
        onCollapsedChanged: (collapsed) => runWithFeedback(
          context,
          () => settings.updateLocal(settings.currentLocal.copyWith(terminalTabColumnCollapsed: collapsed)),
        ),
      );
    }
    final strip = GlassTabStrip(
      activeIndex: activeIndex,
      tabs: tabs,
      onSelect: controller.activate,
      onClose: state.tabs.length > 1 ? (i) => controller.closeTab(state.tabs[i]) : null,
      onContextMenu: menu,
      onAdd: onNewTab,
      onReorder: controller.moveTab,
      trailing: AppWindowLayout.isPhone(context) ? null : _SessionToolbar(tab: active),
    );
    if (AppWindowLayout.isPhone(context)) {
      return Row(
        children: [
          if (grouped)
            PopupMenuButton<TerminalTab>(
              key: const ValueKey('terminal-session-folders'),
              tooltip: context.l10n.sessionGroupTabs,
              icon: const Icon(Icons.folder_open_rounded),
              itemBuilder: (context) {
                final groups = <({String id, String label}), List<TerminalTab>>{};
                for (final tab in state.tabs) {
                  (groups[groupOf(tab)] ??= []).add(tab);
                }
                return [
                  for (final group in groups.entries) ...[
                    PopupMenuItem(enabled: false, child: Text(group.key.label)),
                    for (final tab in group.value)
                      CheckedPopupMenuItem(value: tab, checked: tab == active, child: Text(titleFor(tab))),
                  ],
                ];
              },
              onSelected: (tab) {
                if (!context.mounted) return;
                final index = ref.read(terminalTabsProvider).tabs.indexOf(tab);
                if (index >= 0) controller.activate(index);
              },
            ),
          Expanded(child: strip),
          ?_agentRestoreButton(context, ref),
          TerminalFindButton(tab: active),
          TerminalEncodingButton(tab: active),
          if (ref.watch(activeSshTerminalProvider) != null) ...[
            const SizedBox(width: GlassSpacing.s4),
            const _ServerMetricsButton(),
          ],
        ],
      );
    }
    if (active.host == null) return strip;
    return Row(
      children: [
        _TerminalSftpButton(tab: active),
        const SizedBox(width: GlassSpacing.s4),
        Expanded(child: strip),
      ],
    );
  }
}

/// Thin bar above the terminal next to the tab column: the active tab's
/// title and subtitle (also while the column is folded to icons) and the
/// session tools of the tab-strip row.
class _SessionBar extends ConsumerWidget {
  const _SessionBar({required this.tab});

  final TerminalTab tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(terminalMinimalModeProvider)) {
      return SizedBox(
        height: GlassSizes.tabTrack,
        child: Row(
          children: [
            if (tab.host != null) _TerminalSftpButton(tab: tab),
            Expanded(
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: _SessionToolbar(tab: tab),
                ),
              ),
            ),
          ],
        ),
      );
    }
    final tokens = GlassTokens.of(context);
    final subtitleMode =
        ref.watch(localSettingsProvider.select((s) => s.value?.terminalTabSubtitle)) ?? TerminalTabSubtitle.name;
    final subtitle = terminalTabSubtitle(context, tab, subtitleMode);
    return SizedBox(
      key: const ValueKey('terminal-session-bar'),
      height: GlassSizes.tabTrack,
      child: Row(
        children: [
          const SizedBox(width: GlassSpacing.s4),
          if (tab.host != null) ...[_TerminalSftpButton(tab: tab), const SizedBox(width: GlassSpacing.s4)],
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: tab.displayTitle,
                    style: tokens.typography.bodyEmph.copyWith(color: tokens.palette.label),
                  ),
                  if (subtitle != null)
                    TextSpan(
                      text: '  $subtitle',
                      style: tokens.typography.callout.copyWith(color: tokens.secondaryLabel),
                    ),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: GlassSpacing.toolbarGroupGap),
          _SessionToolbar(tab: tab),
        ],
      ),
    );
  }
}

Future<void> _openTerminalSftp(BuildContext context, WidgetRef ref, TerminalTab tab) async {
  final host = tab.host;
  if (host == null ||
      !ref.read(terminalTabsProvider).tabs.contains(tab) ||
      ref.read(appStageProvider) != AppStage.unlocked) {
    return;
  }
  final profile = ref.read(activeProfileProvider)?.id;
  await runWithFeedback(context, () async {
    await ref.read(sftpControllerProvider.notifier).connect(host);
    if (context.mounted &&
        profile == ref.read(activeProfileProvider)?.id &&
        ref.read(appStageProvider) == AppStage.unlocked) {
      context.go(AppRoutes.sftp);
    }
  });
}

class _TerminalSftpButton extends ConsumerWidget {
  const _TerminalSftpButton({required this.tab});
  final TerminalTab tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) => GlassIconButton(
    key: const ValueKey('terminal-sftp'),
    icon: Icons.folder_copy_rounded,
    tooltip: context.l10n.terminalOpenSftp,
    style: GlassIconButtonStyle.plain,
    size: GlassSizes.tab,
    iconSize: GlassSizes.iconRow,
    onPressed: () => _openTerminalSftp(context, ref, tab),
  );
}

class _ServerMetricsButton extends ConsumerWidget {
  const _ServerMetricsButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) => GlassIconButton(
    key: const ValueKey('terminal-server-info'),
    icon: Icons.show_chart_rounded,
    tooltip: context.l10n.hostMetricsTitle,
    style: GlassIconButtonStyle.plain,
    size: GlassSizes.tab,
    selected: ref.watch(workspaceToolsProvider.select((s) => s.selected == WorkspaceTool.server)),
    onPressed: () => ref.read(workspaceToolsProvider.notifier).toggle(WorkspaceTool.server),
  );
}

Future<void> _tabMenu(BuildContext context, WidgetRef ref, TerminalTab tab, int index, Offset position) async {
  final l10n = context.l10n;
  final controller = ref.read(terminalTabsProvider.notifier);
  final count = ref.read(terminalTabsProvider).tabs.length;
  final action = await showGlassMenu<String>(
    context: context,
    anchor: position & const Size(1, 1),
    entries: [
      if (tab.host != null) ...[
        GlassMenuItem(
          key: const ValueKey('terminal-tab-sftp'),
          value: 'sftp',
          label: l10n.terminalOpenSftp,
          icon: Icons.folder_copy_rounded,
        ),
        const GlassMenuDivider(),
      ],
      GlassMenuItem(
        key: const ValueKey('terminal-tab-rename'),
        value: 'rename',
        label: l10n.terminalTabRename,
        icon: Icons.drive_file_rename_outline,
      ),
      if (tab.customTitle != null)
        GlassMenuItem(value: 'reset', label: l10n.terminalTabResetName, icon: Icons.undo_rounded),
      GlassMenuItem(
        key: const ValueKey('terminal-tab-duplicate'),
        value: 'duplicate',
        label: l10n.terminalTabDuplicate,
        icon: Icons.copy_all_outlined,
      ),
      const GlassMenuDivider(),
      GlassMenuItem(
        key: const ValueKey('terminal-tab-close'),
        value: 'close',
        label: l10n.terminalTabClose,
        icon: Icons.close_rounded,
      ),
      GlassMenuItem(value: 'others', label: l10n.terminalTabCloseOthers, enabled: count > 1),
      GlassMenuItem(value: 'right', label: l10n.terminalTabCloseRight, enabled: index < count - 1),
    ],
  );
  if (!context.mounted || action == null) return;
  switch (action) {
    case 'sftp':
      await _openTerminalSftp(context, ref, tab);
    case 'rename':
      final name = await showTextInputDialog(context, title: l10n.terminalTabRenameTitle, initial: tab.displayTitle);
      if (name != null) controller.rename(tab, name);
    case 'reset':
      controller.rename(tab, null);
    case 'duplicate':
      await controller.duplicate(tab);
    case 'close':
      await controller.closeTab(tab);
    case 'others':
      await controller.closeOthers(tab);
    case 'right':
      await controller.closeToRight(tab);
  }
}

/// Section shortcuts at the foot of the minimal session list.
class _SessionNavigation extends ConsumerWidget {
  const _SessionNavigation();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 16),
        GlassSidebarItem(
          key: const ValueKey('session-sections'),
          label: l.navigationAllSections,
          icon: Icons.apps_outlined,
          compact: false,
          onPressed: () => showAllNavigationSections(
            context,
            onSelect: (b) {
              if (context.mounted) StatefulNavigationShell.of(context).goBranch(b.index);
            },
          ),
        ),
        GlassSidebarItem(
          key: const ValueKey('session-settings'),
          label: l.navSettings,
          icon: Icons.settings_outlined,
          compact: false,
          onPressed: () => ref.read(appCommandDispatcherProvider).invoke(AppCommandId.openSettings),
        ),
      ],
    );
  }
}

class SessionHeaderActions extends StatelessWidget {
  const SessionHeaderActions({required this.tab, super.key});
  final TerminalTab tab;
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (tab.host != null) _TerminalSftpButton(tab: tab),
      _SessionToolbar(tab: tab, inline: true),
    ],
  );
}

class _SessionToolbar extends ConsumerWidget {
  const _SessionToolbar({required this.tab, this.inline = false});
  final bool inline;

  final TerminalTab tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final minimal = !AppWindowLayout.isPhone(context) && ref.watch(terminalMinimalModeProvider);
    final actions = <Widget>[
      ?_agentRestoreButton(context, ref),
      TerminalFindButton(tab: tab),
      if (AppPlatform.isAndroid && !AppWindowLayout.isPhone(context)) const _TerminalKeyboardButton(),
      TerminalEncodingButton(tab: tab),
      if (minimal) _MinimalTerminalMenu(tab: tab),
      if (minimal && ref.watch(activeSshTerminalProvider) != null) ...[
        const _ServerMetricsButton(),
        const SessionToolButton(tool: WorkspaceTool.systemd, inTerminal: true),
        const SessionToolButton(tool: WorkspaceTool.scheduler, inTerminal: true),
        if (ref.watch(sessionAgentSupportedProvider))
          const SessionToolButton(tool: WorkspaceTool.agent, inTerminal: true),
      ],
      if (!minimal) ...[
        GlassIconButton(
          key: const ValueKey('terminal-snippets'),
          icon: Icons.code_rounded,
          tooltip: l10n.terminalSnippets,
          style: GlassIconButtonStyle.plain,
          size: GlassSizes.tab,
          iconSize: GlassSizes.iconRow,
          onPressed: () => ref.read(workspaceToolsProvider.notifier).toggle(WorkspaceTool.snippets),
        ),
        GlassIconButton(
          key: const ValueKey('terminal-ask-ai'),
          icon: Icons.auto_awesome_rounded,
          tooltip: l10n.terminalAskAi,
          style: GlassIconButtonStyle.plain,
          size: GlassSizes.tab,
          iconSize: GlassSizes.iconRow,
          onPressed: () {
            final selection = tab.selectedText;
            final attachment = ref.read(terminalAttachmentProvider.notifier);
            if (selection == null) {
              attachment.clear();
            } else {
              attachment.attach(tab, selection);
            }
            ref.read(workspaceToolsProvider.notifier).open(WorkspaceTool.ai);
          },
        ),
        if (AppWindowLayout.isPhone(context) && tab.host != null) _TerminalSftpButton(tab: tab),
      ],
      if (!AppWindowLayout.isPhone(context)) ...[
        ...terminalSplitButtons(
          context,
          tab,
          (axis) => unawaited(runWithFeedback(context, () => ref.read(terminalTabsProvider.notifier).split(tab, axis))),
        ),
        const _TerminalMinimalButton(),
      ],
    ];
    if (inline || !minimal && WorkspaceFrame.flat(context)) {
      return Row(mainAxisSize: MainAxisSize.min, spacing: 4, children: actions);
    }
    return GlassToolbarGroup(children: actions);
  }
}

class _TerminalMinimalButton extends ConsumerWidget {
  const _TerminalMinimalButton();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final minimal = ref.watch(terminalMinimalModeProvider);
    final command = commandFor(AppCommandId.toggleTerminalMinimalMode, ref.watch(appCommandsProvider));
    final label = minimal ? context.l10n.terminalMinimalExit : context.l10n.terminalMinimalMode;
    return GlassIconButton(
      key: const ValueKey('terminal-minimal-toggle'),
      icon: minimal ? Icons.fullscreen_exit_rounded : Icons.filter_center_focus_rounded,
      tooltip: command.shortcutLabel.isEmpty
          ? label
          : context.l10n.shellActionWithShortcut(label, command.shortcutLabel),
      style: GlassIconButtonStyle.plain,
      size: GlassSizes.tab,
      iconSize: GlassSizes.iconRow,
      onPressed: () => ref.read(terminalMinimalModeProvider.notifier).toggle(),
    );
  }
}

class _MinimalTerminalMenu extends ConsumerWidget {
  const _MinimalTerminalMenu({required this.tab});
  final TerminalTab tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final placement = ref.watch(localSettingsProvider).value?.terminalTabPlacement ?? TerminalTabPlacement.top;
    return GlassMenuButton<String>(
      key: const ValueKey('terminal-minimal-menu'),
      entries: [
        GlassMenuItem(
          value: 'top',
          label: l.terminalMinimalTabsTop,
          icon: placement == TerminalTabPlacement.top ? Icons.check : Icons.tab_rounded,
        ),
        GlassMenuItem(
          value: 'left',
          label: l.terminalMinimalTabsLeft,
          icon: placement == TerminalTabPlacement.left ? Icons.check : Icons.view_sidebar_outlined,
        ),
        const GlassMenuDivider(),
        GlassMenuItem(value: 'snippets', label: l.terminalSnippets, icon: Icons.code_rounded),
        GlassMenuItem(value: 'ai', label: l.terminalAskAi, icon: Icons.auto_awesome_rounded),
        if (tab.host != null) GlassMenuItem(value: 'sftp', label: l.terminalOpenSftp, icon: Icons.folder_copy_rounded),
      ],
      onSelected: (value) async {
        if (value == 'top' || value == 'left') {
          final settings = ref.read(settingsServiceProvider);
          unawaited(
            runWithFeedback(
              context,
              () => settings.updateLocal(
                settings.currentLocal.copyWith(
                  terminalTabPlacement: value == 'top' ? TerminalTabPlacement.top : TerminalTabPlacement.left,
                ),
              ),
            ),
          );
        } else if (value == 'ai') {
          final selection = tab.selectedText;
          final attachment = ref.read(terminalAttachmentProvider.notifier);
          if (selection == null) {
            attachment.clear();
          } else {
            attachment.attach(tab, selection);
          }
          ref.read(workspaceToolsProvider.notifier).open(WorkspaceTool.ai);
        } else if (value == 'sftp') {
          await _openTerminalSftp(context, ref, tab);
        } else {
          ref.read(workspaceToolsProvider.notifier).open(WorkspaceTool.snippets);
        }
      },
      builder: (context, open) => GlassIconButton(
        icon: Icons.tune_rounded,
        tooltip: l.terminalMinimalOptions,
        style: GlassIconButtonStyle.plain,
        size: GlassSizes.tab,
        iconSize: GlassSizes.iconRow,
        onPressed: open,
      ),
    );
  }
}

Color _terminalBackground(WidgetRef ref, BuildContext context) => AppTheme.terminalTheme(
  Theme.of(context).brightness,
  scheme: ref.watch(localSettingsProvider.select((s) => s.value?.terminalColorScheme ?? TerminalColorScheme.system)),
  custom: ref.watch(localSettingsProvider.select((s) => s.value?.customTerminalColors)),
  backgroundTint: ref.watch(appearanceSettingsProvider.select((s) => s.uiBackgroundColor)),
).background;

/// The terminal card (§4.9): the configured terminal background,
/// `r.card`, 10 px padding in the same colour, a hairline border; the
/// viewport itself is square. Connect-time prompts dock at its top on the
/// secure (opaque) material — they may overlap the terminal.
class _TerminalCard extends ConsumerWidget {
  const _TerminalCard({required this.state, required this.active, super.key});

  final TerminalTabsState state;
  final TerminalTab active;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = GlassTokens.of(context);
    final minimal = ref.watch(terminalMinimalModeProvider);
    final scheme = ref.watch(
      localSettingsProvider.select((s) => s.value?.terminalColorScheme ?? TerminalColorScheme.system),
    );
    final custom = ref.watch(localSettingsProvider.select((s) => s.value?.customTerminalColors));
    final tint = ref.watch(appearanceSettingsProvider.select((s) => s.uiBackgroundColor));
    final theme = AppTheme.terminalTheme(
      Theme.of(context).brightness,
      scheme: scheme,
      custom: custom,
      backgroundTint: tint,
    );
    final percent = AppPlatform.isMobile
        ? 0
        : ref.watch(localSettingsProvider.select((s) => s.value?.terminalWindowTransparency ?? 0));
    final showMetrics =
        active.host != null &&
        active.isConnected &&
        !active.exited &&
        (ref.watch(localSettingsProvider.select((s) => s.value?.terminalMetricsBar)) ?? true);
    final square = minimal || WorkspaceFrame.flat(context);
    final card = DecoratedBox(
      key: const ValueKey('terminal-card'),
      decoration: ShapeDecoration(
        color: percent == 0 ? theme.background : Colors.transparent,
        shape: square
            ? const RoundedRectangleBorder()
            : GlassRadii.shape(tokens.radii.card).copyWith(side: BorderSide(color: tokens.surfaces.hairlineCard)),
      ),
      child: Padding(
        padding: minimal
            ? const EdgeInsets.symmetric(horizontal: 6, vertical: 4)
            : EdgeInsets.fromLTRB(10, 10, 10, showMetrics ? 3 : 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: IndexedStack(
                index: state.activeIndex.clamp(0, state.tabs.length - 1),
                sizing: StackFit.expand,
                children: [
                  for (final tab in state.tabs)
                    tab.panes.isEmpty
                        ? TerminalSessionPane(pane: tab, active: identical(tab, state.activeTab))
                        : TerminalSplitPanes(
                            key: ValueKey('terminal-split-${tab.sessionId.value}'),
                            host: tab,
                            controller: ref.read(terminalTabsProvider.notifier),
                            sessionBuilder: (tab, active) => TerminalSessionPane(pane: tab, active: active),
                            current: identical(tab, state.activeTab),
                            foreground: theme.foreground,
                          ),
                ],
              ),
            ),
            if (showMetrics)
              TerminalStatusBar(
                history: active.hostMetrics,
                foreground: theme.foreground,
                hidden: ref.watch(localSettingsProvider.select((s) => s.value?.hiddenTerminalMetrics)) ?? const {},
                colors: ref.watch(localSettingsProvider.select((s) => s.value?.terminalMetricColors)) ?? const {},
              ),
          ],
        ),
      ),
    );
    return TerminalCardBackground(
      color: theme.background,
      percent: percent,
      radius: square ? 0 : tokens.radii.card,
      child: card,
    );
  }
}

/// Replace the ambient backdrop under this card before compositing its children.
class TerminalCardBackground extends StatelessWidget {
  const TerminalCardBackground({
    required this.color,
    required this.percent,
    required this.radius,
    required this.child,
    super.key,
  });
  final Color color;
  final int percent;
  final double radius;
  final Widget child;

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(radius),
    child: BackdropFilter(
      enabled: percent > 0,
      filter: ColorFilter.mode(color.withValues(alpha: 1 - percent / 100), BlendMode.src),
      blendMode: BlendMode.src,
      child: child,
    ),
  );
}

/// One session with its connect-time prompt docked at the top (the
/// unknown host key or the password); the prompt takes the keyboard.
class TerminalSessionPane extends StatelessWidget {
  const TerminalSessionPane({required this.pane, required this.active, super.key});

  final TerminalTab pane;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final hostKey = pane.hostKey;
    final prompt = pane.passwordPrompt;
    final Widget? docked = hostKey != null && !hostKey.changed
        ? _HostKeyPromptCard(tab: pane, hostKey: hostKey)
        : prompt != null
        ? TerminalPasswordPromptCard(
            key: ValueKey('password-prompt-${pane.sessionId.value}'),
            tab: pane,
            prompt: prompt,
          )
        : null;
    return Stack(
      children: [
        Positioned.fill(
          child: TerminalPane(
            key: ValueKey('${pane.sessionId.value}:${pane.renderGeneration}'),
            surfacePaintsBackground: true,
            tab: pane,
            active: active && docked == null,
          ),
        ),
        if (docked != null)
          Positioned(
            top: 2,
            left: 0,
            right: pane.owner != null || pane.panes.isNotEmpty ? GlassSizes.tab : 0,
            child: Center(
              child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 520), child: docked),
            ),
          ),
      ],
    );
  }
}

class _HostKeyPromptCard extends ConsumerWidget {
  const _HostKeyPromptCard({required this.tab, required this.hostKey});

  final TerminalTab tab;
  final HostKeyInfo hostKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final tokens = GlassTokens.of(context);
    final controller = ref.read(terminalTabsProvider.notifier);
    return SecureSurface(
      key: const ValueKey('host-key-prompt'),
      radius: tokens.radii.card,
      padding: const EdgeInsets.all(GlassSpacing.card),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.gpp_maybe_rounded, color: tokens.palette.warning, size: 22),
              const SizedBox(width: GlassSpacing.s8),
              Expanded(
                child: Text(
                  l10n.terminalUnknownHostTitle(hostKey.hostPattern),
                  style: tokens.typography.bodyEmph.copyWith(color: tokens.palette.label),
                ),
              ),
            ],
          ),
          const SizedBox(height: GlassSpacing.s6),
          Text(l10n.terminalUnknownHostMessage),
          const SizedBox(height: GlassSpacing.s8),
          ContentSurface(
            kind: ContentSurfaceKind.inset,
            padding: const EdgeInsets.symmetric(horizontal: GlassSpacing.s12, vertical: GlassSpacing.s8),
            child: SelectableText(
              '${hostKey.keyType}  ${hostKey.fingerprintSha256}',
              style: tokens.typography.mono.copyWith(fontSize: 12, color: tokens.palette.label),
            ),
          ),
          const SizedBox(height: GlassSpacing.s12),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: GlassSpacing.s8,
            runSpacing: GlassSpacing.s8,
            children: [
              GlassButton(
                style: GlassButtonStyle.destructiveQuiet,
                onPressed: () => controller.answerHostKey(tab, HostKeyDecision.reject),
                label: l10n.terminalHostKeyReject,
              ),
              GlassButton(
                onPressed: () => controller.answerHostKey(tab, HostKeyDecision.acceptOnce),
                label: l10n.terminalHostKeyAcceptOnce,
              ),
              GlassButton.prominent(
                key: const ValueKey('accept-host-key'),
                onPressed: () => controller.answerHostKey(tab, HostKeyDecision.acceptAndSave),
                label: l10n.terminalHostKeyAcceptAndSave,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SessionBanners extends ConsumerWidget {
  const _SessionBanners({required this.tab});

  final TerminalTab tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final controller = ref.read(terminalTabsProvider.notifier);
    final hostKey = tab.hostKey;
    Widget pad(Widget child) => Padding(
      padding: const EdgeInsets.only(bottom: GlassSpacing.s8),
      child: child,
    );
    if (tab.encodingRejected && tab.isConnected) {
      return pad(InfoBanner(message: l10n.terminalEncodingError, tone: BannerTone.warning));
    }
    if (hostKey != null && hostKey.changed) {
      // Fixed, localized security text; the core's English diagnostic
      // (tab.message) says the same and is not repeated.
      return pad(
        InfoBanner(
          key: const ValueKey('host-key-changed'),
          tone: BannerTone.danger,
          title: l10n.terminalHostKeyChangedTitle(hostKey.hostPattern),
          message: l10n.terminalHostKeyChangedMessage(hostKey.keyType, hostKey.fingerprintSha256),
          action: GlassButton.plain(onPressed: () => controller.close(tab), label: l10n.terminalCloseTab),
        ),
      );
    }
    switch (tab.state) {
      case SessionConnectionState.connecting || SessionConnectionState.reconnecting:
        // tab.message is the core's technical route description (not translated).
        final route = tab.message;
        final reconnecting = tab.state == SessionConnectionState.reconnecting;
        return pad(
          Row(
            children: [
              const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: GlassSpacing.s8),
              Expanded(
                child: Text(switch ((reconnecting, tab.agentError, route)) {
                  (true, final error?, _) => errorMessage(l10n, error),
                  (true, _, final r?) => l10n.terminalReconnectingRoute(r),
                  (true, _, null) => l10n.terminalReconnecting,
                  (false, _, final r?) => l10n.terminalConnectingRoute(r),
                  (false, _, null) => l10n.terminalConnecting,
                }),
              ),
            ],
          ),
        );
      case SessionConnectionState.disconnected:
        // Localized title; the core's English reason (tab.message) is the detail.
        return pad(
          InfoBanner(
            key: const ValueKey('reconnect-banner'),
            tone: BannerTone.warning,
            title: tab.exited ? l10n.terminalSessionEnded : l10n.terminalDisconnected,
            message: tab.agentError != null
                ? errorMessage(l10n, tab.agentError!)
                : tab.message ?? l10n.terminalConnectionClosed,
            action: Wrap(
              spacing: GlassSpacing.s4,
              children: [
                if (tab.agentSession == null || !tab.exited)
                  GlassButton.plain(
                    key: const ValueKey('reconnect'),
                    icon: Icons.refresh_rounded,
                    onPressed: () => controller.reconnect(tab),
                    label: tab.isLocal ? l10n.terminalLocalRestart : l10n.terminalReconnect,
                  ),
                GlassButton.plain(onPressed: () => controller.close(tab), label: l10n.commonClose),
              ],
            ),
          ),
        );
      case SessionConnectionState.connected ||
          SessionConnectionState.awaitingHostKey ||
          SessionConnectionState.awaitingPassword:
        return const SizedBox.shrink();
    }
  }
}

/// Connect-time password prompt (host set to "ask when connecting", or no
/// credential). The password is used once and never stored.
/// Connect-time question for an account password or, for an encrypted key
/// without a stored passphrase, the key's passphrase (TODO-05).
class TerminalPasswordPromptCard extends ConsumerStatefulWidget {
  const TerminalPasswordPromptCard({required this.tab, required this.prompt, super.key});

  final TerminalTab tab;
  final TerminalPasswordPrompt prompt;

  @override
  ConsumerState<TerminalPasswordPromptCard> createState() => TerminalPasswordPromptCardState();
}

class TerminalPasswordPromptCardState extends ConsumerState<TerminalPasswordPromptCard> {
  final _password = TextEditingController();

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final secret = SecretText(_password.text);
    _password.clear();
    await ref.read(terminalTabsProvider.notifier).answerPassword(widget.tab, secret);
  }

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    final l10n = context.l10n;
    final prompt = widget.prompt;
    final keyName = prompt.keyName;
    return SecureSurface(
      key: const ValueKey('terminal-password-prompt'),
      radius: tokens.radii.card,
      padding: const EdgeInsets.all(GlassSpacing.card),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                keyName != null ? Icons.key_rounded : Icons.password_rounded,
                color: tokens.palette.accent,
                size: 22,
              ),
              const SizedBox(width: GlassSpacing.s8),
              Expanded(
                child: Text(
                  keyName != null
                      ? l10n.terminalKeyPassphrasePromptTitle(keyName, prompt.hostLabel)
                      : l10n.terminalPasswordPromptTitle(prompt.username, prompt.hostLabel),
                  style: tokens.typography.bodyEmph.copyWith(color: tokens.palette.label),
                ),
              ),
            ],
          ),
          if (prompt.retry) ...[
            const SizedBox(height: GlassSpacing.s6),
            GateErrorText(text: keyName != null ? l10n.terminalKeyPassphraseRetry : l10n.terminalPasswordRetry),
          ],
          const SizedBox(height: GlassSpacing.s12),
          SecretField(
            key: const ValueKey('terminal-password'),
            controller: _password,
            label: keyName != null ? l10n.terminalKeyPassphraseLabel : l10n.terminalPasswordLabel,
            autofocus: true,
            helper: keyName != null ? l10n.terminalKeyPassphraseHelper : l10n.terminalPasswordHelper,
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: GlassSpacing.s12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              GlassButton(
                onPressed: () => ref.read(terminalTabsProvider.notifier).answerPassword(widget.tab, null),
                label: l10n.commonCancel,
              ),
              const SizedBox(width: GlassSpacing.s8),
              GlassButton.prominent(
                key: const ValueKey('terminal-password-submit'),
                onPressed: _submit,
                label: l10n.commonConnect,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Explicit control chords work with touch IMEs (which send composed text
/// rather than hardware key events). Never closes or recreates a session.
class _TerminalKeyboardButton extends StatelessWidget {
  const _TerminalKeyboardButton();

  @override
  Widget build(BuildContext context) {
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    return ExcludeFocus(
      child: GlassIconButton(
        key: const ValueKey('terminal-keyboard'),
        icon: keyboardOpen ? Icons.keyboard_hide_rounded : Icons.keyboard_rounded,
        tooltip: context.l10n.mobileKeyboard,
        style: GlassIconButtonStyle.plain,
        size: GlassSizes.tab,
        onPressed: () =>
            SystemChannels.textInput.invokeMethod<void>(keyboardOpen ? 'TextInput.hide' : 'TextInput.show'),
      ),
    );
  }
}

class _MobileTerminalKeys extends ConsumerWidget {
  const _MobileTerminalKeys({required this.tab});
  final TerminalTab tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ExcludeFocus(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(
            children: [
              const _TerminalKeyboardButton(),
              Builder(
                builder: (anchorContext) => GlassIconButton(
                  key: const ValueKey('terminal-context-menu'),
                  icon: Icons.more_horiz_rounded,
                  tooltip: context.l10n.terminalContextMenu,
                  style: GlassIconButtonStyle.plain,
                  onPressed: () => showTerminalContextMenu(context, ref, tab, glassAnchorRect(anchorContext)),
                ),
              ),
              const _TerminalMinimalButton(),
              const MobileSessionActions(),
              ...terminalSplitButtons(
                context,
                tab,
                (axis) =>
                    unawaited(runWithFeedback(context, () => ref.read(terminalTabsProvider.notifier).split(tab, axis))),
              ),
              for (final chord in [
                ('Esc', TerminalKey.escape, false),
                ('Tab', TerminalKey.tab, false),
                ('Ctrl+C', TerminalKey.keyC, true),
                ('Ctrl+D', TerminalKey.keyD, true),
                ('Ctrl+L', TerminalKey.keyL, true),
              ])
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: GlassButton(
                    key: ValueKey('terminal-key-${chord.$1}'),
                    label: chord.$1,
                    onPressed: tab.isConnected ? () => tab.terminal.keyInput(chord.$2, ctrl: chord.$3) : null,
                  ),
                ),
              for (final arrow in [
                (Icons.arrow_back_rounded, TerminalKey.arrowLeft, '←'),
                (Icons.arrow_downward_rounded, TerminalKey.arrowDown, '↓'),
                (Icons.arrow_upward_rounded, TerminalKey.arrowUp, '↑'),
                (Icons.arrow_forward_rounded, TerminalKey.arrowRight, '→'),
              ])
                GlassIconButton(
                  icon: arrow.$1,
                  tooltip: arrow.$3,
                  onPressed: tab.isConnected ? () => tab.terminal.keyInput(arrow.$2) : null,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
