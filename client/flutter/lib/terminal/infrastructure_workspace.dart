import 'package:consolecrypt/app/features.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/hosts/hosts_screen.dart' show connectToHost;
import 'package:consolecrypt/sftp/sftp_actions.dart';
import 'package:consolecrypt/sftp/sftp_controller.dart';
import 'package:consolecrypt/sftp/widgets/sftp_activity.dart';
import 'package:consolecrypt/sftp/widgets/sftp_file_list.dart';
import 'package:consolecrypt/sftp/widgets/sftp_path_bar.dart';
import 'package:consolecrypt/terminal/session_agent_panel.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

enum _View { files, transfers, tasks }

/// Presentation only. The existing terminal card, file manager and session
/// controller remain the sole owners of their connections.
class InfrastructureWorkspace extends ConsumerStatefulWidget {
  const InfrastructureWorkspace({required this.layout, required this.child, super.key});
  final WorkspaceLayout layout;
  final Widget child;
  @override
  ConsumerState<InfrastructureWorkspace> createState() => _InfrastructureState();
}

class _InfrastructureState extends ConsumerState<InfrastructureWorkspace> {
  _View view = _View.files;
  bool folded = false;
  double? height, width;
  void commit() {
    final settings = ref.read(settingsServiceProvider);
    final local = settings.currentLocal;
    if (local.workspaceLayouts.current == widget.layout) {
      runWithFeedback(
        context,
        () => settings.updateLocal(
          local.changeLayout({if (height != null) 'dockHeight': height, if (width != null) 'treeWidth': width}),
        ),
      );
    }
    setState(() {
      height = null;
      width = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final layout = widget.layout;
    final active = ref.watch(activeSshTerminalProvider);
    return LayoutBuilder(
      builder: (context, box) {
        final tree = layout.tree && box.maxWidth >= 804;
        final treeSize = tree
            ? (width ?? layout.treeWidth).clamp(192.0, (box.maxWidth - 600).clamp(192.0, 368.0))
            : 0.0;
        final dock = layout.dock && active != null && box.maxHeight >= 440 && box.maxWidth - treeSize >= 524;
        final limit = (box.maxHeight - 252).clamp(180.0, 640.0);
        final size = (height ?? layout.dockHeight).clamp(180.0, limit);
        return Row(
          children: [
            if (tree) ...[
              SizedBox(
                width: treeSize,
                child: _HostTree(
                  metrics: layout.metrics,
                  onFiles: () {
                    if (dock) {
                      setState(() {
                        folded = false;
                        view = _View.files;
                      });
                    } else {
                      context.go(AppRoutes.sftp);
                    }
                  },
                ),
              ),
              MouseRegion(
                cursor: SystemMouseCursors.resizeColumn,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragUpdate: (d) => setState(() => width = (treeSize + d.delta.dx).clamp(192.0, 368.0)),
                  onHorizontalDragEnd: (_) => commit(),
                  onHorizontalDragCancel: () => setState(() => width = null),
                  child: const VerticalDivider(width: 8),
                ),
              ),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: MediaQuery(
                      data: MediaQuery.of(context)
                          .copyWith(size: Size(box.maxWidth - (tree ? treeSize + 8 : 0), box.maxHeight)),
                      child: widget.child,
                    ),
                  ),
                  if (dock) ...[
                    MouseRegion(
                      cursor: SystemMouseCursors.resizeRow,
                      child: GestureDetector(
                        key: const ValueKey('layout-file-divider'),
                        behavior: HitTestBehavior.opaque,
                        onVerticalDragUpdate: folded
                            ? null
                            : (d) => setState(() => height = (size - d.delta.dy).clamp(180.0, limit)),
                        onVerticalDragEnd: (_) => commit(),
                        onVerticalDragCancel: () => setState(() => height = null),
                        child: const Divider(height: 8),
                      ),
                    ),
                    SizedBox(
                      key: const ValueKey('layout-dock'),
                      height: folded ? 40 : size,
                      child: Material(
                        color: Theme.of(context).colorScheme.surfaceContainerLow,
                        child: _Dock(
                          active: active,
                          view: view,
                          folded: folded,
                          select: (v) => setState(() {
                            view = v;
                            folded = false;
                          }),
                          fold: () => setState(() => folded = !folded),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _HostTree extends ConsumerStatefulWidget {
  const _HostTree({required this.metrics, required this.onFiles});
  final bool metrics;
  final VoidCallback onFiles;
  @override
  ConsumerState<_HostTree> createState() => _TreeState();
}

class _TreeState extends ConsumerState<_HostTree> {
  final closed = <ObjectId?>{};
  String query = '';
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final groups = ref.watch(groupByIdProvider);
    final hosts = ref.watch(hostsProvider).value ?? const <Host>[];
    final tabs = ref.watch(terminalTabsProvider);
    final active = ref.watch(activeSshTerminalProvider);
    final byGroup = <ObjectId?, List<Host>>{};
    for (final h in hosts) {
      if (h.isRdp || !h.name.toLowerCase().contains(query)) continue;
      (byGroup[h.groupId] ??= []).add(h);
    }
    final tools = ref.read(workspaceToolsProvider.notifier);
    Widget row(String title, IconData icon, VoidCallback action, {int depth = 0, bool selected = false, Key? key}) {
      final colors = Theme.of(context).colorScheme;
      return Material(
        color: selected ? colors.primary.withValues(alpha: .15) : Colors.transparent,
        child: InkWell(
          key: key,
          onTap: action,
          child: Padding(
            padding: EdgeInsets.fromLTRB(8 + depth * 16, 8, 8, 8),
            child: Row(
              children: [
                if (selected)
                  SizedBox.square(
                    dimension: 16,
                    child: Center(child: Icon(Icons.circle, size: 8, color: GlassTokens.of(context).palette.success)),
                  )
                else
                  Icon(icon, size: 16),
                const SizedBox(width: 8),
                Expanded(child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis)),
              ],
            ),
          ),
        ),
      );
    }

    final hasDocker = active != null && dockerEnabled && ref.watch(sessionHasDockerProvider(active)).value == true;
    return Material(
      key: const ValueKey('layout-host-tree'),
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 8, 4),
            child: Text(l.layoutInfrastructure, style: GlassTokens.of(context).typography.bodyEmph),
          ),
          Padding(
            padding: const EdgeInsets.all(8),
            child: TextField(
              key: const ValueKey('layout-host-search'),
              decoration: InputDecoration(
                hintText: l.commonSearch,
                prefixIcon: const Icon(Icons.search, size: 16),
                isDense: true,
              ),
              onChanged: (s) => setState(() => query = s.trim().toLowerCase()),
            ),
          ),
          Expanded(
            child: ListView(
              primary: false,
              padding: const EdgeInsets.symmetric(horizontal: 4),
              children: [
                for (final group in byGroup.entries) ...[
                  row(
                    groups[group.key]?.name ?? l.inventoryUngrouped,
                    closed.contains(group.key) ? Icons.chevron_right : Icons.expand_more,
                    () => setState(() {
                      if (!closed.remove(group.key)) closed.add(group.key);
                    }),
                  ),
                  if (!closed.contains(group.key))
                    for (final host in group.value) ...[
                      row(
                        host.name,
                        Icons.dns_outlined,
                        () {
                          final i = tabs.tabs.indexWhere(
                            (t) => t.focused.host?.id == host.id && t.focused.isConnected && !t.focused.exited,
                          );
                          if (i >= 0) {
                            ref.read(terminalTabsProvider.notifier).activate(i);
                          } else {
                            connectToHost(context, ref, host);
                          }
                        },
                        depth: 1,
                        selected: active?.host?.id == host.id,
                        key: ValueKey('layout-host-${host.id.value}'),
                      ),
                      if (active?.host?.id == host.id) ...[
                        row(l.layoutFiles, Icons.folder_outlined, widget.onFiles, depth: 2),
                        if (hasDocker)
                          row(l.dockerTitle, Icons.layers_outlined, () => tools.toggle(WorkspaceTool.docker), depth: 2),
                        row(l.navPortForwards, Icons.swap_horiz, () => tools.toggle(WorkspaceTool.forwards), depth: 2),
                        if (ref.watch(sessionAgentSupportedProvider))
                          row(
                            l.sessionAgentTitle,
                            Icons.terminal_rounded,
                            () => tools.toggle(WorkspaceTool.agent),
                            depth: 2,
                          ),
                      ],
                    ],
                ],
                if (byGroup.isEmpty) row(l.navHosts, Icons.dns_outlined, () => context.go(AppRoutes.hosts)),
              ],
            ),
          ),
          if (widget.metrics && active != null && MediaQuery.sizeOf(context).height > 420) _Metrics(tab: active),
        ],
      ),
    );
  }
}

class _Metrics extends ConsumerWidget {
  const _Metrics({required this.tab});
  final TerminalTab tab;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    return InkWell(
      onTap: () => ref.read(workspaceToolsProvider.notifier).toggle(WorkspaceTool.server),
      child: ValueListenableBuilder(
        valueListenable: tab.hostMetrics,
        builder: (context, history, _) {
          final sample = history.latest;
          Widget line(String label, double? number) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Expanded(flex: 3, child: Text(label, overflow: TextOverflow.ellipsis, maxLines: 1)),
                Text(number == null ? '—' : '${number.round()}%'),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: LinearProgressIndicator(value: ((number ?? 0) / 100).clamp(0, 1))),
              ],
            ),
          );
          return Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Divider(),
                Row(
                  children: [
                    Expanded(child: Text(tab.host!.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                    const Icon(Icons.show_chart, size: 16),
                  ],
                ),
                line('CPU', sample?.cpu),
                line(l.hostMetricsRam, sample?.memoryPercent),
                line(l.monitorDiskShort, sample?.diskPercent),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _Dock extends ConsumerStatefulWidget {
  const _Dock({
    required this.active,
    required this.view,
    required this.folded,
    required this.select,
    required this.fold,
  });
  final TerminalTab active;
  final _View view;
  final bool folded;
  final ValueChanged<_View> select;
  final VoidCallback fold;
  @override
  ConsumerState<_Dock> createState() => _DockState();
}

class _DockState extends ConsumerState<_Dock> {
  final focus = FocusNode();
  @override
  void dispose() {
    focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final parent = widget.active.sshParent ?? widget.active;
    final tasks = ref.watch(sessionAgentSupportedProvider);
    final view = widget.view == _View.tasks && !tasks ? _View.files : widget.view;
    Widget button(_View v, String title) => TextButton.icon(
      icon: Icon(switch (v) {
        _View.files => Icons.folder_outlined,
        _View.transfers => Icons.swap_vert,
        _View.tasks => Icons.task_outlined,
      }, size: 16),
      key: ValueKey('layout-dock-${v.name}'),
      onPressed: () => widget.select(v),
      style: TextButton.styleFrom(
        foregroundColor: v == view && !widget.folded
            ? Theme.of(context).colorScheme.primary
            : Theme.of(context).colorScheme.onSurface,
      ),
      label: Text(title),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 40,
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      button(_View.files, l.layoutFiles),
                      button(_View.transfers, l.layoutTransfers),
                      if (tasks) button(_View.tasks, l.layoutTasks),
                    ],
                  ),
                ),
              ),
              if (view != _View.transfers)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 160),
                  child: Text(widget.active.host!.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              IconButton(
                onPressed: widget.fold,
                tooltip: widget.folded ? l.commonOpen : l.commonClose,
                icon: Icon(widget.folded ? Icons.expand_less : Icons.expand_more, size: 18),
              ),
            ],
          ),
        ),
        if (!widget.folded)
          Expanded(
            child: switch (view) {
              _View.files => _files(context),
              _View.transfers => const SftpTransferPanel(),
              _View.tasks => SessionAgentPanel(key: ValueKey(parent.sessionId), parent: parent, initialTasks: true),
            },
          ),
      ],
    );
  }

  Widget _files(BuildContext context) {
    final l = context.l10n;
    final state = ref.watch(sftpControllerProvider);
    final host = widget.active.host!;
    final controller = ref.read(sftpControllerProvider.notifier);
    if (state.connecting) return const Center(child: CircularProgressIndicator());
    if (state.isConnected && state.host?.id != host.id) {
      return Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(l.layoutOtherHost, textAlign: TextAlign.center),
              TextButton(onPressed: () => context.go(AppRoutes.sftp), child: Text(l.terminalOpenSftp)),
            ],
          ),
        ),
      );
    }
    if (!state.isConnected) {
      return Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (state.error != null) Text(errorMessage(l, state.error!), textAlign: TextAlign.center),
              OutlinedButton.icon(
                key: const ValueKey('layout-dock-connect'),
                icon: const Icon(Icons.folder_outlined),
                label: Text('${l.commonConnect} · ${host.name}'),
                onPressed: () {
                  final current = ref.read(sftpControllerProvider);
                  if (current.isConnected ||
                      current.connecting ||
                      ref.read(appStageProvider) != AppStage.unlocked ||
                      ref.read(activeSshTerminalProvider) != widget.active) {
                    return;
                  }
                  runWithFeedback(context, () => controller.connect(host));
                },
              ),
            ],
          ),
        ),
      );
    }
    final selection = state.selectedEntries;
    return Column(
      children: [
        Row(
          children: [
            Expanded(child: SftpPathBar(onEditingDone: focus.requestFocus)),
            for (final a in [SftpAction.uploadHere, SftpAction.download, SftpAction.refresh])
              IconButton(
                icon: Icon(a.icon, size: 16),
                tooltip: a.label(l),
                onPressed: SftpActions.isEnabled(a, selection)
                    ? () => SftpActions(context, ref).run(a, selection)
                    : null,
              ),
            IconButton(
              onPressed: () => context.go(AppRoutes.sftp),
              tooltip: l.terminalOpenSftp,
              icon: const Icon(Icons.open_in_full, size: 16),
            ),
          ],
        ),
        Expanded(child: SftpFileList(focusNode: focus)),
      ],
    );
  }
}
