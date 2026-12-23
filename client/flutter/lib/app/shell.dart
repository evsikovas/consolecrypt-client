import 'dart:async';

import 'package:consolecrypt/account/profile_switcher.dart';
import 'package:consolecrypt/ai/local/local_ai_runtime.dart';
import 'package:consolecrypt/ai/local_ai_providers.dart';
import 'package:consolecrypt/app/about.dart';
import 'package:consolecrypt/app/app_info.dart';
import 'package:consolecrypt/app/brand.dart';
import 'package:consolecrypt/app/commands.dart';
import 'package:consolecrypt/app/critical_notice_view.dart';
import 'package:consolecrypt/app/features.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/navigation_customization.dart';
import 'package:consolecrypt/app/navigation_folder_icons.dart';
import 'package:consolecrypt/app/navigation_registry.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/app/sidebar_state.dart';
import 'package:consolecrypt/app/workspace_tools.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/l10n/labels.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/models/navigation.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/ai_service.dart';
import 'package:consolecrypt/core/util/formatting.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/core/widgets/workspace_frame.dart';
import 'package:consolecrypt/editor/editor_ai.dart';
import 'package:consolecrypt/hosts/connection_picker.dart';
import 'package:consolecrypt/keepass/password_manager.dart';
import 'package:consolecrypt/kubernetes/kube_gitops_monitor.dart';
import 'package:consolecrypt/notes/notes_reminders.dart';
import 'package:consolecrypt/queues/queue_migration.dart';
import 'package:consolecrypt/settings/workspace_layout_controls.dart';
import 'package:consolecrypt/sftp/edit_flows.dart';
import 'package:consolecrypt/terminal/terminal_minimal_mode.dart';
import 'package:consolecrypt/terminal/terminal_screen.dart' show SessionHeaderActions;
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:consolecrypt/vault/device_unlock_offer.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

export 'package:consolecrypt/app/navigation_registry.dart' show shellBranchLabel;

part 'mobile_shell.dart';
part 'navigation_tree.dart';
part 'workspace_chrome.dart';

// Older /groups links still open the group browser inside the Hosts section.
ShellBranch _navigationBranch(ShellBranch branch) => branch == ShellBranch.groups ? ShellBranch.hosts : branch;

/// Branches whose content scrolls in lists: the only routes where one
/// toolbar group may use a live backdrop (§3 rule 1). Terminal, SFTP and AI
/// Chat keep all chrome static.
const _liveToolbarBranches = {
  ShellBranch.hosts,
  ShellBranch.groups,
  ShellBranch.credentials,
  ShellBranch.knownHosts,
  ShellBranch.tunnels,
  ShellBranch.devices,
  ShellBranch.sync,
  ShellBranch.backups,
  ShellBranch.settings,
  ShellBranch.sharing,
  ShellBranch.kubernetes,
  ShellBranch.docker,
};

/// "Collapse sidebar to icons (⇧⌘S)" / "Expand sidebar (⇧⌘S)"; without the
/// shortcut when the user turned it off.
String sidebarToggleTooltip(AppLocalizations l10n, List<AppCommand> commands, {required bool collapsed}) {
  final action = collapsed ? l10n.shellExpandSidebar : l10n.shellCollapseSidebar;
  final shortcut = commandFor(AppCommandId.toggleSidebar, commands).shortcutLabel;
  return shortcut.isEmpty ? action : l10n.shellActionWithShortcut(action, shortcut);
}

/// Floating inset or edge-to-edge sidebar (Settings → Appearance).
final sidebarStyleProvider = Provider<GlassSidebarStyle>((ref) {
  final style = ref.watch(localSettingsProvider.select((s) => s.value?.sidebarStyle ?? SidebarStyle.floating));
  return style == SidebarStyle.edgeToEdge ? GlassSidebarStyle.edgeToEdge : GlassSidebarStyle.floating;
});

/// Toolbar title for the current [location] of [branch].
String shellTitle(AppLocalizations l10n, ShellBranch branch, String location, Map<ObjectId, Host> hosts) {
  if (branch == ShellBranch.hosts && location.startsWith('${AppRoutes.hosts}/')) {
    if (location == AppRoutes.newHost) return l10n.hostEditorNewTitle;
    final id = location.substring(AppRoutes.hosts.length + 1).split('/').first;
    final name = hosts[ObjectId(id)]?.name;
    return name == null ? l10n.hostEditorEditTitleFallback : l10n.hostEditorEditTitle(name);
  }
  return shellBranchLabel(branch, l10n);
}

/// Desktop shell (LIQUID_GLASS_SPEC §3, §4.1) over the static ambient
/// backdrop: a floating (or edge-to-edge) glass sidebar, a 52-pt toolbar band
/// with glass capsule groups (sidebar toggle + title · search / command
/// palette · New connection, status pill, overflow menu), content-layer
/// banners and the page below the band. On macOS the unified transparent
/// title bar puts the traffic lights into the sidebar's top 52 pt (compact:
/// into the toolbar band).
///
/// The layout is a fixed [Stack] of the three regions, so switching between
/// compact and expanded never re-creates the pages (their state survives).
class AppShell extends ConsumerStatefulWidget {
  const AppShell({required this.navigationShell, super.key, this.location = AppRoutes.hosts, this.requestedTool});

  final StatefulNavigationShell navigationShell;

  /// Current router location (toolbar title of nested routes).
  final String location;

  final String? requestedTool;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  final _workspaceKey = GlobalKey();
  bool _editorChat = false;
  bool _autoOpened = false;

