import 'dart:async';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/services/session_agent_service.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/terminal/agent_task_details.dart';
import 'package:consolecrypt/terminal/agent_task_dialog.dart';
import 'package:consolecrypt/terminal/cli_access_form.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:material_ui/material_ui.dart';

const _workspace = SessionAgentService.workspace;

final _profile = FutureProvider.autoDispose<Map<String, dynamic>>((ref) async {
  final owner = ref.watch(activeProfileProvider.select((p) => p?.id));
  final vault = ref.watch(vaultStatusProvider.select((s) => s.value?.isUnlocked == true ? s.value?.vaultId : null));
  final backend = ref.watch(terminalServiceProvider);
  if (owner == null || vault == null || backend is! SessionAgentService) return {};
  final data = await (backend as SessionAgentService)
      .sessionAgentAction(_workspace, 'profile_info')
      .timeout(const Duration(seconds: 10));
  if (!ref.mounted) return {};
  if (data['expires_at'] case final int timestamp) {
    final remaining = DateTime.fromMillisecondsSinceEpoch(timestamp * 1000).difference(DateTime.now());
    if (remaining <= Duration.zero) return {};
    const poll = Duration(seconds: 5);
    final canReviewPlans =
        data['level'] == 'execute' ||
        (data['hosts'] as List? ?? []).whereType<Map<String, dynamic>>().any((host) => host['level'] == 'execute');
    final timer = Timer(canReviewPlans && remaining > poll ? poll : remaining, ref.invalidateSelf);
    ref.onDispose(timer.cancel);
  }
  return data;
}, retry: (_, _) => null);

class CliAccessPanel extends ConsumerStatefulWidget {
  const CliAccessPanel({super.key});
  @override
  ConsumerState<CliAccessPanel> createState() => _CliAccessPanelState();
}

class _CliAccessPanelState extends ConsumerState<CliAccessPanel> {
  bool busy = false;
  Object? failure;
  final results = <(String, String, String), Map<String, dynamic>>{};
  String filter = '';
  String? extendingProfile;
  late final AppLifecycleListener lifecycle;
  @override
  void initState() {
    super.initState();
    lifecycle = AppLifecycleListener(
      onResume: () {
        if (mounted && !busy && !ref.read(_profile).isLoading) ref.invalidate(_profile);
      },
    );
  }

  @override
  void dispose() {
    lifecycle.dispose();
    super.dispose();
  }

  Future<void> run(Future<void> Function(SessionAgentService) action) async {
    final backend = ref.read(terminalServiceProvider);
    if (busy || backend is! SessionAgentService || !ref.read(vaultServiceProvider).currentStatus.isUnlocked) return;
    setState(() {
      busy = true;
      failure = null;
    });
    try {
      await action(backend as SessionAgentService);
    } catch (e) {
      if (mounted) setState(() => failure = e);
    } finally {
      if (mounted) {
        ref.invalidate(_profile);
        setState(() => busy = false);
      }
    }
  }

  String error(Object error) {
    final l = context.l10n;
    if (error is AppException) {
      switch (error.args['rule']) {
        case 'profile_host_key_unknown':
          return l.cliAccessVerifyKey;
        case 'agent_offline_for_user':
          return l.cliAccessAgentOffline;
        case 'agent_not_installed_for_user':
          return l.cliAccessAgentMissing;
        case 'profile_host_unavailable':
        case 'profile_agent_unavailable':
          return l.cliAccessHostOffline;
        case 'python_required':
          return l.sessionAgentPython;
        case 'profile_private_ssh':
          return l.cliProfilePrivate;
        case 'profile_host_changed':
          return l.cliProfileChanged;
        case 'profile_scope_too_large':
          return l.cliAccessLimit;
        case 'profile_expired':
        case 'profile_already_active':
        case 'profile_unavailable':
          return l.cliProfileUnavailable;
      }
    }
    return errorMessage(l, error);
  }

  Future<void> authorizeTask(Map<String, dynamic> host, String profile) async {
    final owner = ref.read(activeProfileProvider)?.id;
    final draft = await showAppDialog<AgentTaskApproval>(
      context,
      secure: true,
      builder: (_) => AgentTaskDialog(host: _address(host)),
    );
    if (draft == null ||
        !mounted ||
        ref.read(activeProfileProvider)?.id != owner ||
        ref.read(_profile).value?['profile'] != profile) {
      return;
    }
    await run((service) async {
      await service.sessionAgentAction(_workspace, 'task_prepare', {
        'profile': profile,
        'host': host['id'] as String,
        'argv': draft.argv,
        'cwd': draft.cwd,
        'output': draft.output,
      });
    });
  }

