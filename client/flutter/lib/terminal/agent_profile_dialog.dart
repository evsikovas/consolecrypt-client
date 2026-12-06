import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/group.dart';
import 'package:consolecrypt/core/models/host.dart';
import 'package:consolecrypt/core/models/ids.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

const _levels = ['read', 'write', 'execute'];
const _minimum = {
  'host_info': 0,
  'uptime': 0,
  'disk_usage': 0,
  'chrony_status': 0,
  'nginx_status': 0,
  'save_note': 1,
  'install_nginx': 2,
  'start_nginx': 2,
  'install_chrony': 2,
  'start_chrony': 2,
};

String profileOperationLabel(AppLocalizations l, String key) => switch (key) {
  'host_info' => l.cliProfileHostInfo,
  'uptime' => l.cliProfileUptime,
  'disk_usage' => l.cliProfileDisk,
  'chrony_status' => l.cliProfileStatus('chrony'),
  'install_chrony' => l.cliProfileInstall('chrony'),
  'start_chrony' => l.cliProfileStart('chrony'),
  'nginx_status' => l.cliProfileStatus('nginx'),
  'save_note' => l.cliProfileNote,
  'install_nginx' => l.cliProfileInstall('nginx'),
  'start_nginx' => l.cliProfileStart('nginx'),
  _ => key,
};

String _level(AppLocalizations l, int index) => [l.cliProfileRead, l.cliProfileWrite, l.cliProfileExecute][index];

class AgentProfileDialog extends StatefulWidget {
  const AgentProfileDialog({super.key, required this.existing, required this.hosts, required this.groups});
  final Map<String, dynamic> existing;
  final List<Host> hosts;
  final List<Group> groups;
  @override
  State<AgentProfileDialog> createState() => _AgentProfileDialogState();
}

class _AgentProfileDialogState extends State<AgentProfileDialog> {
  final hosts = <String>{};
  final operations = <String>{};
  int level = 0;
  int duration = 15;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final active = widget.existing['profile'] as String?;
    final heading = GlassTokens.of(context).typography.bodyEmph;
    final parents = {for (final group in widget.groups) group.id: group.parentId};
    final candidates = widget.hosts.where((h) => !h.isRdp && h.backend == SshBackend.native).toList();
    Iterable<String> members(ObjectId group) sync* {
      for (final host in candidates) {
        final visited = <ObjectId>{};
        var id = host.groupId;
        while (id != null && visited.add(id)) {
          if (id == group) {
            yield host.id.value;
            break;
          }
          id = parents[id];
        }
      }
    }

    Widget choices(List<Widget> children) => Wrap(spacing: 6, runSpacing: 4, children: children);
    final existing = widget.existing;
    return GlassDialog(
      title: l.cliProfileTitle,
      width: 560,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (active != null) ...[
              Text(
                '${l.cliProfileUntil} ${DateFormat.Hm().format(DateTime.fromMillisecondsSinceEpoch((existing["expires_at"] as int) * 1000))}',
                style: heading,
              ),
              const SizedBox(height: 12),
              Text(l.cliProfileHosts, style: heading),
              for (final row in (existing['hosts'] as List).cast<Map<String, dynamic>>())
                Text('${row["user"]}@${row["name"]}'),
              const SizedBox(height: 12),
              Text(l.cliProfileOps, style: heading),
              for (final key in (existing['operations'] as List).cast<String>()) Text(profileOperationLabel(l, key)),
            ] else ...[
              Text(l.cliProfileHosts, style: heading),
              Text(l.cliProfileHostList),
              if (widget.groups.isNotEmpty)
                DropdownButton<ObjectId>(
                  hint: Text(l.cliProfileGroup),
                  isExpanded: true,
                  items: [
                    for (final group in widget.groups)
                      if (members(group.id).isNotEmpty)
                        DropdownMenuItem(
                          value: group.id,
                          child: Text(group.name, overflow: TextOverflow.ellipsis),
                        ),
                  ],
                  onChanged: (group) {
                    if (group != null) setState(() => hosts.addAll(members(group)));
                  },
                ),
              const SizedBox(height: 6),
              choices([
                for (final host in candidates)
                  FilterChip(
                    label: Text(host.name),
                    tooltip: host.address,
                    selected: hosts.contains(host.id.value),
                    onSelected: (on) => setState(() => on ? hosts.add(host.id.value) : hosts.remove(host.id.value)),
                  ),
              ]),
              const SizedBox(height: 14),
              Text(l.cliProfileScope, style: heading),
              choices([
                for (var i = 0; i < _levels.length; i++)
                  ChoiceChip(
                    label: Text(_level(l, i)),
                    selected: level == i,
                    onSelected: (_) => setState(() {
                      level = i;
                      operations.removeWhere((op) => _minimum[op]! > i);
                    }),
                  ),
              ]),
              const SizedBox(height: 12),
              Text(l.cliProfileOps, style: heading),
              choices([
                for (final entry in _minimum.entries)
                  if (entry.value <= level)
                    FilterChip(
                      label: Text(profileOperationLabel(l, entry.key)),
                      selected: operations.contains(entry.key),
                      onSelected: (on) => setState(() => on ? operations.add(entry.key) : operations.remove(entry.key)),
                    ),
              ]),
              const SizedBox(height: 12),
              Text(l.cliProfileExpiry, style: heading),
              choices([
                for (final minutes in [15, 30, 60])
                  ChoiceChip(
                    label: Text('$minutes ${l.cliProfileMinutes}'),
                    selected: duration == minutes,
                    onSelected: (_) => setState(() => duration = minutes),
                  ),
              ]),
            ],
            const SizedBox(height: 12),
            Text(l.cliProfileAnyLocal),
          ],
        ),
      ),
      secondaryActions: [
        GlassButton(
          label: active == null ? l.commonCancel : l.commonClose,
          onPressed: () => closeDialog<Map<String, Object>>(context),
        ),
      ],
      primaryAction: active != null
          ? GlassButton(
              label: l.cliProfileRevoke,
              onPressed: () => closeDialog(context, <String, Object>{'profile': active}),
            )
          : GlassButton.prominent(
              label: l.cliProfileGrant,
              onPressed: hosts.isEmpty || hosts.length > 32 || operations.isEmpty
                  ? null
                  : () => closeDialog(context, <String, Object>{
                      'hosts': hosts.toList(),
                      'operations': operations.toList(),
                      'minutes': duration,
                      'level': _levels[level],
                    }),
            ),
    );
  }
}
