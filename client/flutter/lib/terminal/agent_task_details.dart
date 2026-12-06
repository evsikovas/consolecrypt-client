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

enum AgentTaskAction { open, access, revoke }

final _details = FutureProvider.autoDispose.family<Map<String, dynamic>, (TerminalTab, String)>((ref, key) {
  final (parent, id) = key;
  final service = ref.watch(terminalServiceProvider) as SessionAgentService;
  return service.sessionAgentAction(parent.sessionId, 'task_inspect', {'session': id});
});

String agentTaskStatus(AppLocalizations l, Map<String, dynamic> task) {
  final code = task['exit_code'];
  final state = switch (task['state']) {
    'waiting' => l.agentTaskWaiting,
    'queued' => l.automationStateQueued,
    'running' => l.automationStateRunning,
    'finished' when code == 0 => l.automationStateSucceeded,
    'finished' || 'failed' => l.automationStateFailed,
    'expired' => l.enrollmentExpired,
    'interrupted' => l.automationStateInterrupted,
    _ => l.automationStateUnknown,
  };
  return code is int ? '$state · ${l.automationResultExitCode} $code' : state;
}

class AgentTaskDetails extends ConsumerWidget {
  const AgentTaskDetails({super.key, required this.parent, required this.id, required this.title, required this.live});
  final TerminalTab parent;
  final String id;
  final String title;
  final bool live;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final unlocked = ref.watch(vaultStatusProvider).value?.isUnlocked == true;
    final tabs = ref.watch(terminalTabsProvider);
    final available = unlocked && parent.isConnected && tabs.tabs.any((t) => t.allPanes.contains(parent));
    final provider = _details((parent, id));
    final details = available ? ref.watch(provider) : null;
    return GlassDialog(
      title: title,
      titleAction: available
          ? GlassIconButton(
              tooltip: l.dockerRefresh,
              icon: Icons.refresh_rounded,
              style: GlassIconButtonStyle.plain,
              onPressed: () => ref.invalidate(provider),
            )
          : null,
      content: details == null
          ? Text(l.sessionAgentUnavailable)
          : details.when(
              loading: () => const LinearProgressIndicator(),
              error: (e, _) => Text(
                e is AppException && e.args['rule'] == 'task_not_found' ? l.agentTaskNotFound : errorMessage(l, e),
              ),
              data: (task) => SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(id),
                    const SizedBox(height: 8),
                    Text(agentTaskStatus(l, task), style: GlassTokens.of(context).typography.bodyEmph),
                    const SizedBox(height: 12),
                    Text(l.automationExecutionOutput),
                    if (task['truncated'] == true) Text(l.agentTaskOutputTail),
                    const SizedBox(height: 4),
                    SelectableText(
                      (task['output'] as String?)?.isNotEmpty == true
                          ? task['output'] as String
                          : l.agentTaskEmptyOutput,
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (live)
                          GlassButton(
                            icon: Icons.terminal_rounded,
                            label: l.terminalLocalOpen,
                            onPressed: () => closeDialog(context, AgentTaskAction.open),
                          ),
                        GlassButton(
                          label: l.agentTaskCliAccess,
                          onPressed: () => closeDialog(context, AgentTaskAction.access),
                        ),
                        GlassButton(
                          label: l.agentTaskRevoke,
                          onPressed: () => closeDialog(context, AgentTaskAction.revoke),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
      secondaryActions: [GlassButton(label: l.commonClose, onPressed: () => closeDialog<AgentTaskAction>(context))],
    );
  }
}
