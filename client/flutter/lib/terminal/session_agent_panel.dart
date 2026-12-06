import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/services/session_agent_service.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

final _host = FutureProvider.autoDispose.family<Map<String, dynamic>, TerminalTab>((ref, parent) {
  final service = ref.watch(terminalServiceProvider) as SessionAgentService;
  return service.sessionAgentAction(parent.sessionId, 'probe');
});

class SessionAgentPanel extends ConsumerStatefulWidget {
  const SessionAgentPanel({super.key, required this.parent, this.hasOuterTitle = false});
  final TerminalTab parent;
  final bool hasOuterTitle;
  @override
  ConsumerState<SessionAgentPanel> createState() => _SessionAgentPanelState();
}

class _SessionAgentPanelState extends ConsumerState<SessionAgentPanel> {
  bool busy = false;
  Object? failure;

  String message(Object error) {
    final l = context.l10n;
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
        case 'sessions_running':
          return l.sessionAgentBusy;
        case 'another viewer is attached':
          return l.sessionAgentInUse;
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

  Future<void> attach(TerminalTab tab, String id, String label, bool large) async {
    if (!current(tab)) return;
    await ref.read(terminalTabsProvider.notifier).attachAgent(tab, id, label: label, large: large);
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
                IconButton.filled(
                  key: const ValueKey('agent-new-session'),
                  tooltip: l.sessionAgentNew,
                  style: IconButton.styleFrom(
                    foregroundColor: Colors.white,
                    backgroundColor: GlassPalette.brandBlue,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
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
              final enableLinger =
                  host['policy_reason'] == 'linger_disabled' &&
                  host['linux'] == true &&
                  ['x86_64', 'aarch64'].contains(host['arch']);
              final (reason, command) = switch (host['policy_reason']) {
                'platform' => (l.sessionAgentPlatform, null),
                'systemd_missing' => (l.sessionAgentSystemdMissing, null),
                'linger_disabled' => (l.sessionAgentLingerDisabled, null),
                'loginctl_failed' => (l.sessionAgentLoginctlFailed, r'loginctl show-user "$(id -u)" -p Linger'),
                'user_manager_unavailable' => (
                  l.sessionAgentManagerUnavailable,
                  r'systemctl status "user@$(id -u).service"',
                ),
                _ => (l.sessionAgentRequirements, null),
              };
              return [
                if (!widget.hasOuterTitle) Text(account),
                const SizedBox(height: 16),
                if (failure case final AppException e when e.args['rule'] == 'linger_denied')
                  if (host['uid'] case final int uid)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: SelectableText('loginctl enable-linger $uid'),
                    ),
                if (!allowed && (!installed || !ready && host['active'] != true)) ...[
                  Text(reason),
                  if (command != null) ...[const SizedBox(height: 8), SelectableText(command)],
                ],
                if (!installed) ...[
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
                    child: Text(l.sessionAgentInstall),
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
                  if (sessions.isEmpty)
                    Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Text(l.sessionAgentEmpty)),
                  for (final s in sessions)
                    if (s['session'] case final String id)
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
                  const SizedBox(height: 16),
                  ExpansionTile(
                    key: PageStorageKey(('agent-settings', widget.parent.sessionId)),
                    tilePadding: EdgeInsets.zero,
                    childrenPadding: const EdgeInsets.only(bottom: 8),
                    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                    title: Text(l.sessionAgentSettings),
                    children: [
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
                          if (host['version'] != host['available_version'])
                            TextButton(
                              onPressed: busy || live
                                  ? null
                                  : () => lifecycle(
                                      'install',
                                      l.sessionAgentUpdate,
                                      l.sessionAgentUpdateHint,
                                      enableLinger: enableLinger,
                                    ),
                              child: Text(l.sessionAgentUpdate),
                            ),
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