  // Only change the panel on entry/exit, never on a rebuild or after a manual close.
  void _editorPanel(bool enabled) {
    if (_editorChat == enabled) return;
    _editorChat = enabled;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || enabled != _editorChat) return;
      final selected = ref.read(workspaceToolsProvider).selected;
      final tools = ref.read(workspaceToolsProvider.notifier);
      if (enabled && selected == null && ref.read(appStageProvider) == AppStage.unlocked) {
        tools.open(WorkspaceTool.ai);
        _autoOpened = true;
      } else if (!enabled && _autoOpened) {
        if (selected == WorkspaceTool.ai) tools.close();
        _autoOpened = false;
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _openRequestedTool();
    _listenDeviceUnlockOffer(this);
  }

  @override
  void didUpdateWidget(AppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.requestedTool != widget.requestedTool) _openRequestedTool();
    if (oldWidget.location == AppRoutes.terminal && widget.location != AppRoutes.terminal) {
      scheduleMicrotask(() {
        if (mounted && widget.location != AppRoutes.terminal) ref.read(terminalMinimalModeProvider.notifier).leave();
      });
    }
  }

  void _openRequestedTool() {
    final requested = WorkspaceTool.values.where((t) => t.name == widget.requestedTool).firstOrNull;
    if (requested == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(workspaceToolsProvider.notifier).open(requested);
      context.go(widget.location);
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(queueMigrationProvider);
    ref.watch(storageMigrationProvider);
    ref.watch(passwordManagerProvider);
    final workspace = SftpEditRecoveryListener(key: _workspaceKey, child: widget.navigationShell);
    if (AppWindowLayout.isPhone(context)) {
      return NotesReminderWatcher(
        child: _MobileShell(navigationShell: widget.navigationShell, workspace: workspace, location: widget.location),
      );
    }

    final navigationShell = widget.navigationShell;
    final location = widget.location;

    final tokens = GlassTokens.of(context);
    final scope = GlassScope.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final narrowWindow = width < GlassSizes.compactBreakpoint;
    final compact = narrowWindow || ref.watch(sidebarCollapsedProvider);
    final style = ref.watch(sidebarStyleProvider);
    final floating = style == GlassSidebarStyle.floating;
    final inset = floating ? tokens.radii.shellInset : 0.0;
    final trafficLights = tokens.platform == TargetPlatform.macOS && scope.unifiedTitlebar;
    // Compact + traffic lights: the lights move into the toolbar band, which
    // then spans the window above the icon rail (§4.1).
    final preference =
        ref.watch(localSettingsProvider.select((s) => s.value?.workspaceLayouts.current)) ??
        const WorkspaceLayout(WorkspacePreset.classic);
    final preset = AppPlatform.isMobile ? WorkspacePreset.classic : preference.preset;
    final custom = preset != WorkspacePreset.classic;
    final infrastructure = preset == WorkspacePreset.infrastructure;
    final hiddenNav = compact && custom && !infrastructure;
    final toolbarOnTop = custom || compact && trafficLights;
    final branch = ShellBranch.values[navigationShell.currentIndex];
    final minimal = branch == ShellBranch.terminal && ref.watch(terminalMinimalModeProvider);
    final sidebarLayoutWidth = (compact ? GlassSizes.sidebarCompactWidth : GlassSizes.sidebarWidth) + inset;
    final sidebarWidth = minimal || hiddenNav ? 0.0 : sidebarLayoutWidth;
    const band = GlassSizes.toolbarBand;
    final tools = ref.watch(workspaceToolsProvider);
    ref.listen(workspaceToolsProvider.select((s) => s.selected), (_, next) {
      if (next != WorkspaceTool.ai) _autoOpened = false;
    });
    _editorPanel(
      !AppPlatform.isMobile &&
          preference.ai &&
          (branch == ShellBranch.editor || branch == ShellBranch.automation) &&
          width - sidebarWidth >= 1040,
    );
    final compactTools = custom && branch != ShellBranch.automation && width >= 600;
    final sessionHeader =
        preset == WorkspacePreset.minimal &&
        branch == ShellBranch.terminal &&
        width >= (trafficLights ? 1140 : 1040) &&
        ref.watch(localSettingsProvider.select((s) => s.value?.terminalTabPlacement)) == TerminalTabPlacement.left;
    final integratedTools =
        ref.watch(
          localSettingsProvider.select(
            (settings) => settings.value?.workspacePanelStyle ?? WorkspacePanelStyle.floating,
          ),
        ) ==
        WorkspacePanelStyle.expanded;
    final profileId = ref.watch(activeProfileProvider.select((p) => p?.id));

    final layout = LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        final contentLeft = sidebarWidth;
        const railWidth = GlassSizes.workspaceRailWidth;
        final panelOpen = tools.selected != null;
        final top = minimal ? 0.0 : band;
        final rightInset = minimal || integratedTools || hiddenNav ? 0.0 : inset;
        final railSpace = minimal || compactTools || integratedTools && panelOpen ? 0.0 : railWidth;
        final available = (w - sidebarWidth - railSpace - rightInset).clamp(0.0, double.infinity);
        final docked = available >= (integratedTools ? 960 : 1000);
        final panelWidth = docked
            ? tools.width.clamp(360.0, available - 600.0)
            : (tools.selected == WorkspaceTool.ai ? tools.chatWidth : 420.0).clamp(0.0, available);
        final panelRight = minimal || compactTools || integratedTools ? 0.0 : railWidth + inset;
        final panelSpace = docked && panelOpen ? panelWidth + 8 : 0.0;
        final contentWidth = available - panelSpace;
        final sidebarTop = custom ? band : band - inset;
        final sidebarRect = toolbarOnTop
            ? Rect.fromLTWH(0, sidebarTop, sidebarLayoutWidth, h - sidebarTop)
            : Rect.fromLTWH(0, 0, sidebarLayoutWidth, h);
        // The tool rail starts below the toolbar, so only the sidebar shares its row.
        final toolbarLeft = toolbarOnTop ? 0.0 : contentLeft;
        final toolbarRect = Rect.fromLTWH(toolbarLeft, 0, w - toolbarLeft, band);
        final contentRect = Rect.fromLTWH(contentLeft, top, contentWidth, h - top);
        return Stack(
          children: [
            Positioned.fromRect(
              rect: sidebarRect,
              child: Offstage(
                offstage: minimal || hiddenNav,
                child: ExcludeFocus(
                  excluding: minimal || hiddenNav,
                  child: infrastructure && compact
                      ? _InfrastructureRail(navigationShell: navigationShell, overlay: !docked)
                      : _Sidebar(
                          navigationShell: navigationShell,
                          showBrand: !custom,
                          overlayTools: !docked,
                          compact: compact,
                          style: style,
                          reserveTrafficLights: trafficLights && !toolbarOnTop,
                        ),
                ),
              ),
            ),
            Positioned.fromRect(
              rect: contentRect,
              child: MediaQuery(
                data: MediaQuery.of(context).copyWith(size: Size(contentWidth, h - top)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Offstage(
                      offstage: minimal,
                      child: ExcludeFocus(excluding: minimal, child: const _ShellBanners()),
                    ),
                    if (minimal) const CriticalNoticeAttentionBar(),
                    // Offers to recover SFTP edit sessions left by a crash / quit (once per unlock).
                    Expanded(
                      child: ExcludeFocus(
                        excluding: panelOpen && !docked,
                        child: WorkspaceFrame(preset: preset, sessionHeader: sessionHeader, child: workspace),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Positioned(
              top: top,
              bottom: 0,
              right: rightInset,
              width: railWidth,
              child: Offstage(
                offstage: minimal || compactTools || integratedTools && panelOpen,
                child: ExcludeFocus(
                  excluding: minimal,
                  child: WorkspaceToolRail(integrated: integratedTools, branch: branch),
                ),
              ),
            ),
            Positioned.fromRect(
              rect: Rect.fromLTWH(contentLeft, top, available, h - top),
              child: panelOpen && !docked
                  ? ModalBarrier(
                      key: const ValueKey('workspace-tools-barrier'),
                      color: tokens.surfaces.barrier,
                      dismissible: true,
                      onDismiss: () => ref.read(workspaceToolsProvider.notifier).close(),
                      semanticsLabel: context.l10n.workspaceToolsClose,
                    )
                  : const SizedBox.shrink(),
            ),
            Positioned(
              top: minimal && trafficLights ? band : top,
              bottom: integratedTools ? 0 : inset,
              right: panelRight,
              width: panelWidth,
              child: WorkspaceToolPanel(key: ValueKey(profileId), integrated: integratedTools, branch: branch),
            ),
            Positioned(
              top: top + 12,
              bottom: inset + 12,
              right: panelRight + panelWidth,
              width: 8,
              child: panelOpen && docked ? WorkspaceToolResizeHandle(width: panelWidth) : const SizedBox.shrink(),
            ),
            Positioned.fromRect(
              rect: toolbarRect,
              // Unmount the native macOS passthrough regions too; hidden
              // toolbar rectangles must not intercept minimal-mode drags.
              child: minimal
                  ? const SizedBox.shrink()
                  : custom
                  ? _WorkspaceHeader(
                      key: ValueKey('workspace-header-${preset.name}'),
                      navigationShell: navigationShell,
                      location: location,
                      preset: preset,
                      compact: compact,
                      compactTools: compactTools,
                      overlay: !docked,
                      sessionHeader: sessionHeader,
                      leadingInset: trafficLights ? scope.trafficLightsLeading : 0,
                    )
                  : _ShellToolbar(
                      // Recreate native passthrough regions when the band moves.
                      key: ValueKey('toolbar-$toolbarOnTop-$compact-$floating'),
                      branch: branch,
                      location: location,
                      compact: compact,
                      compactTools: compactTools,
                      canCollapse: !narrowWindow,
                      leadingInset: toolbarOnTop
                          ? scope.trafficLightsLeading - GlassSpacing.s12 - GlassToolbar.frameInset
                          : 0,
                    ),
            ),
          ],
        );
      },
    );
    final transparent =
        branch == ShellBranch.terminal &&
        (ref.watch(localSettingsProvider.select((s) => s.value?.terminalWindowTransparency)) ?? 0) > 0;
    final desktop = Scaffold(
      backgroundColor: custom && !transparent ? Theme.of(context).colorScheme.surface : null,
      body: AppPlatform.isAndroid ? SafeArea(child: layout) : layout,
    );
    return NotesReminderWatcher(
      child: AppPlatform.isAndroid
          ? PopScope(
              canPop: tools.selected == null && !minimal && branch == ShellBranch.hosts,
              onPopInvokedWithResult: (didPop, _) {
                if (didPop) return;
                if (tools.selected != null) {
                  ref.read(workspaceToolsProvider.notifier).close();
                } else if (minimal) {
                  ref.read(terminalMinimalModeProvider.notifier).leave();
                } else {
                  navigationShell.goBranch(ShellBranch.hosts.index);
                }
              },
              child: desktop,
            )
          : desktop,
    );
  }
}

class _Sidebar extends ConsumerStatefulWidget {
  const _Sidebar({
    required this.navigationShell,
    required this.showBrand,
    required this.overlayTools,
    required this.compact,
    required this.style,
    required this.reserveTrafficLights,
  });

  final StatefulNavigationShell navigationShell;
  final bool showBrand;
  final bool overlayTools;
  final bool compact;
  final GlassSidebarStyle style;
  final bool reserveTrafficLights;

  @override
  ConsumerState<_Sidebar> createState() => _SidebarState();
}

class _SidebarState extends ConsumerState<_Sidebar> with WidgetsBindingObserver {
  ({bool alt, bool shift})? _held;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_observeModifiers);
    _held = _modifiers();
  }

  ({bool alt, bool shift})? _modifiers() {
    final keyboard = HardwareKeyboard.instance;
    final primaryOnly = AppPlatform.usesMeta
        ? keyboard.isMetaPressed && !keyboard.isControlPressed
        : keyboard.isControlPressed && !keyboard.isMetaPressed;
    return primaryOnly ? (alt: keyboard.isAltPressed, shift: keyboard.isShiftPressed) : null;
  }

  bool _observeModifiers(KeyEvent event) {
    final next = _modifiers();
    if (next != _held) setState(() => _held = next);
    return false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && _held != null) setState(() => _held = null);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_observeModifiers);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final _Sidebar(:navigationShell, :compact, :style, :overlayTools, :reserveTrafficLights) = widget;
    final held = _held;
    final digits = <ShellBranch, String>{};
    if (held != null && !ref.watch(shortcutCaptureProvider)) {
      for (final command in ref.watch(appCommandsProvider)) {
        final branch = command.id == AppCommandId.openSettings ? ShellBranch.settings : command.id.section;
        final binding = command.binding;
        if (branch == null ||
            binding == null ||
            !binding.primary ||
            binding.alt != held.alt ||
            binding.shift != held.shift) {
          continue;
        }
        final digit = binding.key.keyId - LogicalKeyboardKey.digit0.keyId;
        if (digit >= 0 && digit <= 9) digits[branch] = digit.toString();
        final pad = binding.key.keyId - LogicalKeyboardKey.numpad0.keyId;
        if (pad >= 0 && pad <= 9) digits[branch] = pad.toString();
      }
    }
    final profile = ref.watch(activeProfileProvider);
    final tabs = ref.watch(terminalTabsProvider).tabs.length;
    final finished = ref.watch(terminalTabsProvider.select((state) => state.attentionCount));
    final pending = ref.watch(devicesProvider).value?.pendingRequests.length ?? 0;
    final kubeAlerts = kubernetesEnabled
        ? ref.watch(kubeGitOpsAlertsProvider.select((alerts) => alerts.values.fold(0, (sum, count) => sum + count)))
        : 0;
    final l10n = context.l10n;
    final preferences = ref.watch(desktopNavigationProvider);
    final infrastructure = ref.watch(infrastructureMenuProvider);
    final available = ref
        .watch(availableNavigationSectionsProvider)
        .where(
          (i) =>
              (!i.syncedOnly || (profile?.isSynced ?? false)) &&
              ((infrastructure && i.branch == ShellBranch.settings) ||
                  (preferences?.visible(i.id, defaultVisible: i.defaultPinned) ?? i.defaultPinned)),
        );
    return GlassSidebar(
      navigationWrapper: (child) => NavigationContextArea(child: child),
      style: style,
      compact: compact,
      reserveTrafficLights: reserveTrafficLights,
      topPadding: style == GlassSidebarStyle.floating ? GlassSpacing.s4 : GlassSpacing.s12,
      header: compact
          ? Center(child: ProfileSwitcher(compact: compact))
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (widget.showBrand)
                  const Padding(padding: EdgeInsets.fromLTRB(8, 0, 8, 12), child: BrandMark.wordmark(height: 27)),
                ProfileSwitcher(compact: compact),
              ],
            ),
      footer: _SidebarFooter(compact: compact),
      children: [
        GlassSidebarItem(
          key: const ValueKey('nav-all-sections'),
          icon: Icons.apps_rounded,
          label: l10n.navigationAllSections,
          compact: compact,
          onPressed: () => showAllNavigationSections(
            context,
            onSelect: (branch) {
              if (overlayTools) ref.read(workspaceToolsProvider.notifier).close();
              navigationShell.goBranch(branch.index);
            },
          ),
        ),
        ..._navigationTree(
          context,
          ref,
          profileId: profile?.id.value,
          preferences: preferences,
          available: available,
          active: _navigationBranch(ShellBranch.values[navigationShell.currentIndex]),
          compact: compact,
          buildItem: (item) => GlassSidebarItem(
            key: ValueKey('nav-${item.branch.name}'),
            icon: item.icon,
            leading: navigationSectionIcon(item),
            label: shellBranchLabel(item.branch, l10n),
            shortcutDigit: digits[item.branch],
            compact: compact,
            selected: _navigationBranch(ShellBranch.values[navigationShell.currentIndex]) == item.branch,
            badge: switch (item.branch) {
              ShellBranch.terminal when tabs > 0 => '$tabs',
              ShellBranch.devices when pending > 0 => '$pending',
              ShellBranch.kubernetes when kubeAlerts > 0 => '$kubeAlerts',
              _ => null,
            },
            alertBadge: item.branch == ShellBranch.terminal && finished > 0 ? '$finished' : null,
            badgeTone: switch (item.branch) {
              ShellBranch.devices || ShellBranch.kubernetes => GlassTone.warning,
              ShellBranch.terminal => GlassTone.accent,
              _ => GlassTone.neutral,
            },
            onPressed: () {
              if (overlayTools) {
                ref.read(workspaceToolsProvider.notifier).close();
              }
              navigationShell.goBranch(
                item.branch.index,
                initialLocation: navigationShell.currentIndex == item.branch.index,
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Lock (glass-free plain icon button; also ⌘L / Ctrl+L and the toolbar
/// menu) and, when compact, the sync status as an icon-only pill.
class _SidebarFooter extends ConsumerWidget {
  const _SidebarFooter({required this.compact});

  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lock = commandFor(AppCommandId.lockVault, ref.watch(appCommandsProvider));
    final lockButton = GlassIconButton(
      key: const ValueKey('lock-vault'),
      icon: Icons.lock_rounded,
      tooltip: context.l10n.shellLockVaultTooltip(lock.shortcutLabel),
      style: GlassIconButtonStyle.plain,
      iconSize: GlassSizes.iconRow,
      onPressed: () => ref.read(vaultServiceProvider).lock(),
    );
    // The same collapse/expand action as the toolbar button, at the opposite
    // corner of the sidebar from the lock (windows below the compact
    // breakpoint are always compact and have no toggle).
    final canCollapse = MediaQuery.sizeOf(context).width >= GlassSizes.compactBreakpoint;
    final tooltip = sidebarToggleTooltip(context.l10n, collapsed: compact, ref.watch(appCommandsProvider));
    void toggleSidebar() => ref.read(sidebarCollapsedProvider.notifier).toggle();
    final Widget toggle = compact
        ? GlassIconButton(
            key: const ValueKey('sidebar-footer-toggle'),
            icon: Icons.keyboard_double_arrow_right_rounded,
            tooltip: tooltip,
            style: GlassIconButtonStyle.plain,
            iconSize: GlassSizes.iconRow,
            onPressed: toggleSidebar,
          )
        : GlassButton.plain(
            key: const ValueKey('sidebar-footer-toggle'),
            icon: Icons.keyboard_double_arrow_left_rounded,
            label: context.l10n.shellCollapseSidebarShort,
            tooltip: tooltip,
            size: GlassControlSize.sm,
            onPressed: toggleSidebar,
          );
    if (compact) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const _AiIndicator(),
          const SizedBox(height: GlassSpacing.s4),
          const SyncStatusPill(compact: true),
          const SizedBox(height: GlassSpacing.s4),
          lockButton,
          if (canCollapse) ...[const SizedBox(height: GlassSpacing.s4), toggle],
        ],
      );
    }
    return Row(
      children: [
        lockButton,
        const _AiIndicator(),
        // Large text shortens the label instead of overflowing the sidebar.
        Expanded(
          child: canCollapse
              ? Align(alignment: AlignmentDirectional.centerEnd, child: toggle)
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

/// Which AI answers by default: the built-in model on this device (chip),
/// a local server such as Ollama (server), a remote API (globe), or none.
/// Opens the settings, where the provider is chosen.
class _AiIndicator extends ConsumerWidget {
  const _AiIndicator();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final tokens = GlassTokens.of(context);
    final providers = ref.watch(aiProvidersProvider).value ?? const <AiProviderConfig>[];
    final provider = providers.where((p) => p.isDefault).firstOrNull ?? providers.firstOrNull;
    final model = provider == null ? '' : (provider.chatModel.isEmpty ? provider.name : provider.chatModel);
    final (IconData icon, Color color, String tooltip) = switch (provider) {
      null => (Icons.auto_awesome_outlined, tokens.palette.tertiary, l10n.shellAiNone),
      // The built-in model is green only while it actually runs.
      final p when p.id == deviceLocalAiProviderId => switch (ref.watch(localAiStatusProvider).value?.phase) {
        LocalAiPhase.ready => (Icons.memory_rounded, tokens.palette.success, l10n.shellAiDevice(model)),
        LocalAiPhase.starting ||
        LocalAiPhase.stopping ||
        LocalAiPhase.installing => (Icons.memory_rounded, tokens.palette.accent, l10n.shellAiDeviceStarting(model)),
        LocalAiPhase.error => (Icons.memory_rounded, tokens.palette.danger, l10n.shellAiDeviceError(model)),
        _ => (Icons.memory_rounded, tokens.palette.tertiary, l10n.shellAiDeviceIdle(model)),
      },
      final p when !p.isRemote => (Icons.dns_rounded, tokens.palette.success, l10n.shellAiLocal(p.name, model)),
      final p => (Icons.public_rounded, tokens.palette.accent, l10n.shellAiApi(p.name, model)),
    };
    return GlassIconButton(
      key: const ValueKey('sidebar-ai-indicator'),
      icon: icon,
      color: color,
      tooltip: tooltip,
      style: GlassIconButtonStyle.plain,
      iconSize: GlassSizes.iconRow,
      onPressed: () => context.go(AppRoutes.settings),
    );
  }
}

/// How a sync state is shown (icon, tone, short label, pulsing).
typedef SyncPresentation = ({IconData? icon, GlassTone tone, String label, bool pulsing});

/// Status pill mapping (§4.1): Synced (success dot), Syncing… (pulsing),
/// Offline (warning, cloud_off), Sync error (danger), Local only (lock,
/// neutral — never green), paused.
SyncPresentation describeSyncStatus(SyncStatus status, AppLocalizations l10n) => switch (status.state) {
  SyncState.localOnly => (
    icon: Icons.lock_rounded,
    tone: GlassTone.neutral,
    label: l10n.syncStateLocalOnly,
    pulsing: false,
  ),
  SyncState.idle => (icon: null, tone: GlassTone.success, label: l10n.syncStateSynced, pulsing: false),
  SyncState.syncing => (icon: null, tone: GlassTone.accent, label: l10n.syncStateSyncing, pulsing: true),
  SyncState.offline => (
    icon: Icons.cloud_off_rounded,
    tone: GlassTone.warning,
    label: status.pendingChanges > 0 ? l10n.syncStateOfflinePending(status.pendingChanges) : l10n.syncStateOffline,
    pulsing: false,
  ),
  SyncState.throttled => (
    icon: Icons.hourglass_top_rounded,
    tone: GlassTone.warning,
    label: l10n.syncStateThrottled(formatClock(l10n, status.nextRetryAt ?? DateTime.now())),
    pulsing: false,
  ),
  SyncState.error => (
    icon: Icons.sync_problem_rounded,
    tone: GlassTone.danger,
    label: l10n.syncStateError,
    pulsing: false,
  ),
  SyncState.paused => (
    icon: Icons.pause_circle_rounded,
    tone: GlassTone.neutral,
    label: l10n.syncStatePaused,
    pulsing: false,
  ),
};

/// Longer description for tooltips.
String describeSyncTooltip(SyncStatus status, AppLocalizations l10n) {
  if (status.state == SyncState.localOnly) return l10n.syncIndicatorLocalTooltip;
  final label = status.state == SyncState.idle && status.lastSyncAt != null
      ? l10n.syncStateSyncedAgo(formatRelative(l10n, status.lastSyncAt!))
      : describeSyncStatus(status, l10n).label;
  return status.pendingChanges > 0 ? l10n.syncIndicatorPendingTooltip(label, status.pendingChanges) : label;
}

/// Sync / "Local only" status pill (§4.1). A click opens a glass popover
/// with the last sync, server, pending changes and "Sync now".
class SyncStatusPill extends ConsumerWidget {
  const SyncStatusPill({super.key, this.compact = false, this.shortLabel = false});

  /// Icon-only (compact sidebar footer).
  final bool compact;

  /// A short successful-sync label leaves more room for desktop search.
  /// Other states keep their descriptive labels and truthful status colours.
  final bool shortLabel;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(syncStatusProvider).value ?? SyncStatus.paused;
    final l10n = context.l10n;
    final p = describeSyncStatus(status, l10n);
    final tokens = GlassTokens.of(context);
    void open(BuildContext anchorContext) => unawaited(
      showGlassPopover<void>(
        context: anchorContext,
        anchor: glassAnchorRect(anchorContext),
        width: 300,
        builder: (context) => const _SyncPopover(),
      ),
    );
    if (compact) {
      return Builder(
        builder: (context) => GlassIconButton(
          key: const ValueKey('sync-indicator'),
          icon: p.icon ?? (p.tone == GlassTone.success ? Icons.cloud_done_rounded : Icons.sync_rounded),
          tooltip: describeSyncTooltip(status, l10n),
          style: GlassIconButtonStyle.plain,
          iconSize: GlassSizes.iconRow,
          color: p.tone == GlassTone.neutral ? tokens.secondaryLabel : tokens.palette.tone(p.tone),
          onPressed: () => open(context),
        ),
      );
    }
    return Builder(
      builder: (context) => GlassStatusPill(
        key: const ValueKey('sync-indicator'),
        label: shortLabel && status.state == SyncState.idle ? l10n.syncStateSyncedShort : p.label,
        tone: p.tone,
        icon: p.icon,
        pulsing: p.pulsing,
        tooltip: describeSyncTooltip(status, l10n),
        onPressed: () => open(context),
      ),
    );
  }
}

class _SyncPopover extends ConsumerWidget {
  const _SyncPopover();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(syncStatusProvider).value ?? SyncStatus.paused;
    final profile = ref.watch(activeProfileProvider);
    final tokens = GlassTokens.of(context);
    final t = tokens.typography;
    final l10n = context.l10n;
    final p = describeSyncStatus(status, l10n);
    final router = GoRouter.of(context);
    void go(String route) {
      Navigator.of(context).pop();
      router.go(route);
    }

    Widget fact(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: GlassSpacing.s2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Text(label, style: t.callout.copyWith(color: tokens.secondaryLabel)),
          ),
          const SizedBox(width: GlassSpacing.s8),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: t.callout.copyWith(color: tokens.palette.label),
            ),
          ),
        ],
      ),
    );

    final local = status.state == SyncState.localOnly;
    return Column(
      key: const ValueKey('sync-popover'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(
              p.icon ?? Icons.cloud_done_rounded,
              size: 18,
              color: p.tone == GlassTone.neutral ? tokens.secondaryLabel : tokens.palette.tone(p.tone),
            ),
            const SizedBox(width: GlassSpacing.s8),
            Expanded(
              child: Text(p.label, style: t.bodyEmph.copyWith(color: tokens.palette.label)),
            ),
          ],
        ),
        const SizedBox(height: GlassSpacing.s8),
        if (local)
          Text(l10n.syncIndicatorLocalTooltip, style: t.callout.copyWith(color: tokens.secondaryLabel))
        else ...[
          fact(
            l10n.syncScreenLastSync,
            status.lastSyncAt == null ? l10n.shellSyncNever : formatRelative(l10n, status.lastSyncAt!),
          ),
          if (profile?.serverUrl != null) fact(l10n.settingsServerLabel, profile!.serverUrl!.host),
          fact(l10n.syncScreenPendingChanges, '${status.pendingChanges}'),
        ],
        const SizedBox(height: GlassSpacing.s12),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            GlassButton.plain(
              key: const ValueKey('sync-popover-details'),
              label: local ? l10n.syncScreenEnableSync : l10n.shellSyncDetails,
              size: GlassControlSize.sm,
              onPressed: () => go(AppRoutes.sync),
            ),
            if (!local) ...[
              const SizedBox(width: GlassSpacing.s6),
              GlassButton(
                key: const ValueKey('sync-popover-now'),
                label: l10n.syncScreenSyncNow,
                icon: Icons.sync_rounded,
                size: GlassControlSize.sm,
                onPressed: status.state == SyncState.syncing || status.state == SyncState.paused
                    ? null
                    : () {
                        Navigator.of(context).pop();
                        unawaited(runWithFeedback(context, () => ref.read(syncServiceProvider).syncNow()));
                      },
              ),
            ],
          ],
        ),
      ],
    );
  }
}