  String _address(Map<String, dynamic> host) {
    final name = host['name'] as String;
    final address = host['address'] as String? ?? name;
    return '${host['user']}@$address${host['port'] != null && host['port'] != 22 ? ":${host['port']}" : ""}';
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final provider = ref.watch(_profile);
    if (ref.watch(terminalServiceProvider) is! SessionAgentService) return Center(child: Text(l.cliProfileUnavailable));
    final owner = ref.watch(activeProfileProvider.select((p) => p?.id));
    final unlocked = ref.watch(vaultStatusProvider).value?.isUnlocked == true;
    if (owner == null || !unlocked) return const SizedBox.shrink();
    final hosts = ref.watch(hostsProvider);
    final groups = ref.watch(groupsProvider);
    void refresh() {
      setState(() => failure = null);
      ref.invalidate(_profile);
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            Expanded(child: Text(l.cliProfileTitle, style: GlassTokens.of(context).typography.bodyEmph)),
            GlassIconButton(
              icon: Icons.refresh_rounded,
              tooltip: l.dockerRefresh,
              style: GlassIconButtonStyle.plain,
              onPressed: busy || provider.isLoading ? null : refresh,
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (busy) const LinearProgressIndicator(),
        if (failure != null)
          Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: SelectableText(error(failure!))),
        ...provider.when(
          skipLoadingOnRefresh: provider.hasValue && !provider.hasError,
          loading: () => [const LinearProgressIndicator()],
          error: (e, _) => [
            Text(e is TimeoutException ? l.cliAccessReadTimeout : error(e)),
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: GlassButton(label: l.commonRetry, onPressed: busy ? null : refresh),
            ),
          ],
          data: (data) {
            final profile = data['profile'] as String?;
            if (profile == null) {
              if (hosts.hasError || groups.hasError) {
                return [
                  Text(error(hosts.error ?? groups.error!)),
                  GlassButton(
                    label: l.commonRetry,
                    onPressed: () {
                      ref.invalidate(hostsProvider);
                      ref.invalidate(groupsProvider);
                    },
                  ),
                ];
              }
              if (hosts.value == null || groups.value == null) return [const LinearProgressIndicator()];
              return [
                CliAccessForm(
                  key: ValueKey(owner),
                  hosts: hosts.value!,
                  groups: groups.value!,
                  grant: busy
                      ? null
                      : (fields) => run((service) async {
                          await service.sessionAgentAction(_workspace, 'profile_create', fields);
                          results.clear();
                          filter = '';
                        }),
                ),
              ];
            }
            final entries = (data['hosts'] as List? ?? []).whereType<Map<String, dynamic>>().toList();
            final level = data['level'] as String;
            final end = DateTime.fromMillisecondsSinceEpoch((data['expires_at'] as int) * 1000);
            final expirationFormat = DateUtils.isSameDay(end, DateTime.now())
                ? DateFormat.Hm(l.localeName)
                : DateFormat.yMMMd(l.localeName).add_Hm();
            final plans = (data['deployment_plans'] as List? ?? []).whereType<Map<String, dynamic>>();
            final batches = <String, List<Map<String, dynamic>>>{};
            for (final plan in plans) {
              if (plan['batch'] case final String batch) {
                batches.putIfAbsent(batch, () => []).add(plan);
              }
            }
            final approvals = (data['approved_tasks'] as List? ?? []).whereType<Map<String, dynamic>>();
            final visible = entries
                .where((h) => ('${h['name']} ${_address(h)}').toLowerCase().contains(filter.trim().toLowerCase()))
                .toList();
            return [
              Text('${l.cliProfileUntil} ${expirationFormat.format(end)}'),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  GlassButton(
                    label: extendingProfile == profile ? l.commonCancel : l.hostsAddHost,
                    icon: extendingProfile == profile ? Icons.close_rounded : Icons.add_rounded,
                    onPressed: busy || entries.length >= 128
                        ? null
                        : () => setState(() => extendingProfile = extendingProfile == profile ? null : profile),
                  ),
                  GlassButton(
                    label: l.cliProfileRevoke,
                    onPressed: busy
                        ? null
                        : () => run((service) async {
                            await service.sessionAgentAction(_workspace, 'profile_revoke', {'profile': profile});
                            results.clear();
                            filter = '';
                          }),
                  ),
                ],
              ),
              if (extendingProfile == profile) ...[
                const SizedBox(height: 12),
                if (hosts.hasError || groups.hasError)
                  Text(error(hosts.error ?? groups.error!))
                else if (hosts.value == null || groups.value == null)
                  const LinearProgressIndicator()
                else
                  CliAccessForm(
                    key: ValueKey((owner, profile)),
                    hosts: hosts.value!,
                    groups: groups.value!,
                    existingHosts: entries.map((h) => h['id'] as String).toSet(),
                    grant: busy
                        ? null
                        : (fields) => run((service) async {
                            await service.sessionAgentAction(_workspace, 'profile_add_hosts', {
                              ...fields,
                              'profile': profile,
                            });
                            if (mounted) setState(() => extendingProfile = null);
                          }),
                  ),
              ],
              const Divider(height: 24),
              for (final plan in plans.where((plan) => plan['batch'] == null))
                _DeploymentReview(
                  plan: plan,
                  host: entries.where((h) => h['id'] == plan['host']).firstOrNull,
                  result: results[(profile, plan['host'] as String, plan['run'] as String)],
                  onAction: busy
                      ? null
                      : (action) => run((service) async {
                          final host = plan['host'] as String;
                          final runId = plan['run'] as String;
                          final response = await service.sessionAgentAction(_workspace, action.wire, {
                            'profile': profile,
                            'host': host,
                            'run': runId,
                          });
                          if (response['error'] case final String rule) {
                            throw AppException(AppErrorCode.validation, 'session_agent_action', args: {'rule': rule});
                          }
                          if (action == _DeploymentAction.result && mounted) {
                            setState(
                              () => results[(profile, host, runId)] = {
                                'state': response['state'],
                                'exit_code': response['exit_code'],
                              },
                            );
                          }
                        }),
                ),
              for (final entry in batches.entries)
                _BatchReview(
                  profile: profile,
                  batch: entry.key,
                  plans: entry.value,
                  hosts: entries,
                  results: results,
                  onAction: busy
                      ? null
                      : (action) => run((service) async {
                          final response = await service.sessionAgentAction(_workspace, action.wire, {
                            'profile': profile,
                            'batch': entry.key,
                          });
                          if (response['error'] case final String rule) {
                            throw AppException(AppErrorCode.validation, 'session_agent_action', args: {'rule': rule});
                          }
                          if (action == _BatchAction.result && mounted) {
                            for (final row in (response['results'] as List? ?? []).whereType<Map<String, dynamic>>()) {
                              final host = row['host'] as String?;
                              final runId = row['run'] as String?;
                              if (host == null || runId == null) continue;
                              setState(
                                () => results[(profile, host, runId)] = {
                                  'state': row['state'],
                                  'exit_code': row['exit_code'],
                                },
                              );
                            }
                          }
                        }),
                ),
              Text(l.cliAccessSelected(entries.length), style: GlassTokens.of(context).typography.bodyEmph),
              if (entries.length > 5) ...[
                const SizedBox(height: 8),
                TextField(
                  key: ValueKey(profile),
                  onChanged: (v) => setState(() => filter = v),
                  decoration: InputDecoration(labelText: l.commonSearch, prefixIcon: const Icon(Icons.search_rounded)),
                ),
              ],
              const SizedBox(height: 8),
              if (visible.isEmpty) Text(l.cliAccessNoHosts),
              for (final h in visible)
                Padding(
                  key: ValueKey('cli-granted-host-${h['id']}'),
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text(h['name'] as String, style: GlassTokens.of(context).typography.bodyEmph),
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Tooltip(
                              message: cliProfileLevelHint(l, h['level'] as String? ?? level),
                              child: Text(
                                cliProfileLevel(
                                  l,
                                  h['level'] as String? ?? (level == 'mixed' ? l.commonUnknown : level),
                                ),
                                textAlign: TextAlign.end,
                              ),
                            ),
                          ),
                        ],
                      ),
                      SelectableText(_address(h), style: Theme.of(context).textTheme.bodySmall),
                      if ((h['level'] ?? level) == 'limited') ...[
                        const SizedBox(height: 4),
                        GlassButton(
                          icon: Icons.play_arrow_rounded,
                          label: l.agentTaskNew,
                          onPressed: busy ? null : () => authorizeTask(h, profile),
                        ),
                        for (final task in approvals.where((t) => t['host'] == h['id']))
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      task['program'] as String? ?? l.cliAccessApproved,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    SelectableText(task['id'] as String, style: Theme.of(context).textTheme.bodySmall),
                                  ],
                                ),
                              ),
                              GlassIconButton(
                                icon: Icons.copy_outlined,
                                tooltip: l.commonCopy,
                                style: GlassIconButtonStyle.plain,
                                onPressed: () => copyPlainWithNotice(context, ref, task['id'] as String),
                              ),
                              if (task['session'] case final String session)
                                GlassIconButton(
                                  icon: Icons.block_outlined,
                                  tooltip: l.agentTaskRevoke,
                                  style: GlassIconButtonStyle.plain,
                                  onPressed: busy
                                      ? null
                                      : () => run((service) async {
                                          await service.sessionAgentAction(_workspace, 'task_revoke', {
                                            'profile': profile,
                                            'host': h['id'] as String,
                                            'session': session,
                                          });
                                        }),
                                ),
                            ],
                          ),
                      ],
                    ],
                  ),
                ),
            ];
          },
        ),
      ],
    );
  }
}

