part of 'queues_screen.dart';

class _QueueDetail extends StatefulWidget {
  const _QueueDetail({super.key, required this.api, required this.id, required this.kind, required this.row});
  final QueueBridge api;
  final String id, kind;
  final _Row row;
  @override
  State<_QueueDetail> createState() => _QueueDetailState();
}

class _QueueDetailState extends State<_QueueDetail> {
  late Future<List<_Row>> rows;
  String view = 'detail', jobState = 'failed';
  String? group;
  int? partition;
  bool get kafka => widget.kind == 'kafka' || widget.kind == 'redpanda';
  String get name => widget.row['name'] as String;
  Future<List<_Row>> _read(String op) => widget.api.inspect(widget.id, {
    'op': op,
    if (op != 'groups') 'name': name,
    if (widget.kind == 'rabbitmq') 'vhost': widget.row['vhost'],
    if (op == 'lag') 'group': group,
    if (op == 'messages') 'partition': partition,
    if (op == 'jobs') 'state': jobState,
    if (op == 'sample') 'confirmed': true,
  });
  @override
  void initState() {
    super.initState();
    rows = _read('detail');
  }

  void _show(String op) {
    setState(() {
      view = op;
      rows = _read(op);
    });
  }

  Future<void> _sample() async {
    final l = context.l10n;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l.queuesSample),
        content: Text(l.queuesConfirm),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(l.commonCancel)),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(l.queuesRead)),
        ],
      ),
    );
    if (yes == true && mounted) _show('sample');
  }

  String _field(AppLocalizations l, String key) => switch (key) {
    'name' => l.commonName,
    'timestamp' => l.queuesTime,
    'attempts' => l.queuesAttempts,
    'partition' => l.queuesPartition,
    'first' => l.queuesFirst,
    'end' => l.queuesEnd,
    'committed' => l.queuesCommitted,
    'lag' => l.queuesLag,
    'ready' => l.queuesReady,
    'unacked' => l.queuesUnacked,
    'consumers' => l.queuesConsumers,
    'value' => l.queuesValue,
    'failedReason' => l.queuesReason,
    'state' => l.queuesState,
    'count' => l.queuesCount,
    _ => key,
  };
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final t = GlassTokens.of(context);
    return CustomScrollView(
      key: PageStorageKey((widget.id, widget.row['vhost'], name, view, partition, group, jobState)),
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 12, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(name, maxLines: 1, style: t.typography.title2, overflow: TextOverflow.ellipsis),
                          if (widget.row['vhost'] case final String vhost when widget.kind == 'rabbitmq')
                            Text(
                              '${l.queuesVhost} · $vhost',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: t.typography.caption.copyWith(color: t.secondaryLabel),
                            ),
                        ],
                      ),
                    ),
                    if (view != 'sample')
                      IconButton(tooltip: l.dbRefresh, onPressed: () => _show(view), icon: const Icon(Icons.refresh)),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    ChoiceChip(
                      label: Text(kafka ? l.queuesPartitions : l.queuesState),
                      showCheckmark: false,
                      selected: view == 'detail' || view == 'messages',
                      onSelected: (_) => _show('detail'),
                    ),
                    if (kafka)
                      ChoiceChip(
                        label: Text(l.queuesGroups),
                        showCheckmark: false,
                        selected: view == 'groups' || view == 'lag',
                        onSelected: (_) => _show('groups'),
                      ),
                    if (widget.kind == 'bullmq')
                      ChoiceChip(label: Text(l.queuesJobs), selected: view == 'jobs', onSelected: (_) => _show('jobs')),
                    if (widget.kind == 'rabbitmq')
                      LayoutBuilder(
                        builder: (context, bounds) => Tooltip(
                          message: l.queuesSample,
                          child: ActionChip(
                            avatar: const Icon(Icons.visibility_outlined, size: 16),
                            label: Text(bounds.maxWidth < 280 ? l.queuesRead : l.queuesSample),
                            onPressed: _sample,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (view == 'jobs')
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: DropdownButton<String>(
                    value: jobState,
                    isExpanded: true,
                    items: const [
                      'failed',
                      'wait',
                      'active',
                      'paused',
                      'delayed',
                      'completed',
                      'prioritized',
                      'waiting-children',
                    ].map((s) => DropdownMenuItem(value: s, child: Text(s))).toList(),
                    onChanged: (s) {
                      if (s != null) {
                        jobState = s;
                        _show('jobs');
                      }
                    },
                  ),
                ),
              if (view == 'messages' || view == 'lag')
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Text(
                    view == 'lag'
                        ? '${l.queuesLag} · $group'
                        : '${l.queuesPartition} $partition · ${l.queuesMessageList}',
                  ),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
        FutureBuilder<List<_Row>>(
          future: rows,
          builder: (ctx, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const SliverFillRemaining(hasScrollBody: false, child: Center(child: CircularProgressIndicator()));
            }
            if (snap.hasError) {
              return SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(padding: const EdgeInsets.all(16), child: Text(_error(l, snap.error))),
                ),
              );
            }
            final records = snap.requireData;
            if (records.isEmpty) {
              return SliverFillRemaining(hasScrollBody: false, child: Center(child: Text(l.queuesEmpty)));
            }
            if (view == 'detail' && widget.kind == 'rabbitmq') {
              return SliverToBoxAdapter(child: _RabbitOverview(row: records.first));
            }
            return SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              sliver: SliverList.separated(
                itemCount: records.length,
                separatorBuilder: (_, _) => const Divider(height: 7, thickness: 1),
                itemBuilder: (ctx, i) {
                  final row = records[i];
                  if (view == 'messages' || view == 'sample') {
                    return _MessageRow(
                      key: ValueKey((view, partition, row['offset'] ?? i)),
                      row: row,
                      expanded: i == 0,
                    );
                  }
                  if (view == 'groups') {
                    return ListTile(
                      title: Text(row['name'] as String),
                      subtitle: Text(row['state']?.toString() ?? '—'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () {
                        group = row['name'] as String;
                        _show('lag');
                      },
                    );
                  }
                  if (view == 'detail' && widget.kind == 'bullmq') {
                    return ListTile(
                      title: Text(row['state'].toString()),
                      trailing: Text(row['count'].toString()),
                      onTap: () {
                        jobState = row['state'] as String;
                        _show('jobs');
                      },
                    );
                  }
                  if (view == 'detail' && kafka) {
                    final partitionId = row['partition'] as int;
                    final firstOffset = row['first'] ?? '—';
                    final endOffset = row['end'] ?? '—';
                    final leader = row['leader'] ?? '—';
                    final replicas = row['isr'];
                    void openPartition() {
                      partition = partitionId;
                      _show('messages');
                    }

                    return ListTile(
                      onTap: openPartition,
                      title: Text('${l.queuesPartition} $partitionId'),
                      subtitle: Text(
                        '${l.queuesFirst}  $firstOffset   ·   ${l.queuesEnd}  $endOffset\n'
                        '${l.queuesLeader}  $leader   ·   ${l.queuesIsr}  $replicas',
                      ),
                      trailing: IconButton(
                        tooltip: l.queuesMessages,
                        icon: const Icon(Icons.subject),
                        onPressed: openPartition,
                      ),
                    );
                  }
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final entry in row.entries)
                          if (entry.value != null || view == 'lag')
                            _QueueProperty(
                              label: _field(l, entry.key),
                              value: entry.key == 'timestamp' ? _queueTime(entry.value) : "${entry.value ?? '—'}",
                            ),
                      ],
                    ),
                  );
                },
              ),
            );
          },
        ),
      ],
    );
  }
}
