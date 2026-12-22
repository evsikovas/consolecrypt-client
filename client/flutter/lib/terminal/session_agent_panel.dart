import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/automation/automation_providers.dart';
import 'package:consolecrypt/automation/automation_runners_dialog.dart';
import 'package:consolecrypt/automation/automation_scope_guard.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/services/session_agent_service.dart';
import 'package:consolecrypt/core/widgets/action_list_row.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/terminal/agent_task_details.dart';
import 'package:consolecrypt/terminal/agent_task_dialog.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

final _host = FutureProvider.autoDispose.family<Map<String, dynamic>, TerminalTab>((ref, parent) {
  final service = ref.watch(terminalServiceProvider) as SessionAgentService;
  return service.sessionAgentAction(parent.sessionId, 'probe');
});

class SessionAgentPanel extends ConsumerStatefulWidget {
  const SessionAgentPanel({super.key, required this.parent, this.initialTasks = false, this.hasOuterTitle = false});
  final TerminalTab parent;
  final bool hasOuterTitle;
  final bool initialTasks;
  @override
  ConsumerState<SessionAgentPanel> createState() => _SessionAgentPanelState();
}

class _SessionAgentPanelState extends ConsumerState<SessionAgentPanel> {
  bool busy = false;
  bool? _showTasks;
  Object? failure;
  Set<String>? _selectedTasks;