enum _DeploymentAction {
  approve('profile_approve_deploy'),
  decline('profile_deny_deploy'),
  result('profile_deploy_result');

  const _DeploymentAction(this.wire);
  final String wire;
}

enum _BatchAction {
  approve('profile_approve_batch'),
  decline('profile_deny_batch'),
  result('profile_batch_result');

  const _BatchAction(this.wire);
  final String wire;
}

class _BatchReview extends StatelessWidget {
  const _BatchReview({
    required this.profile,
    required this.batch,
    required this.plans,
    required this.hosts,
    required this.results,
    required this.onAction,
  });
  final String profile, batch;
  final List<Map<String, dynamic>> plans, hosts;
  final Map<(String, String, String), Map<String, dynamic>> results;
  final ValueChanged<_BatchAction>? onAction;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final first = plans.first;
    final operation = first['operation'];
    final action = first['container_action'] ?? first['maintenance_action'];
    final title = switch (operation) {
      'write_file' => l.cliBatchWriteFile,
      'run_script' => l.cliBatchRunScript,
      'restart_service' => l.cliBatchRestartService,
      _ => switch (action) {
        'remove_image' => l.cliDockerRemoveImage,
        'rotate_logs' => l.cliRotateLogs,
        'stop' => l.cliDockerStop,
        'remove' => l.cliDockerRemove,
        'stop_remove' => l.cliDockerStopRemove,
        'rebind' => l.cliDockerRebind,
        _ => l.cliDeployTitle,
      },
    };
    final review = plans.any((plan) => plan['state'] == 'pending' || plan['state'] == 'approved');
    final pending = plans.any((plan) => plan['state'] == 'pending');
    final started = plans.any((plan) => plan['state'] == 'started');
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: GlassSurface(
        shadows: false,
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('${l.cliBatchTitle} · $title', style: GlassTokens.of(context).typography.bodyEmph),
            Text(l.cliAccessSelected(plans.length), style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 8),
            if (first['name'] case final String name) SelectableText(name),
            if (first['image'] case final String image) SelectableText(image),
            if (first['target'] case final String target) SelectableText(target),
            if (first['path'] case final String path) SelectableText(path),
            if (first['sha256'] case final String digest) SelectableText(digest),
            if (first['content'] case final String content)
              ExpansionTile(title: Text(l.cliBatchFileContent), children: [SelectableText(content)]),
            const Divider(height: 20),
            for (final plan in plans) ...[
              Builder(
                builder: (_) {
                  final host = hosts.where((row) => row['id'] == plan['host']).firstOrNull;
                  final result = results[(profile, plan['host'] as String, plan['run'] as String)];
                  final state = result == null ? plan['state'] as String? ?? 'unknown' : agentTaskStatus(l, result);
                  return SelectableText(
                    '${host?['name'] ?? plan['host']} · $state',
                  ); // l10n-ignore: runtime host names and IDs
                },
              ),
            ],
            if (started) ...[
              const SizedBox(height: 8),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: GlassButton(
                  label: l.cliBatchResults,
                  onPressed: onAction == null ? null : () => onAction!(_BatchAction.result),
                ),
              ),
            ],
            if (review) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  GlassButton.prominent(
                    label: l.cliBatchApprove,
                    onPressed: onAction == null ? null : () => onAction!(_BatchAction.approve),
                  ),
                  if (pending)
                    GlassButton(
                      label: l.cliDeployDeny,
                      onPressed: onAction == null ? null : () => onAction!(_BatchAction.decline),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DeploymentReview extends StatelessWidget {
  const _DeploymentReview({required this.plan, required this.host, required this.onAction, required this.result});
  final Map<String, dynamic> plan;
  final Map<String, dynamic>? host;
  final ValueChanged<_DeploymentAction>? onAction;
  final Map<String, dynamic>? result;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final pending = plan['state'] == 'pending';
    final approved = plan['state'] == 'approved';
    final action = plan['container_action'] ?? plan['maintenance_action'];
    final title = switch (action) {
      'remove_image' => l.cliDockerRemoveImage,
      'rotate_logs' => l.cliRotateLogs,
      'stop' => l.cliDockerStop,
      'remove' => l.cliDockerRemove,
      'stop_remove' => l.cliDockerStopRemove,
      'rebind' => l.cliDockerRebind,
      _ => l.cliDeployTitle,
    };
    final bind = plan['bind_address'] as String? ?? '127.0.0.1';
    final address = bind.contains(':') ? '[$bind]' : bind;
    final state = switch (plan['state']) {
      'pending' => l.cliDeployReview,
      'approved' => l.cliDeployApproved,
      'started' => action == null ? l.cliDeployStarted : l.cliDockerSubmitted,
      'denied' => l.cliDeployDenied,
      _ => l.automationStateUnknown,
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: GlassSurface(
        shadows: false,
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(title, style: GlassTokens.of(context).typography.bodyEmph),
            Text(result != null ? agentTaskStatus(l, result!) : state, style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 8),
            if (host != null)
              SelectableText("${host!['name']} · ${host!['user']}@${host!['address']}:${host!['port']}"),
            const SizedBox(height: 8),
            if (plan['name'] case final String name) ...[
              Text(l.commonName, style: Theme.of(context).textTheme.labelSmall),
              SelectableText(name, textDirection: TextDirection.ltr),
              const SizedBox(height: 8),
            ],
            if ((plan['image'] ?? plan['container_id'] ?? plan['image_id']) case final String identity) ...[
              Text(
                plan['container_id'] == null ? l.dockerImage : l.cliDockerId,
                style: Theme.of(context).textTheme.labelSmall,
              ),
              SelectableText(identity, textDirection: TextDirection.ltr),
            ],
            if (action == 'rotate_logs') Text(l.cliRotatePolicy),
            const SizedBox(height: 8),
            if (plan['host_port'] != null && plan['container_port'] != null) ...[
              Text(l.cliDeployPorts, style: Theme.of(context).textTheme.labelSmall),
              SelectableText(
                // l10n-ignore: runtime network endpoints
                "$address:${plan['host_port']} → ${plan['container_port']}/tcp",
                textDirection: TextDirection.ltr,
              ),
            ] else if (action == null)
              Text(l.cliDeployNoPorts),
            if (action == 'rebind') Text(l.cliDockerBackup),
            if (action == 'stop_remove' || action == 'remove') Text(l.cliDockerKeepVolumes),
            if (plan['state'] == 'started') ...[
              const SizedBox(height: 8),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: GlassButton(
                  label: l.cliDeployGetResult,
                  onPressed: onAction == null ? null : () => onAction!(_DeploymentAction.result),
                ),
              ),
            ],
            if (pending || approved) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  GlassButton.prominent(
                    label: approved ? l.commonRetry : (action == null ? l.cliDeployApprove : title),
                    onPressed: onAction == null || host == null ? null : () => onAction!(_DeploymentAction.approve),
                  ),
                  if (pending)
                    GlassButton(
                      label: l.cliDeployDeny,
                      onPressed: onAction == null ? null : () => onAction!(_DeploymentAction.decline),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