class _ShellToolbar extends ConsumerWidget {
  const _ShellToolbar({
    required this.branch,
    required this.location,
    required this.compact,
    required this.canCollapse,
    required this.compactTools,
    required this.leadingInset,
    super.key,
  });

  final ShellBranch branch;
  final String location;
  final bool compact;
  final bool canCollapse;
  final bool compactTools;
  final double leadingInset;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final dispatcher = ref.read(appCommandDispatcherProvider);
    final hosts = ref.watch(hostByIdProvider);
    final palette = commandFor(AppCommandId.commandPalette, ref.watch(appCommandsProvider));
    final title = shellTitle(l10n, branch, location, hosts);
    final live = _liveToolbarBranches.contains(branch) ? BackdropMode.live : BackdropMode.static;
    // The connection action stays circular at every desktop width. Search
    // uses the released space; compact windows move status to the sidebar.
    // One tinted action per view (§4.2): editors own theirs ("Save"), so
    // the toolbar's New connection steps back to plain glass there.
    final pageHasPrimary = location.startsWith('${AppRoutes.hosts}/');
    return LayoutBuilder(
      builder: (context, constraints) => GlassToolbar(
        leadingInset: leadingInset,
        leadingMaxWidth: 220,
        framed: true,
        // Tiny desktop windows keep palette and actions usable; their title is
        // already available in the window/sidebar and must not consume the last
        // pixels needed by the search capsule.
        leading: constraints.maxWidth < 300
            ? const []
            : [
                if (canCollapse)
                  GlassButton(
                    key: const ValueKey('toggle-sidebar'),
                    icon: Icons.view_sidebar_rounded,
                    label: title,
                    tooltip: sidebarToggleTooltip(l10n, collapsed: compact, ref.watch(appCommandsProvider)),
                    onPressed: () => ref.read(sidebarCollapsedProvider.notifier).toggle(),
                  )
                else
                  GlassToolbarTitle(title),
              ],
        center: _SearchCapsule(
          backdrop: live,
          placeholder: l10n.shellSearchPlaceholder,
          shortcut: palette.shortcutLabel,
          onPressed: () => dispatcher.invoke(AppCommandId.commandPalette),
        ),
        trailing: [
          SizedBox.square(
            dimension: 40,
            child: GlassIconButton(
              key: const ValueKey('new-connection'),
              icon: Icons.add_rounded,
              size: GlassSizes.toolbarGroup,
              style: pageHasPrimary ? GlassIconButtonStyle.glass : GlassIconButtonStyle.prominent,
              tooltip: l10n.shellNewConnection,
              onPressed: () => showConnectionPicker(context, ref),
            ),
          ),
          if (compactTools) const CompactToolMenu(),
          if (!AppPlatform.isMobile && constraints.maxWidth >= 760) const WorkspaceLayoutMenu(),
          const CriticalNoticeButton(),
          if (!compact) const SyncStatusPill(shortLabel: true),
          const _OverflowMenu(),
        ],
      ),
    );
  }
}