  @override
  void didUpdateWidget(SessionAgentPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.parent, widget.parent)) {
      _selectedTasks = null;
      _showTasks = null;
      failure = null;
    }
  }

  Future<void> deleteTasks(Set<String> selected, String account) => run((tab) async {
    final l = context.l10n;
    final parent = widget.parent;
    final ids = selected.toList(growable: false);
    if (ids.isEmpty) return;
    final ok = await showConfirmDialog(
      context,
      title: l.agentTaskDeleteTitle,
      message: l.agentTaskDeleteHint(ids.length, account),
      confirmLabel: l.commonDelete,
      destructive: true,
    );
    if (!ok || !current(tab) || !identical(parent, widget.parent)) return;
    await service.sessionAgentAction(parent.sessionId, 'task_delete', {'sessions': ids});
    if (mounted && identical(parent, widget.parent)) setState(() => _selectedTasks = null);
  });

  String message(Object error) {
    final l = context.l10n;
    if (error is FormatException && error.message == 'invalid_task_id') return l.agentTaskInvalidId;
    if (error is AppException) {
      switch (error.args['rule']) {
        case 'linger_denied':
          return l.sessionAgentLingerDenied;
        case 'user_manager_unavailable':
          return l.sessionAgentManagerUnavailable;
        case 'loginctl_failed':
          return l.sessionAgentLoginctlFailed;
        case 'linger_disabled':
          return l.sessionAgentLingerDisabled;
        case 'python_required':
          return l.sessionAgentPython;
        case 'host_probe_failed':
        case 'logout_policy':
          return l.sessionAgentRequirements;
        case 'task_running':
        case 'task_not_found':
          return l.agentTaskDeleteBlocked;
        case 'sessions_running':
          return l.sessionAgentBusy;
      }
    }
    return errorMessage(l, error);
  }

  TerminalTab? get active => ref.read(terminalTabsProvider).active;
  bool current(TerminalTab? tab) =>
      mounted &&
      tab != null &&
      identical(active, tab) &&
      identical(tab.sshParent ?? tab, widget.parent) &&
      widget.parent.isConnected &&
      !widget.parent.exited;
  SessionAgentService get service => ref.read(terminalServiceProvider) as SessionAgentService;

  Future<void> run(Future<void> Function(TerminalTab tab) action) async {
    final tab = active;
    if (busy || !current(tab)) return;
    setState(() {
      busy = true;
      failure = null;
    });
    try {
      await action(tab!);
    } catch (e) {
      if (mounted) setState(() => failure = e);
    } finally {
      if (mounted) {
        setState(() => busy = false);
        ref.invalidate(_host(widget.parent));
      }
    }
  }

  Future<void> lifecycle(String action, String label, String message, {bool enableLinger = false}) => run((tab) async {
    final ok = await showConfirmDialog(
      context,
      title: label,
      message: enableLinger ? '$message\n\n${context.l10n.sessionAgentLingerConfirm}' : message,
      confirmLabel: label,
      destructive: action == 'remove',
    );
    if (!ok || !current(tab)) return;
    if (enableLinger) {
      await service.sessionAgentAction(widget.parent.sessionId, 'enable_linger');
      if (!current(tab)) return;
    }
    await service.sessionAgentAction(widget.parent.sessionId, action);
  });

  Future<void> configureAnsible(String? instance) => run((tab) async {
    final parent = widget.parent;
    final runners = ref.read(automationRunnerServiceProvider);
    final scope = ref.read(automationScopeProvider);
    if (runners == null || !scope.unlocked) return;
    final catalog = await ref.read(automationRunnersProvider.future);
    if (!mounted ||
        !current(tab) ||
        !identical(widget.parent, parent) ||
        !identical(ref.read(automationScopeProvider), scope) ||
        catalog == null ||
        catalog.readOnly) {
      return;
    }
    final existing = catalog.runners
        .where(
          (r) =>
              r.configuration?['kind'] == 'service_remote' &&
              r.configuration?['identity_id'] == instance &&
              r.configuration?['host_id'] == parent.host?.id.value,
        )
        .firstOrNull;
    if (existing?.readOnly == true) return;
    final alreadyRegistered = catalog.runners.any(
      (r) => r.configuration?['kind'] == 'service_remote' && r.configuration?['identity_id'] == instance,
    );
    await showGlassDialog<void>(
      context,
      builder: (_) => AutomationScopeGuard(
        scope: scope,
        builder: (_) => AutomationRunnersDialog(
          scope: scope,
          service: runners,
          initialRunner: existing,
          agentHost: parent.host,
          agentInstance: alreadyRegistered ? null : instance,
        ),
      ),
    );
  });

  Future<void> attach(TerminalTab tab, String id, String label, bool large) async {
    if (!current(tab)) return;
    await ref.read(terminalTabsProvider.notifier).attachAgent(tab, id, label: label, large: large);
  }

  Future<void> shareResult(TerminalTab from, String id) async {
    final parent = widget.parent;
    final backend = service;
    final approval = await showAppDialog<AgentTaskApproval>(
      context,
      secure: true,
      builder: (_) => AgentTaskDialog(host: parent.target.label, existingId: id),
    );
    if (approval == null || !current(from)) return;
    final result = await backend.sessionAgentAction(parent.sessionId, 'task_access', {
      'session': id,
      'output': approval.output,
    });
    if (!current(from) || !mounted) {
      await backend.sessionAgentAction(parent.sessionId, 'task_revoke', {'session': id});
      return;
    }
    await showAppDialog<void>(
      context,
      secure: true,
      builder: (context) => Consumer(
        builder: (context, ref, _) {
          final l = context.l10n;
          final unlocked = ref.watch(vaultStatusProvider).value?.isUnlocked == true;
          final tabs = ref.watch(terminalTabsProvider);
          bool available() => unlocked && parent.isConnected && tabs.tabs.any((t) => t.allPanes.contains(parent));
          return GlassDialog(
            title: l.agentTaskAccess,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [SelectableText(id), const SizedBox(height: 8), Text(l.agentTaskDelivery)],
            ),
            secondaryActions: [GlassButton(label: l.commonClose, onPressed: () => closeDialog<void>(context))],
            primaryAction: GlassButton.prominent(
              label: l.agentTaskCopy,
              onPressed: available()
                  ? () => copySecretWithNotice(
                      context,
                      ref,
                      result['access'] as String,
                      limit: const Duration(seconds: 30),
                      isCurrent: () =>
                          parent.isConnected &&
                          ref.read(vaultServiceProvider).currentStatus.isUnlocked &&
                          ref.read(terminalTabsProvider).tabs.any((t) => t.allPanes.contains(parent)),
                    )
                  : null,
            ),
          );
        },
      ),
    );
  }

  Future<void> inspectTask(TerminalTab from, String id, String label, bool live, bool large) async {
    final choice = await showAppDialog<AgentTaskAction>(
      context,
      secure: true,
      builder: (_) => AgentTaskDetails(parent: widget.parent, id: id, title: label, live: live),
    );
    if (choice == null || !current(from)) return;
    switch (choice) {
      case AgentTaskAction.open:
        await attach(from, id, label, large);
      case AgentTaskAction.access:
        await shareResult(from, id);
      case AgentTaskAction.revoke:
        await service.sessionAgentAction(widget.parent.sessionId, 'task_revoke', {'session': id});
    }
  }

  Future<void> newSession(bool large) => run((from) async {
    final l = context.l10n;
    final name = (await showTextInputDialog(
      context,
      title: l.sessionAgentNew,
      label: l.commonName,
      confirmLabel: l.commonCreate,
    ))?.trim();
    if (name == null || name.isEmpty || !current(from)) return;
    final created = await service.sessionAgentAction(widget.parent.sessionId, 'create', {'name': name});
    if (mounted) setState(() => _showTasks = false);
    await attach(from, created['session'] as String, name, large);
  });

  Widget sessionCard(String id, String label, bool running, TerminalTab? openTab, TerminalTab? activeTab, bool large) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final selected = running && openTab != null && identical(openTab, activeTab);
    final status = !running
        ? l.sessionAgentEnded
        : selected
        ? l.sessionAgentCurrent
        : openTab != null
        ? l.sessionAgentOtherTab
        : l.sessionAgentRunning;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: BorderSide(color: selected ? colors.primary : colors.outlineVariant),
    );
    final open = !busy && running && !selected ? () => run((from) => attach(from, id, label, large)) : null;
    return Semantics(
      key: ValueKey('agent-card-$id'),
      container: true,
      selected: selected,
      child: Material(
        shape: shape,
        color: selected
            ? Color.alphaBlend(colors.primary.withValues(alpha: 0.12), colors.surface)
            : running
            ? colors.surfaceContainerHigh
            : colors.surfaceContainerLow,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InkWell(
                onTap: open,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: theme.textTheme.titleSmall),
                    const SizedBox(height: 4),
                    Text(
                      status,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: selected ? colors.primary : colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  if (selected)
                    Tooltip(
                      message: l.sessionAgentDisconnectHint,
                      child: OutlinedButton(
                        onPressed: busy
                            ? null
                            : () => run((from) => ref.read(terminalTabsProvider.notifier).detachChildSession(from)),
                        child: Text(l.sessionAgentDetach),
                      ),
                    )
                  else if (running)
                    OutlinedButton(onPressed: open, child: Text(l.commonOpen)),
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => run((from) async {
                            final ok = await showConfirmDialog(
                              context,
                              title: label,
                              message: running ? l.sessionAgentStopHint : l.sessionAgentDismissHint,
                              confirmLabel: running ? l.sessionAgentStop : l.sessionAgentDismiss,
                              destructive: running,
                            );
                            if (ok && current(from)) {
                              await service.sessionAgentAction(widget.parent.sessionId, 'close', {'session': id});
                            }
                          }),
                    child: Text(running ? l.sessionAgentStop : l.sessionAgentDismiss),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final tabs = ref.watch(terminalTabsProvider);
    final tab = tabs.active;
    final result = ref.watch(_host(widget.parent));
    final hostData = result.asData?.value;
    final user = hostData?['user'];
    final account = user is String ? '$user@${widget.parent.target.label}' : widget.parent.target.label;
    final retry = IconButton(
      onPressed: busy
          ? null
          : () {
              setState(() => failure = null);
              ref.invalidate(_host(widget.parent));
            },
      tooltip: l.dockerRefresh,
      icon: const Icon(Icons.refresh_rounded),
    );
    return Material(
      type: MaterialType.transparency,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  widget.hasOuterTitle ? account : l.sessionAgentTitle,
                  style: GlassTokens.of(context).typography.bodyEmph,
                ),
              ),
              if (hostData?['installed'] == true && hostData?['ready'] == true)
                IconButton(
                  key: const ValueKey('agent-new-session'),
                  tooltip: l.sessionAgentNew,
                  style: IconButton.styleFrom(
                    foregroundColor: GlassTokens.of(context).palette.accent,
                    fixedSize: const Size.square(32),
                    minimumSize: const Size.square(32),
                    padding: EdgeInsets.zero,
                  ),
                  onPressed: busy ? null : () => newSession(hostData?['large'] == true),
                  icon: const Icon(Icons.add_rounded, size: 20),
                ),
              retry,
            ],
          ),
          if (busy) const LinearProgressIndicator(),
          if (failure != null)
            Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: SelectableText(message(failure!))),
          ...result.when<List<Widget>>(
            loading: () => [const LinearProgressIndicator()],
            error: (e, _) => [Text(l.sessionAgentUnavailable), const SizedBox(height: 8), SelectableText(message(e))],
            data: (host) {
              final instances = (host['ansibleInstances'] as List? ?? const [])
                  .whereType<String>()
                  .where((id) => RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$').hasMatch(id))
                  .toList();
              final installed = host['installed'] == true;
              final ready = installed && host['ready'] == true;
              final large = host['large'] == true;
              final allowed =
                  host['linux'] == true && host['policy'] == true && ['x86_64', 'aarch64'].contains(host['arch']);
              final sessions = (host['sessions'] as List<Object?>? ?? const [])
                  .whereType<Map<String, dynamic>>()
                  .toList();
              final labels = host['labels'] as Map<String, dynamic>? ?? const <String, dynamic>{};
              final live = sessions.where((s) => s['running'] == true).isNotEmpty;
              final tasks = (host['tasks'] as List<Object?>? ?? const []).whereType<Map<String, dynamic>>();
              String titleOf(Map<String, dynamic> task) => task['operation'] is String
                  ? switch (task['operation']) {
                      'resource_usage' => l.hostMetricsTitle,
                      'host_info' => l.cliProfileHostInfo,
                      'uptime' => l.cliProfileUptime,
                      'disk_usage' => l.cliProfileDisk,
                      'save_note' => l.cliProfileNote,
                      _ => task['label'] as String,
                    }
                  : task['label'] as String;
              final deletable = <String>{
                for (final task in tasks)
                  if (task['id'] case final String id
                      when const {'finished', 'failed', 'expired', 'interrupted'}.contains(task['state']) &&
                          !sessions.any((s) => s['session'] == id && s['running'] == true))
                    id,
              };
              final selected = _selectedTasks?.intersection(deletable);
              void toggleTask(String id) {
                setState(() {
                  if (!_selectedTasks!.remove(id)) _selectedTasks!.add(id);
                });
              }

              final taskIds = tasks.map((t) => t['id']).toSet();
              final hasViews = !AppPlatform.isMobile && (sessions.isNotEmpty || tasks.isNotEmpty);
              final showTasks =
                  hasViews &&
                  (_showTasks ??
                      (widget.initialTasks ||
                          tasks.isNotEmpty && sessions.every((s) => taskIds.contains(s['session']))));
              final enableLinger =
                  host['policy_reason'] == 'linger_disabled' &&
                  host['linux'] == true &&
                  ['x86_64', 'aarch64'].contains(host['arch']);
              final (reason, command) = switch (host['policy_reason']) {
                'platform' => (l.sessionAgentPlatform, null),
                'systemd_missing' => (l.sessionAgentSystemdMissing, null),
                'linger_disabled' => (l.sessionAgentLingerDisabled, null),
                'loginctl_failed' => (
                  l.sessionAgentLoginctlFailed,
                  r'loginctl show-user "$(id -u)" -p Linger', // l10n-ignore: reviewed shell command
                ),
                'user_manager_unavailable' => (
                  l.sessionAgentManagerUnavailable,
                  r'systemctl status "user@$(id -u).service"', // l10n-ignore: reviewed shell command
                ),
                _ => (l.sessionAgentRequirements, null),
              };
              final canConfigure = !AppPlatform.isMobile && widget.parent.host != null && host['linux'] == true;
              final automationActions = <Widget>[
                if (canConfigure && instances.isEmpty)
                  ActionListRow(
                    title: installed ? l.agentEnableAutomation : l.automationBundledAgentInstall,
                    onPressed: busy ? null : () => configureAnsible(null),
                  ),
                if (canConfigure)
                  for (final instance in instances)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: ActionListRow(
                        title: l.agentManageAutomation,
                        subtitle: instances.length > 1 ? instance : null,
                        onPressed: busy ? null : () => configureAnsible(instance),
                      ),
                    ),
              ];
              return [
                if (!widget.hasOuterTitle) Text(account),
                const SizedBox(height: 16),
                if (installed &&
                    (allowed || enableLinger) &&
                    (host['version'] != host['available_version'] || host['session_cli_current'] == false)) ...[
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      key: const ValueKey('agent-update'),
                      icon: const Icon(Icons.system_update_alt_rounded),
                      label: Text(l.sessionAgentUpdate),
                      onPressed: busy || live
                          ? null
                          : () => lifecycle(
                              'install',
                              l.sessionAgentUpdate,
                              l.sessionAgentUpdateHint,
                              enableLinger: enableLinger,
                            ),
                    ),
                  ),
                  if (live) Text(l.sessionAgentBusy),
                  const SizedBox(height: 8),
                ],
                if (!ready && automationActions.isNotEmpty) ...[
                  Text(l.agentRolesDescription),
                  const SizedBox(height: 8),
                  ...automationActions,
                  const SizedBox(height: 16),
                ],
                if (failure case final AppException e when e.args['rule'] == 'linger_denied')
                  if (host['uid'] case final int uid)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: SelectableText('loginctl enable-linger $uid'), // l10n-ignore: reviewed shell command
                    ),
                if (!allowed && (!installed || !ready && host['active'] != true)) ...[
                  Text(reason),
                  if (command != null) ...[const SizedBox(height: 8), SelectableText(command)],
                ],
                if (!installed) ...[
                  Text(l.sessionAgentUserInstall(host['user'] as String)),
                  if (allowed) Text(l.sessionAgentIntro),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: (allowed || enableLinger) && !busy
                        ? () => lifecycle(
                            'install',
                            l.sessionAgentInstall,
                            l.sessionAgentInstallAt("${host['home']}/.local/share/consolecrypt/session-agent"),
                            enableLinger: enableLinger,
                          )
                        : null,
                    child: Text(
                      widget.parent.host != null && !AppPlatform.isMobile
                          ? l.automationBundledSessionsOnly
                          : l.sessionAgentInstall,
                    ),
                  ),
                ] else if (!ready) ...[
                  if (host['active'] == true || allowed)
                    Text(host['active'] == true ? l.sessionAgentForwarding : l.sessionAgentStopped),
                  if (host['active'] != true)
                    FilledButton(
                      onPressed: busy || !(allowed || enableLinger)
                          ? null
                          : () => lifecycle(
                              'start',
                              l.sessionAgentStart,
                              l.sessionAgentStartHint,
                              enableLinger: enableLinger,
                            ),
                      child: Text(l.sessionAgentStart),
                    ),
                ] else ...[
                  if (hasViews) ...[
                    GlassSegmented<bool>(
                      selected: showTasks,
                      segments: [
                        GlassSegment(
                          value: false,
                          label: l.agentSessionList,
                          key: const ValueKey('agent-sessions-view'),
                        ),
                        GlassSegment(value: true, label: l.agentTaskHeading, key: const ValueKey('agent-tasks-view')),
                      ],
                      onChanged: busy
                          ? null
                          : (value) => setState(() {
                              _showTasks = value;
                              _selectedTasks = null;
                            }),
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (!showTasks && sessions.every((s) => taskIds.contains(s['session'])))
                    Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Text(l.sessionAgentEmpty)),
                  if (!showTasks)
                    for (final s in sessions)
                      if (s['session'] case final String id when !taskIds.contains(id))
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: sessionCard(
                            id,
                            (labels[id] as String?) ?? id,
                            s['running'] == true,
                            tabs.tabs
                                .where(
                                  (t) =>
                                      identical(t.sshParent, widget.parent) &&
                                      t.agentSession == id &&
                                      t.isConnected &&
                                      !t.exited,
                                )
                                .firstOrNull,
                            tab,
                            large,
                          ),
                        ),
                  if (showTasks) ...[
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (selected != null) ...[
                          TextButton(
                            key: const ValueKey('agent-task-select-all'),
                            onPressed: busy || deletable.isEmpty
                                ? null
                                : () => setState(() {
                                    _selectedTasks = selected.length == deletable.length ? <String>{} : {...deletable};
                                  }),
                            child: Text(
                              selected.isNotEmpty && selected.length == deletable.length
                                  ? l.agentTaskClear
                                  : l.agentTaskSelectAll,
                            ),
                          ),
                          TextButton.icon(
                            key: const ValueKey('agent-task-delete'),
                            icon: const Icon(Icons.delete_outline_rounded),
                            label: Text('${l.commonDelete} (${selected.length})'),
                            onPressed: busy || selected.isEmpty ? null : () => deleteTasks(selected, account),
                          ),
                          TextButton(
                            onPressed: busy ? null : () => setState(() => _selectedTasks = null),
                            child: Text(l.commonCancel),
                          ),
                        ] else ...[
                          TextButton.icon(
                            icon: const Icon(Icons.search_rounded),
                            label: Text(l.agentTaskById),
                            onPressed: busy
                                ? null
                                : () => run((from) async {
                                    final id = (await showTextInputDialog(
                                      context,
                                      title: l.agentTaskById,
                                      label: 'ID', // l10n-ignore: fixed technical identifier abbreviation
                                      confirmLabel: l.commonOpen,
                                    ))?.trim();
                                    if (id == null || !current(from)) return;
                                    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) {
                                      throw const FormatException('invalid_task_id');
                                    }
                                    final match = tasks.where((t) => t['id'] == id).firstOrNull;
                                    await inspectTask(
                                      from,
                                      id,
                                      match == null ? l.automationJobDetails : titleOf(match),
                                      sessions.any((s) => s['session'] == id && s['running'] == true),
                                      large,
                                    );
                                  }),
                          ),
                          if (deletable.isNotEmpty)
                            TextButton(
                              key: const ValueKey('agent-task-select'),
                              onPressed: busy ? null : () => setState(() => _selectedTasks = <String>{}),
                              child: Text(l.agentTaskSelect),
                            ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (tasks.isEmpty) Text(l.agentTaskEmpty),
                    for (final t in tasks)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Row(
                          children: [
                            if (selected != null)
                              Checkbox(
                                key: ValueKey('agent-check-${t['id']}'),
                                value: selected.contains(t['id']),
                                onChanged: busy || !deletable.contains(t['id'])
                                    ? null
                                    : (_) => toggleTask(t['id'] as String),
                              ),
                            Expanded(
                              child: ActionListRow(
                                key: ValueKey('agent-task-${t['id']}'),
                                title: titleOf(t),
                                subtitle: [
                                  agentTaskStatus(l, t),
                                  if (t['created_at'] case final int seconds
                                      when seconds >= 0 && seconds <= 253402300799)
                                    DateFormat.yMd(l.localeName)
                                        .add_Hm()
                                        .format(DateTime.fromMillisecondsSinceEpoch(seconds * 1000)),
                                ].join(' · '),
                                onPressed: busy || (selected != null && !deletable.contains(t['id']))
                                    ? null
                                    : selected != null
                                    ? () => toggleTask(t['id'] as String)
                                    : () => run(
                                        (from) => inspectTask(
                                          from,
                                          t['id'] as String,
                                          titleOf(t),
                                          sessions.any((s) => s['session'] == t['id'] && s['running'] == true),
                                          large,
                                        ),
                                      ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    const SizedBox(height: 8),
                  ],
                  ExpansionTile(
                    key: PageStorageKey(('agent-settings', widget.parent.sessionId)),
                    tilePadding: EdgeInsets.zero,
                    childrenPadding: const EdgeInsets.only(bottom: 8),
                    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                    title: Text(l.sessionAgentSettings),
                    children: [
                      if (host['user'] case final String user) Text(l.sessionAgentUserInstall(user)),
                      if (automationActions.isNotEmpty) ...[const SizedBox(height: 8), ...automationActions],
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(l.sessionAgentLarge),
                        subtitle: Text(
                          tab?.agentLargeRequested == true && tab?.agentWire == 'CCZ2'
                              ? l.sessionAgentFallback
                              : l.sessionAgentNext,
                        ),
                        value: large,
                        onChanged: busy
                            ? null
                            : (v) => run((_) async {
                                await service.sessionAgentAction(widget.parent.sessionId, 'preference', {'large': v});
                              }),
                      ),
                      const SizedBox(height: 12),
                      if (host['version'] case final String version) Text(l.aboutVersion(version)),
                      Text("${host['arch']}"),
                      if (host['histories'] case final int n when n > 0) Text(l.sessionAgentHistoryCount(n)),
                      const SizedBox(height: 12),
                      if (live) Text(l.sessionAgentBusy),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          TextButton(
                            onPressed: busy || live
                                ? null
                                : () => lifecycle('remove', l.sessionAgentRemove, l.sessionAgentRemoveHint),
                            child: Text(l.sessionAgentRemove),
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ];
            },
          ),
        ],
      ),
    );
  }
}
