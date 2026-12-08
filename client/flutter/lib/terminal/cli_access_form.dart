import 'dart:math' as math;

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/group.dart';
import 'package:consolecrypt/core/models/host.dart';
import 'package:consolecrypt/core/models/ids.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

const _levels = ['read', 'write', 'execute', 'limited'];
const _maxHosts = 128;

String cliProfileLevel(AppLocalizations l, String value) => switch (value) {
  'read' => l.cliProfileRead,
  'write' => l.cliProfileWrite,
  'execute' => l.cliProfileExecute,
  'limited' => l.cliAccessLimited,
  _ => value,
};

String cliProfileLevelHint(AppLocalizations l, String value) => switch (value) {
  'write' => l.cliAccessWriteHint,
  'execute' => l.cliAccessExecHint,
  'limited' => l.cliAccessLimitedHint,
  'read' => l.cliAccessReadHint,
  _ => l.commonUnknown,
};

class CliAccessForm extends StatefulWidget {
  const CliAccessForm({super.key, required this.hosts, required this.groups, required this.grant, this.existingHosts});
  final List<Host> hosts;
  final List<Group> groups;
  final ValueChanged<Map<String, Object>>? grant;
  final Set<String>? existingHosts;

  @override
  State<CliAccessForm> createState() => _CliAccessFormState();
}

class _CliAccessFormState extends State<CliAccessForm> {
  final selected = <ObjectId>{};
  String level = 'read';
  int minutes = 15;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final existing = widget.existingHosts;
    final eligible = widget.hosts
        .where((h) => !h.isRdp && h.backend == SshBackend.native && !(existing?.contains(h.id.value) ?? false))
        .toList();
    final selectedHosts = [
      for (final h in eligible)
        if (selected.contains(h.id)) h,
    ];
    final valid = selectedHosts.isNotEmpty && selectedHosts.length + (existing?.length ?? 0) <= _maxHosts;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _HostSearch(
          limit: _maxHosts - (existing?.length ?? 0),
          hosts: eligible,
          groups: widget.groups,
          selected: selectedHosts,
          onChanged: (value) {
            setState(() {
              selected.clear();
              selected.addAll(value);
            });
          },
        ),
        const SizedBox(height: 20),
        DropdownButtonFormField<String>(
          key: const ValueKey('cli-access-level'),
          initialValue: level,
          isExpanded: true,
          decoration: InputDecoration(labelText: l.cliProfileScope),
          items: [
            for (final v in _levels)
              DropdownMenuItem(
                value: v,
                child: Text(cliProfileLevel(l, v), overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: widget.grant == null
              ? null
              : (v) {
                  if (v != null) {
                    setState(() => level = v);
                  }
                },
        ),
        const SizedBox(height: 8),
        Text(cliProfileLevelHint(l, level), style: Theme.of(context).textTheme.bodySmall),
        if (existing == null) ...[
          const SizedBox(height: 20),
          DropdownButtonFormField<int>(
            key: const ValueKey('cli-access-duration'),
            initialValue: minutes,
            isExpanded: true,
            decoration: InputDecoration(labelText: l.cliProfileExpiry),
            items: [
              for (final duration in const [15, 30, 60, 120, 240, 480, 720])
                DropdownMenuItem(
                  value: duration,
                  child: Text(duration < 60 ? l.cliAccessMinutes(duration) : l.cliAccessHours(duration ~/ 60)),
                ),
            ],
            onChanged: widget.grant == null
                ? null
                : (value) {
                    if (value != null) setState(() => minutes = value);
                  },
          ),
          const SizedBox(height: 12),
          Text(l.cliProfileAnyLocal, style: Theme.of(context).textTheme.bodySmall),
        ] else if (selectedHosts.length + existing.length > _maxHosts)
          Text(l.cliAccessLimit),
        const SizedBox(height: 12),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: GlassButton.prominent(
            label: l.cliProfileGrant,
            onPressed: !valid || widget.grant == null
                ? null
                : () => widget.grant!({
                    'hosts': [for (final h in selectedHosts) h.id.value],
                    'level': level,
                    if (existing == null) 'minutes': minutes,
                  }),
          ),
        ),
      ],
    );
  }
}

typedef _Target = ({String name, String detail, bool group, List<Host> members});

class _HostSearch extends StatefulWidget {
  const _HostSearch({
    required this.hosts,
    required this.groups,
    required this.selected,
    required this.onChanged,
    required this.limit,
  });
  final int limit;
  final List<Host> hosts, selected;
  final List<Group> groups;
  final ValueChanged<Set<ObjectId>> onChanged;
  @override
  State<_HostSearch> createState() => _HostSearchState();
}

class _HostSearchState extends State<_HostSearch> {
  final search = TextEditingController();
  final scroll = ScrollController();
  final focus = FocusNode();
  int highlight = 0;
  bool showOptions = false;
  bool overLimit = false;

