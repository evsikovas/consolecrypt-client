part of 'queues_screen.dart';

class _RabbitTopology extends ConsumerStatefulWidget {
  const _RabbitTopology({required this.sessionId, required this.api, required this.onChanged});
  final String sessionId;
  final QueueBridge api;
  final VoidCallback onChanged;

  @override
  ConsumerState<_RabbitTopology> createState() => _RabbitTopologyState();
}

class _RabbitTopologyState extends ConsumerState<_RabbitTopology> {
  String resource = 'queues';
  int page = 1;
  bool pending = false;
  late Future<_Row> result = _read();

  Future<_Row> _read() async {
    final rows = await widget.api.inspect(widget.sessionId, {'op': 'rabbit_list', 'resource': resource, 'page': page});
    return rows.single;
  }

  void _reload({String? section, int? number}) => setState(() {
    resource = section ?? resource;
    page = section != null ? 1 : number ?? page;
    result = _read();
  });

  String get singular => switch (resource) {
    'queues' => 'queue',
    'exchanges' => 'exchange',
    _ => 'binding',
  };

  Future<void> _act(String op, [_Row? row]) async {
    if (pending) return;
    final l = context.l10n;
    _Row? request;
    final mutation = ref.read(rabbitManagementProvider);
    setState(() => pending = true);
    try {
      if (op.startsWith('delete_') || op == 'purge_queue') {
        if (row == null) return;
        final name = row['name'] ?? '${row['source']} → ${row['destination']}';
        final label = op == 'purge_queue' ? l.rabbitTopoPurge : l.commonDelete;
        final yes = await showAppDialog<bool>(
          context,
          builder: (ctx) => GlassDialog(
            title: label,
            content: Text(
              '${row['vhost']}  ·  $name\n${op == 'purge_queue' ? l.rabbitTopoPurgeWarning : l.rabbitTopoDeleteWarning}',
            ),
            secondaryActions: [GlassButton(label: l.commonCancel, onPressed: () => closeDialog(ctx, false))],
            primaryAction: GlassButton.destructive(label: label, onPressed: () => closeDialog(ctx, true)),
          ),
        );
        if (!mounted || yes != true) return;
        request = {
          'op': op,
          'vhost': row['vhost'],
          if (resource != 'bindings')
            'name': row['name']
          else ...{
            for (final k in ['source', 'destination', 'destination_type', 'properties_key']) k: row[k],
          },
        };
      } else {
        request = await showAppDialog<_Row>(
          context,
          secure: true,
          builder: (_) => _RabbitTopologyForm(op: op, resource: resource, row: row),
        );
      }
      if (!mounted || request == null) return;
      final response = await mutation.mutate(widget.sessionId, request);
      if (!mounted) return;
      if (op == 'publish') {
        showSnack(
          context,
          response['routed'] == true ? l.rabbitTopoRouted : l.rabbitTopoUnrouted,
          error: response['routed'] != true,
        );
      }
      widget.onChanged();
      _reload(number: op.startsWith('delete_') ? 1 : page);
    } catch (e) {
      if (mounted) showSnack(context, _rabbitMutationError(l, e), error: true);
    } finally {
      if (mounted) setState(() => pending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final labels = {'queues': l.queuesTitle, 'exchanges': l.rabbitTopoExchanges, 'bindings': l.rabbitTopoBindings};
    return Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final section in labels.entries)
                ChoiceChip(
                  label: Text(section.value),
                  showCheckmark: false,
                  selected: resource == section.key,
                  onSelected: pending ? null : (_) => _reload(section: section.key),
                ),
              GlassIconButton(
                icon: Icons.add_rounded,
                tooltip: l.commonCreate,
                onPressed: pending ? null : () => _act('put_$singular'),
              ),
              GlassIconButton(
                icon: Icons.refresh_rounded,
                tooltip: l.dbRefresh,
                onPressed: pending ? null : () => _reload(),
              ),
            ],
          ),
          Expanded(
            child: FutureBuilder<_Row>(
              future: result,
              builder: (context, snap) {
                if (snap.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snap.hasError) return Center(child: Text(_error(l, snap.error)));
                final data = snap.requireData;
                final items = (data['items'] as List).cast<_Row>();
                final pages = (data['page_count'] as num?)?.toInt() ?? 1;
                return Column(
                  children: [
                    Expanded(
                      child: items.isEmpty
                          ? Center(child: Text(l.queuesEmpty))
                          : ListView.separated(
                              itemCount: items.length,
                              separatorBuilder: (_, _) => const Divider(height: 1),
                              itemBuilder: (_, i) {
                                final r = items[i];
                                final binding = resource == 'bindings';
                                final defaultExchange = resource == 'exchanges' && r['name'] == '';
                                final implicitBinding = binding && r['source'] == '';
                                final name = binding
                                    ? "${r['source'] == '' ? l.rabbitTopoDefault : r['source']} → ${r['destination']}"
                                    : defaultExchange
                                    ? l.rabbitTopoDefault
                                    : r['name'] as String;
                                return ListTile(
                                  dense: true,
                                  leading: Icon(
                                    binding
                                        ? Icons.route_outlined
                                        : resource == 'queues'
                                        ? Icons.inbox_outlined
                                        : Icons.call_split_rounded,
                                    size: 19,
                                  ),
                                  title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                  subtitle: Text(
                                    [
                                      r['vhost'],
                                      if (binding) r['routing_key'] else r['type'],
                                    ].whereType<String>().join('  ·  '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  trailing: implicitBinding
                                      ? null
                                      : PopupMenuButton<String>(
                                          enabled: !pending,
                                          tooltip: l.rabbitTopoActions,
                                          onSelected: (op) => _act(op, r),
                                          itemBuilder: (_) => [
                                            if (resource != 'bindings')
                                              PopupMenuItem(value: 'publish', child: Text(l.rabbitTopoPublish)),
                                            if (resource == 'queues')
                                              PopupMenuItem(value: 'purge_queue', child: Text(l.rabbitTopoPurge)),
                                            if (!defaultExchange)
                                              PopupMenuItem(value: 'delete_$singular', child: Text(l.commonDelete)),
                                          ],
                                        ),
                                );
                              },
                            ),
                    ),
                    if (pages > 1)
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          IconButton(
                            tooltip: l.commonBack,
                            onPressed: !pending && page > 1 ? () => _reload(number: page - 1) : null,
                            icon: const Icon(Icons.chevron_left),
                          ),
                          Text('$page / $pages'),
                          IconButton(
                            tooltip: l.commonNext,
                            onPressed: !pending && page < pages ? () => _reload(number: page + 1) : null,
                            icon: const Icon(Icons.chevron_right),
                          ),
                        ],
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

String _rabbitMutationError(AppLocalizations l, Object? error) {
  final rule = error is BridgeError ? error.details['rule'] : null;
  return switch (rule) {
    'timeout' || 'network' || 'unknown_outcome' => l.rabbitTopoUnknown,
    'invalid' || 'exists' || 'precondition' || 'conflict' => l.rabbitTopoRejected,
    _ => _error(l, error),
  };
}
