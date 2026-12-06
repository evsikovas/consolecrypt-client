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
  const SessionAgentPanel({super.key, required this.parent});
  final TerminalTab parent;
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

  Future<void> lifecycle(String action, String label, String message) => run((tab) async {
    final ok = await showConfirmDialog(
      context,
      title: label,
      message: message,
      confirmLabel: label,
      destructive: action == 'remove',
    );
    if (ok && current(tab)) await service.sessionAgentAction(widget.parent.sessionId, action);
  });

  Future<void> attach(TerminalTab tab, String id, String label, bool large) async {
    if (!current(tab)) return;
    await ref.read(terminalTabsProvider.notifier).attachAgent(tab, id, label: label, large: large);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final tab = ref.watch(terminalTabsProvider).active;
    final result = ref.watch(_host(widget.parent));
    final retry = IconButton(
      onPressed: busy ? null : () => ref.invalidate(_host(widget.parent)),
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
              Expanded(child: Text(widget.parent.target.label, style: GlassTokens.of(context).typography.bodyEmph)),
              retry,
            ],
          ),
          if (failure != null) SelectableText(message(failure!)),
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
              return [
                Text("${host['user']} · ${host['arch']}"),
                if (host['version'] case final String version when installed) Text(l.aboutVersion(version)),
                const SizedBox(height: 12),
                if (host['histories'] case final int n when n > 0) Text(l.sessionAgentHistoryCount(n)),
                if (!installed) ...[
                  Text(allowed ? l.sessionAgentIntro : l.sessionAgentRequirements),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: allowed && !busy
                        ? () => lifecycle(
                            'install',
                            l.sessionAgentInstall,
                            l.sessionAgentInstallAt("${host['home']}/.local/share/consolecrypt/session-agent"),
                          )
                        : null,
                    child: Text(l.sessionAgentInstall),
                  ),
                ] else if (!ready) ...[
                  Text(host['active'] == true ? l.sessionAgentForwarding : l.sessionAgentStopped),
                  if (host['active'] != true)
                    FilledButton(
                      onPressed: busy || !allowed
                          ? null
                          : () => lifecycle('start', l.sessionAgentStart, l.sessionAgentStartHint),
                      child: Text(l.sessionAgentStart),
                    ),
                ] else ...[
                  FilledButton.icon(
                    icon: const Icon(Icons.add_rounded),
                    label: Text(l.sessionAgentNew),
                    onPressed: busy
                        ? null
                        : () => run((from) async {
                            final name = (await showTextInputDialog(
                              context,
                              title: l.sessionAgentNew,
                              label: l.commonName,
                              confirmLabel: l.commonCreate,
                            ))?.trim();
                            if (name == null || name.isEmpty || !current(from)) return;
                            final created = await service.sessionAgentAction(widget.parent.sessionId, 'create', {
                              'name': name,
                            });
                            await attach(from, created['session'] as String, name, large);
                          }),
                  ),
                  if (sessions.isEmpty)
                    Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Text(l.sessionAgentEmpty)),
                  for (final s in sessions)
                    if (s['session'] case final String id)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text((labels[id] as String?) ?? id),
                        subtitle: Text(s['running'] == true ? l.sessionAgentRunning : l.sessionAgentEnded),
                        onTap: !busy && s['running'] == true
                            ? () => run((from) => attach(from, id, (labels[id] as String?) ?? id, large))
                            : null,
                        trailing: IconButton(
                          tooltip: l.sessionAgentStop,
                          icon: const Icon(Icons.stop_circle_outlined),
                          onPressed: busy
                              ? null
                              : () => run((from) async {
                                  final ok = await showConfirmDialog(
                                    context,
                                    title: l.sessionAgentStop,
                                    message: l.sessionAgentStopHint,
                                    confirmLabel: l.sessionAgentStop,
                                    destructive: true,
                                  );
                                  if (ok && current(from)) {
                                    await service.sessionAgentAction(widget.parent.sessionId, 'close', {'session': id});
                                  }
                                }),
                        ),
                      ),
                  if (tab?.agentSession != null)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(l.tmuxDetach),
                      subtitle: Text(
                        tab!.agentWire == 'CCZ3'
                            ? l.sessionAgent64
                            : tab.agentLargeRequested
                            ? l.sessionAgentFallback
                            : l.sessionAgent16,
                      ),
                      onTap: busy ? null : () => ref.read(terminalTabsProvider.notifier).detachChildSession(tab),
                    ),
                  const Divider(),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(l.sessionAgentLarge),
                    subtitle: Text(l.sessionAgentNext),
                    value: large,
                    onChanged: busy
                        ? null
                        : (v) => run((_) async {
                            await service.sessionAgentAction(widget.parent.sessionId, 'preference', {'large': v});
                          }),
                  ),
                  if (live) Text(l.sessionAgentBusy),
                  if (host['version'] != host['available_version'])
                    TextButton(
                      onPressed: busy || live
                          ? null
                          : () => lifecycle('install', l.sessionAgentUpdate, l.sessionAgentUpdateHint),
                      child: Text(l.sessionAgentUpdate),
                    ),
                  TextButton(
                    onPressed: busy || live
                        ? null
                        : () => lifecycle('remove', l.sessionAgentRemove, l.sessionAgentRemoveHint),
                    child: Text(l.sessionAgentRemove),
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
