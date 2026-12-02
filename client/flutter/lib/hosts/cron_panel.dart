import 'dart:async';
import 'dart:convert';

import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/bridge/mapping.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/terminal_service.dart';
import 'package:consolecrypt/src/rust/api/ssh.dart' as ssh;
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

typedef CronRequest = Future<Json> Function(TerminalTab tab, Json operation);

final cronRequestProvider = Provider<CronRequest>((ref) {
  return (tab, operation) async {
    final parent = tab.tmuxParent ?? tab;
    final service = ref.read(terminalServiceProvider);
    if (service is! ConnectedSshRuntime) {
      return {'error': 'native'};
    }
    final id = (service as ConnectedSshRuntime).connectedSshRuntimeId(parent.sessionId, parent.host!.id);
    if (id == null) return {'error': 'native'};
    return decodeObject(await guard(() => ssh.terminalCron(terminalId: id, requestJson: jsonEncode(operation))));
  };
});

class CronPanel extends ConsumerStatefulWidget {
  const CronPanel({required this.tab, super.key});
  final TerminalTab tab;
  @override
  ConsumerState<CronPanel> createState() => _CronState();
}

class _CronState extends ConsumerState<CronPanel> {
  final name = TextEditingController(), expression = TextEditingController(), command = TextEditingController();
  final elapsed = Stopwatch();
  late final profile = ref.read(activeProfileProvider)?.id;
  Json? snapshot, selected, forecast, pending;
  Timer? debounce;
  int generation = 0;
  bool system = false, editing = false, busy = false, startEnabled = true;
  String? notice;

  bool get current =>
      mounted &&
      ref.read(appStageProvider) == AppStage.unlocked &&
      ref.read(activeProfileProvider)?.id == profile &&
      identical(ref.read(activeSshTerminalProvider), widget.tab);
  bool get writable => !system && (selected?['supported'] != false);
  Future<Json> request(Json operation) => ref.read(cronRequestProvider)(widget.tab, operation);

  @override
  void initState() {
    super.initState();
    unawaited(load());
  }

  @override
  void dispose() {
    debounce?.cancel();
    name.dispose();
    expression.dispose();
    command.dispose();
    super.dispose();
  }

  String? failure(Json reply) {
    final l = context.l10n;
    if (reply['error'] == null) return null;
    final message = switch (reply['error']) {
      'unavailable' => l.cronUnavailable,
      'native' => l.cronNative,
      'denied' => l.cronDenied,
      'conflict' || 'busy' => l.cronConflict,
      'timeout' => l.cronTimeout,
      'invalid' => l.cronInvalidJob,
      _ => l.cronFailed,
    };
    return [message, if ((reply['detail'] as String? ?? '').isNotEmpty) reply['detail']].join('\n');
  }

  Future<void> load() async {
    debounce?.cancel();
    generation++;
    setState(() {
      busy = true;
      editing = false;
      pending = null;
      notice = null;
      snapshot = null;
    });
    try {
      final reply = await request({'action': system ? 'system' : 'list'});
      if (!current) return;
      setState(() {
        notice = failure(reply);
        if (notice == null) snapshot = reply;
        elapsed
          ..reset()
          ..start();
      });
    } catch (error) {
      if (current) setState(() => notice = errorMessage(context.l10n, error));
    } finally {
      if (current) setState(() => busy = false);
    }
  }

  void open(Json? job) {
    name.text = job?['name'] as String? ?? '';
    expression.text = job?['expression'] as String? ?? '0 9 * * *';
    command.text = job?['command'] as String? ?? '';
    setState(() {
      selected = job;
      startEnabled = job?['enabled'] != false;
      editing = true;
      notice = null;
      pending = null;
    });
    preview();
  }