  @override
  void dispose() {
    focus.dispose();
    search.dispose();
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final ids = widget.selected.map((h) => h.id).toSet();
    final groups = {for (final g in widget.groups) g.id: g};
    final members = <ObjectId, List<Host>>{};
    final targets = <_Target>[];
    for (final h in widget.hosts) {
      if (ids.contains(h.id)) continue;
      final seen = <ObjectId>{};
      var group = h.groupId;
      while (group != null && seen.add(group)) {
        (members[group] ??= []).add(h);
        group = groups[group]?.parentId;
      }
      targets.add((
        name: h.name,
        detail: h.username == null ? h.address : '${h.username}@${h.address}',
        group: false,
        members: [h],
      ));
    }
    for (final group in widget.groups) {
      final hosts = members[group.id];
      if (hosts == null || hosts.isEmpty) continue;
      final names = [group.name];
      final seen = {group.id};
      var parent = groups[group.parentId];
      while (parent != null && seen.add(parent.id)) {
        names.add(parent.name);
        parent = groups[parent.parentId];
      }
      targets.add((
        name: names.reversed.join(' / '),
        detail: l.cliAccessGroupHosts(hosts.length),
        group: true,
        members: hosts,
      ));
    }
    final query = search.text.trim().toLowerCase();
    final hits =
        targets.where((t) => t.name.toLowerCase().contains(query) || t.detail.toLowerCase().contains(query)).toList()
          ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final rowHeight = math.max(44.0, MediaQuery.textScalerOf(context).scale(14) * 2.8);
    final current = hits.isEmpty ? 0 : highlight.clamp(0, hits.length - 1);
    void add(_Target t) {
      final next = {...ids, ...t.members.map((h) => h.id)};
      if (next.length > widget.limit) {
        setState(() => overLimit = true);
        return;
      }
      widget.onChanged(next);
      search.clear();
      setState(() {
        highlight = 0;
        overLimit = false;
        showOptions = false;
      });
      focus.requestFocus();
    }

    void move(int delta) {
      if (hits.isEmpty) return;
      final next = showOptions ? (current + delta).clamp(0, hits.length - 1) : 0;
      setState(() {
        highlight = next;
        showOptions = true;
      });
      if (scroll.hasClients) scroll.jumpTo((next * rowHeight).clamp(0.0, scroll.position.maxScrollExtent));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.arrowDown): () => move(1),
            const SingleActivator(LogicalKeyboardKey.arrowUp): () => move(-1),
            if (showOptions)
              const SingleActivator(LogicalKeyboardKey.escape): () => setState(() => showOptions = false),
          },
          child: TextField(
            key: const ValueKey('cli-access-host-search'),
            controller: search,
            focusNode: focus,
            onTap: () => setState(() => showOptions = true),
            onChanged: (_) => setState(() {
              showOptions = true;
              highlight = 0;
              overLimit = false;
              if (scroll.hasClients) scroll.jumpTo(0);
            }),
            onSubmitted: (_) {
              if (showOptions && hits.isNotEmpty) add(hits[current]);
            },
            decoration: InputDecoration(
              labelText: l.cliProfileHosts,
              hintText: l.cliAccessSearch,
              prefixIcon: const Icon(Icons.search_rounded),
              errorText: overLimit ? l.cliAccessLimit : null,
            ),
          ),
        ),
        if (showOptions && hits.isEmpty)
          Padding(padding: const EdgeInsets.only(top: 8), child: Text(l.cliAccessNoHosts)),
        if (showOptions && hits.isNotEmpty)
          SizedBox(
            height: math.min(hits.length, 4) * rowHeight,
            child: ListView.builder(
              primary: false,
              controller: scroll,
              itemExtent: rowHeight,
              itemCount: hits.length,
              itemBuilder: (context, index) {
                final t = hits[index];
                return Material(
                  color: index == current && focus.hasFocus
                      ? Theme.of(context).colorScheme.surfaceContainerHighest
                      : Colors.transparent,
                  child: InkWell(
                    onTap: () => add(t),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Row(
                        children: [
                          Icon(t.group ? Icons.folder_outlined : Icons.dns_outlined, size: 16),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(t.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                Text(
                                  t.detail,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          const Icon(Icons.add, size: 16),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        if (widget.selected.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(l.cliAccessSelected(widget.selected.length), style: GlassTokens.of(context).typography.bodyEmph),
          const SizedBox(height: 4),
          SizedBox(
            height: math.min(widget.selected.length, 3) * rowHeight,
            child: ListView.builder(
              primary: false,
              itemExtent: rowHeight,
              itemCount: widget.selected.length,
              itemBuilder: (context, i) {
                final h = widget.selected[i];
                return Row(
                  children: [
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(h.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                          Text(
                            h.username == null ? h.address : '${h.username}@${h.address}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                    GlassIconButton(
                      icon: Icons.close_rounded,
                      tooltip: '${l.commonRemove} ${h.name}',
                      style: GlassIconButtonStyle.plain,
                      onPressed: () {
                        widget.onChanged({...ids}..remove(h.id));
                        setState(() => overLimit = false);
                      },
                    ),
                  ],
                );
              },
            ),
          ),
        ] else if (!showOptions) ...[
          const SizedBox(height: 8),
          Text(l.cliProfileHostList, style: Theme.of(context).textTheme.bodySmall),
        ],
      ],
    );
  }
}