/// The toolbar's search / command capsule (§4.1): placeholder and ⌘K keycap.
class _SearchCapsule extends StatelessWidget {
  const _SearchCapsule({
    required this.backdrop,
    required this.placeholder,
    required this.shortcut,
    required this.onPressed,
  });

  final BackdropMode backdrop;
  final String placeholder;
  final String shortcut;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    return GlassInteractive(
      key: const ValueKey('open-palette'),
      semanticLabel: placeholder,
      onPressed: onPressed,
      builder: (context, state) => GlassFocusRing(
        visible: state.focusVisible,
        shape: GlassRadii.shape(tokens.radii.md),
        child: GlassSurface(
          variant: GlassVariant.thin,
          shape: GlassRadii.shape(tokens.radii.md),
          padding: const EdgeInsets.symmetric(horizontal: GlassSpacing.s8),
          backdrop: backdrop,
          interactive: true,
          shadows: false,
          child: SizedBox(
            height: GlassSizes.toolbarGroup,
            child: LayoutBuilder(
              builder: (context, constraints) => Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.search_rounded, size: 18, color: tokens.secondaryLabel),
                  if (constraints.maxWidth > 80) ...[
                    const SizedBox(width: GlassSpacing.s6),
                    Flexible(
                      fit: FlexFit.tight,
                      child: Text(
                        placeholder,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: tokens.typography.body.copyWith(color: tokens.secondaryLabel),
                      ),
                    ),
                  ],
                  if (constraints.maxWidth > 220) ...[
                    const SizedBox(width: GlassSpacing.s6),
                    DecoratedBox(
                      decoration: ShapeDecoration(
                        color: tokens.surfaces.inset,
                        shape: GlassRadii.shape(tokens.radii.xs),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                        child: Text(shortcut, style: tokens.typography.caption.copyWith(color: tokens.secondaryLabel)),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _MenuAction { newHost, newTab, palette, settings, about, lock }

class _OverflowMenu extends ConsumerWidget {
  const _OverflowMenu();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final dispatcher = ref.read(appCommandDispatcherProvider);
    final commands = ref.watch(appCommandsProvider);
    GlassMenuItem<_MenuAction> item(_MenuAction action, AppCommandId? id, String label, IconData icon) => GlassMenuItem(
      key: ValueKey('shell-menu-${action.name}'),
      value: action,
      label: label,
      icon: icon,
      shortcut: id == null ? null : commandFor(id, commands).shortcutLabel,
    );
    return GlassMenuButton<_MenuAction>(
      entries: [
        item(_MenuAction.newHost, AppCommandId.newHost, l10n.commandNewHost, Icons.add_rounded),
        item(_MenuAction.newTab, AppCommandId.newTerminalTab, l10n.commandNewTerminalTab, Icons.terminal_rounded),
        item(_MenuAction.palette, AppCommandId.commandPalette, l10n.commandPalette, Icons.search_rounded),
        const GlassMenuDivider(),
        item(_MenuAction.settings, AppCommandId.openSettings, l10n.commandOpenSettings, Icons.settings_rounded),
        item(_MenuAction.about, null, l10n.aboutTitle(kAppName), Icons.info_rounded),
        const GlassMenuDivider(),
        item(_MenuAction.lock, AppCommandId.lockVault, l10n.commandLockVault, Icons.lock_rounded),
      ],
      onSelected: (action) => switch (action) {
        _MenuAction.newHost => dispatcher.invoke(AppCommandId.newHost),
        _MenuAction.newTab => dispatcher.invoke(AppCommandId.newTerminalTab),
        _MenuAction.palette => dispatcher.invoke(AppCommandId.commandPalette),
        _MenuAction.settings => dispatcher.invoke(AppCommandId.openSettings),
        _MenuAction.about => unawaited(showAboutConsoleCrypt(rootNavigatorKey.currentContext ?? context)),
        _MenuAction.lock => dispatcher.invoke(AppCommandId.lockVault),
      },
      builder: (context, open) => GlassIconButton(
        key: const ValueKey('shell-menu'),
        icon: Icons.more_horiz_rounded,
        tooltip: GlassStrings.of(context).moreActions,
        onPressed: open,
      ),
    );
  }
}

/// After a passphrase unlock, offer to switch device unlock on again when the
/// core asks (update to OS protection, changed biometrics). Call from
/// `initState`; the subscription ends with the widget.
void _listenDeviceUnlockOffer(ConsumerState<ConsumerStatefulWidget> state) {
  state.ref.listenManual<AsyncValue<VaultStatus>>(vaultStatusProvider, (_, next) {
    final status = next.value;
    if (status == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (state.mounted) maybeOfferDeviceUnlock(state.context, state.ref, status).ignore();
    });
  }, fireImmediately: true);
}

/// Content-layer banners under the toolbar (§4.1), e.g. a pending device
/// approval: a card in the role colour, never glass.
class _ShellBanners extends ConsumerWidget {
  const _ShellBanners();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pending = ref.watch(devicesProvider).value?.pendingRequests ?? const <DeviceTrustRequest>[];
    const announced = _NewDeviceBanner();
    if (pending.isEmpty) return announced;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        announced,
        LayoutBuilder(builder: (context, constraints) => _pendingBanner(context, pending, constraints.maxWidth)),
      ],
    );
  }

  Widget _pendingBanner(BuildContext context, List<DeviceTrustRequest> pending, double availableWidth) {
    if (availableWidth < 600 || AppWindowLayout.isPhone(context)) {
      return Material(
        color: GlassTokens.of(context).palette.warning.withValues(alpha: .12),
        child: ListTile(
          key: const ValueKey('pending-approval-banner'),
          leading: const Icon(Icons.devices_other_rounded, size: 22),
          title: Text(
            context.l10n.shellApprovalBannerTitle(pending.length),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => context.go(AppRoutes.devices),
        ),
      );
    }
    final first = pending.first;
    final l10n = context.l10n;
    final pad = pagePadding(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(pad, GlassSpacing.s4, pad, GlassSpacing.s4),
      child: InfoBanner(
        key: const ValueKey('pending-approval-banner'),
        tone: BannerTone.warning,
        icon: Icons.devices_other_rounded,
        title: l10n.shellApprovalBannerTitle(pending.length),
        message: l10n.shellApprovalBannerMessage(
          first.device.name,
          first.device.platform.localized(l10n),
          formatRelative(l10n, first.createdAt),
        ),
        action: TextButton(onPressed: () => context.go(AppRoutes.devices), child: Text(l10n.commonReview)),
      ),
    );
  }
}

/// "A new device signed in" (protocol 1.7 `device_registered`), only on a
/// device that is itself trusted for the open vault: "It's me" dismisses,
/// "Revoke…" revokes after confirmation.
class _NewDeviceBanner extends ConsumerWidget {
  const _NewDeviceBanner();

  Future<void> _revoke(BuildContext context, WidgetRef ref, NewDeviceNotice notice) async {
    final l10n = context.l10n;
    final ok = await showConfirmDialog(
      context,
      title: l10n.devicesRevokeTitle(notice.name),
      message: l10n.devicesRevokeMessage,
      confirmLabel: l10n.devicesRevokeConfirm,
      destructive: true,
    );
    if (!ok || !context.mounted) return;
    final service = ref.read(devicesServiceProvider);
    final done = await runWithFeedback(context, () async {
      await service.revoke(notice.deviceId);
      return true;
    }, success: l10n.shellNewDeviceRevoked(notice.name));
    if (done ?? false) service.dismissNewDevice(notice.deviceId);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notices = ref.watch(newDevicesProvider).value ?? const <NewDeviceNotice>[];
    if (notices.isEmpty) return const SizedBox.shrink();
    final vaultId = ref.watch(vaultStatusProvider).value?.vaultId;
    final current = ref.watch(devicesProvider).value?.current;
    // Only a trusted device can vouch for (or revoke) the newcomer.
    if (current == null || !current.isTrustedFor(vaultId)) return const SizedBox.shrink();
    final notice = notices.last;
    final l10n = context.l10n;
    final pad = pagePadding(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(pad, GlassSpacing.s4, pad, GlassSpacing.s4),
      child: InfoBanner(
        key: const ValueKey('new-device-banner'),
        tone: BannerTone.warning,
        icon: Icons.phonelink_lock_rounded,
        title: l10n.shellNewDeviceTitle(notice.name, notice.platform.localized(l10n)),
        message: l10n.shellNewDeviceMessage(formatRelative(l10n, notice.createdAt)),
        action: Wrap(
          spacing: GlassSpacing.s8,
          runSpacing: GlassSpacing.s4,
          children: [
            GlassButton(
              key: const ValueKey('new-device-its-me'),
              onPressed: () => ref.read(devicesServiceProvider).dismissNewDevice(notice.deviceId),
              label: l10n.shellNewDeviceItsMe,
            ),
            GlassButton(
              key: const ValueKey('new-device-revoke'),
              style: GlassButtonStyle.destructiveQuiet,
              onPressed: () => _revoke(context, ref, notice),
              label: l10n.shellNewDeviceRevoke,
            ),
          ],
        ),
      ),
    );
  }
}