  void preview() {
    final expected = ++generation;
    debounce?.cancel();
    setState(() => forecast = null);
    if (!editing || selected?['supported'] == false) return;
    debounce = Timer(const Duration(milliseconds: 180), () async {
      if (!current || expected != generation) return;
      try {
        final reply = await request({
          'action': 'preview',
          'expression': expression.text,
          'zone': selected?['zone'] ?? snapshot!['append_zone'],
          'after': (snapshot!['now'] as int) + elapsed.elapsed.inSeconds,
        });
        if (current && expected == generation) {
          setState(() {
            forecast = reply;
            notice = failure(reply);
          });
        }
      } catch (error) {
        if (current && expected == generation) setState(() => notice = errorMessage(context.l10n, error));
      }
    });
  }

  void review(String kind) {
    setState(() {
      pending = {
        'kind': kind,
        if (selected != null) 'line': selected!['line'],
        if (kind == 'save') ...{
          'name': name.text,
          'expression': expression.text,
          'command': command.text,
          if (selected == null) 'enabled': startEnabled,
        },
      };
      notice = null;
    });
  }

  Future<void> apply() async {
    if (!current || busy || pending == null) return;
    final change = pending!;
    final run = change['kind'] == 'run';
    setState(() => busy = true);
    try {
      final reply = await request({
        'action': run ? 'run' : 'apply',
        'revision': snapshot!['revision'],
        if (run) 'line': change['line'] else 'change': change,
      });
      if (!current) return;
      final error = failure(reply);
      if (error != null) {
        setState(() {
          notice = error;
          pending = null;
        });
        return;
      }
      if (run) {
        setState(() {
          pending = null;
          notice = [
            '${context.l10n.cronExit} · ${reply['exit'] ?? reply['signal'] ?? '—'}',
            for (final k in ['stdout', 'stderr'])
              if ((reply[k] as String? ?? '').isNotEmpty) reply[k],
          ].join('\n');
        });
      } else {
        await load();
      }
    } catch (error) {
      if (current) {
        setState(() {
          pending = null;
          notice = errorMessage(context.l10n, error);
        });
      }
    } finally {
      if (current) setState(() => busy = false);
    }
  }

  String description(Json job) => [
    if (job['enabled'] == false) context.l10n.cronPaused,
    if ((job['name'] as String? ?? '').isNotEmpty) job['name'],
    "${job['expression']}   ${job['command']}",
  ].join('\n');

  String actionLabel(String kind) {
    final l = context.l10n;
    return switch (kind) {
      'delete' => l.commonDelete,
      'toggle' => selected?['enabled'] == true ? l.cronPause : l.cronResume,
      'run' => l.cronRun,
      _ => l.commonSave,
    };
  }

  Widget reviewPane() {
    final l = context.l10n;
    final kind = pending!['kind'] as String;
    final old = selected;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        Text(kind == 'run' ? l.cronConfirmRun : actionLabel(kind), style: GlassTokens.of(context).typography.title3),
        if (old != null) ...[if (kind == 'save') Text(l.cronBefore), SelectableText(description(old))],
        if (kind == 'save') ...[Text(l.cronAfter), SelectableText(description(pending!))],
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            GlassButton(label: l.commonCancel, onPressed: busy ? null : () => setState(() => pending = null)),
            GlassButton.prominent(
              key: const ValueKey('cron-confirm'),
              label: actionLabel(kind),
              onPressed: busy ? null : apply,
            ),
          ],
        ),
      ],
    );
  }

  Widget editor() {
    final l = context.l10n;
    final job = selected;
    final zone = job?['zone'] ?? snapshot?['append_zone'];
    final clock = RegExp(r'^(\d{1,2}) (\d{1,2}) \* \* (\*|1)$').firstMatch(expression.text);
    final minute = int.tryParse(clock?.group(1) ?? '') ?? -1, hour = int.tryParse(clock?.group(2) ?? '') ?? -1;
    final time = hour >= 0 && hour < 24 && minute >= 0 && minute < 60 ? TimeOfDay(hour: hour, minute: minute) : null;
    final preset = clock == null
        ? expression.text
        : clock.group(3) == '*'
        ? '0 9 * * *'
        : '0 9 * * 1';
    final presets = {
      '*/5 * * * *': l.cronMinutes,
      '0 * * * *': l.cronHourly,
      '0 9 * * *': l.cronDaily,
      '0 9 * * 1': l.cronWeekly,
      '@reboot': l.cronReboot,
      '': l.cronCustom,
    };
    final valid = forecast?['valid'] == true;
    final times = (forecast?['times'] as List?)?.cast<String>();
    final t = GlassTokens.of(context);
    final source = job?['source'] as String?;
    final title = job == null
        ? l.cronNew
        : (job['name'] as String? ?? '').isEmpty
        ? l.notesTask
        : job['name'] as String;
    Widget fact(IconData icon, String label, String value) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Tooltip(
          message: label,
          child: Icon(icon, size: 16, color: t.secondaryLabel),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Semantics(
            label: label,
            child: SelectableText(value, style: t.typography.callout),
          ),
        ),
      ],
    );
    Widget code(String value) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(8),
      ),
      child: SelectableText(value, style: t.typography.mono),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Text(title, style: t.typography.title3),
        if (!writable)
          Row(
            children: [
              Icon(Icons.lock_outline, size: 14, color: t.secondaryLabel),
              const SizedBox(width: 6),
              Flexible(
                child: Text(l.cronReadOnly, style: t.typography.caption.copyWith(color: t.secondaryLabel)),
              ),
            ],
          ),
        fact(Icons.person_outline, l.dbUsername, (job?['user'] ?? snapshot!['user']) as String),
        if (zone is String && zone.isNotEmpty) fact(Icons.public_outlined, l.automationServiceZone, zone),
        if (source != null && source.isNotEmpty) fact(Icons.description_outlined, l.dockerMountSource, source),
        const Divider(height: 16),
        if (writable) ...[
          Text(l.commonName, style: t.typography.bodyEmph),
          GlassField(controller: name, semanticLabel: l.commonName),
          const SizedBox(height: 4),
        ],
        Text(l.cronExpression, style: t.typography.bodyEmph),
        if (writable)
          GlassSelect<String>(
            value: presets.containsKey(preset) ? preset : '',
            items: [for (final e in presets.entries) GlassSelectItem(value: e.key, label: e.value)],
            onChanged: (v) {
              if (v.isNotEmpty) {
                expression.text = v;
                preview();
              }
            },
          ),
        if (writable && time != null)
          GlassButton.plain(
            icon: Icons.access_time,
            label: time.format(context),
            onPressed: () async {
              final picked = await showTimePicker(context: context, initialTime: time);
              if (!current || picked == null || !editing) return;
              expression.text = '${picked.minute} ${picked.hour} * * ${clock!.group(3)}';
              preview();
            },
          ),
        if (writable)
          GlassField(
            controller: expression,
            mono: true,
            semanticLabel: l.cronExpression,
            onChanged: (_) => preview(),
            errorText: forecast?['valid'] == false ? l.cronInvalid : null,
          )
        else ...[
          code(expression.text),
          if (forecast?['valid'] == false) Text(l.cronInvalid, style: TextStyle(color: t.palette.danger)),
        ],
        const SizedBox(height: 4),
        Text(l.dockerCommand, style: t.typography.bodyEmph),
        if (writable)
          GlassField(
            fieldKey: const ValueKey('cron-command'),
            controller: command,
            mono: true,
            semanticLabel: l.dockerCommand,
            onChanged: (_) => setState(() {}),
          )
        else
          code(command.text),
        if (job == null)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(l.cronStartEnabled),
            value: startEnabled,
            onChanged: (value) => setState(() => startEnabled = value ?? true),
          ),
        if (valid) ...[
          const Divider(height: 16),
          Text(l.cronNext, style: t.typography.bodyEmph),
          if (forecast?['reboot'] == true)
            Text(l.cronReboot)
          else if (forecast?['unknown_zone'] == true)
            Text(l.cronZoneUnknown)
          else if (times == null || times.isEmpty)
            Text(l.cronNoDate)
          else
            for (final next in times)
              Row(
                children: [
                  Icon(Icons.schedule_outlined, size: 16, color: t.secondaryLabel),
                  const SizedBox(width: 8),
                  Expanded(child: SelectableText(next, style: t.typography.mono)),
                ],
              ),
        ],
        if (writable)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              GlassButton.prominent(
                key: const ValueKey('cron-save'),
                label: l.cronReview,
                onPressed: valid && command.text.trim().isNotEmpty ? () => review('save') : null,
              ),
              if (job != null) ...[
                GlassButton(label: actionLabel('toggle'), onPressed: () => review('toggle')),
                GlassButton(label: l.cronRun, onPressed: () => review('run')),
                GlassButton(label: l.commonDelete, onPressed: () => review('delete')),
              ],
            ],
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    if (ref.watch(activeProfileProvider)?.id != profile || ref.watch(appStageProvider) != AppStage.unlocked) {
      return const SizedBox.shrink();
    }
    final list = (snapshot?['jobs'] as List? ?? const []).cast<Json>();
    final t = GlassTokens.of(context);
    return Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Row(
              spacing: 8,
              children: [
                if (editing)
                  GlassIconButton(
                    icon: Icons.arrow_back_rounded,
                    tooltip: l.commonBack,
                    onPressed: busy
                        ? null
                        : () {
                            debounce?.cancel();
                            generation++;
                            setState(() {
                              editing = false;
                              pending = null;
                              notice = null;
                            });
                          },
                  ),
                Expanded(
                  child: Text(
                    widget.tab.host!.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.typography.bodyEmph,
                  ),
                ),
                GlassIconButton(icon: Icons.refresh_rounded, tooltip: l.devicesRefresh, onPressed: busy ? null : load),
              ],
            ),
            if (!editing)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  GlassSelect<bool>(
                    value: system,
                    items: [
                      GlassSelectItem(value: false, label: l.cronUser),
                      GlassSelectItem(value: true, label: l.cronSystem),
                    ],
                    onChanged: busy
                        ? null
                        : (v) {
                            if (system != v) {
                              system = v;
                              unawaited(load());
                            }
                          },
                  ),
                  if (!system && snapshot != null)
                    GlassButton.prominent(
                      key: const ValueKey('cron-new'),
                      icon: Icons.add,
                      label: l.cronNew,
                      onPressed: busy ? null : () => open(null),
                    ),
                ],
              ),
            if (busy) const LinearProgressIndicator(),
            if (!editing && snapshot != null)
              Text(
                [snapshot!['user'], snapshot!['zone_label'], if (system) l.cronReadOnly].join(' · '),
                style: t.typography.caption,
              ),
            Expanded(
              child: editing
                  ? ListView(
                      children: [
                        if (notice != null) SelectableText(notice!),
                        if (pending != null) reviewPane() else editor(),
                      ],
                    )
                  : ListView.builder(
                      itemCount: list.length + 1,
                      itemBuilder: (context, index) {
                        if (index == 0) {
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (notice != null) SelectableText(notice!),
                              if (snapshot?['unparsed'] != null && snapshot!['unparsed'] != 0) Text(l.cronUnparsed),
                              if ((snapshot?['denied'] as List? ?? []).isNotEmpty)
                                Text('${l.cronDenied}\n${(snapshot!['denied'] as List).join('\n')}'),
                              if (snapshot != null && list.isEmpty) Text(l.cronEmpty),
                            ],
                          );
                        }
                        final job = list[index - 1], enabled = list[index - 1]['enabled'] == true;
                        final name = job['name'] as String;
                        return ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          onTap: () => open(job),
                          leading: Icon(
                            enabled ? Icons.schedule_outlined : Icons.pause_circle_outline_rounded,
                            size: 18,
                            color: enabled ? t.palette.success : t.secondaryLabel,
                          ),
                          title: Text(
                            name.isEmpty ? job['command'] as String : name,
                            style: t.typography.callout,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            [job['expression'], if (!enabled) l.cronPaused, if (system) job['source']].join(' · '),
                            style: t.typography.caption.copyWith(color: t.secondaryLabel),
                          ),
                          trailing: const Icon(Icons.chevron_right_rounded, size: 16),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
