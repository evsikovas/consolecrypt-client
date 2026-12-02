part of 'queues_screen.dart';

IconData _brokerIcon(String kind) => switch (kind) {
  'rabbitmq' => Icons.inbox_outlined,
  'bullmq' => Icons.checklist_outlined,
  _ => Icons.layers_outlined,
};

class _SessionTab extends StatefulWidget {
  const _SessionTab({
    super.key,
    required this.name,
    required this.kind,
    required this.selected,
    required this.onSelect,
    required this.onClose,
  });
  final String name, kind;
  final bool selected;
  final VoidCallback onSelect, onClose;
  @override
  State<_SessionTab> createState() => _SessionTabState();
}

class _SessionTabState extends State<_SessionTab> {
  void reveal() {
    if (widget.selected) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.selected) {
          Scrollable.ensureVisible(context, alignmentPolicy: ScrollPositionAlignmentPolicy.explicit, alignment: .5);
        }
      });
    }
  }

  @override
  void initState() {
    super.initState();
    reveal();
  }

  @override
  void didUpdateWidget(_SessionTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.selected) reveal();
  }

  @override
  Widget build(BuildContext context) {
    final t = GlassTokens.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: widget.selected ? t.palette.accent.withValues(alpha: .08) : null,
        border: Border(bottom: BorderSide(color: widget.selected ? t.palette.accent : Colors.transparent, width: 2)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            selected: widget.selected,
            button: true,
            child: InkWell(
              onTap: widget.onSelect,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    Icon(
                      _brokerIcon(widget.kind),
                      size: 16,
                      color: widget.selected ? t.palette.accent : t.secondaryLabel,
                    ),
                    const SizedBox(width: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 180),
                      child: Tooltip(
                        message: widget.name,
                        child: Text(
                          widget.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: t.typography.bodyEmph,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: context.l10n.dbDisconnect,
            onPressed: widget.onClose,
            icon: const Icon(Icons.close, size: 16),
          ),
        ],
      ),
    );
  }
}

class _QueueSession extends StatefulWidget {
  const _QueueSession({required this.api, required this.id, required this.config});
  final QueueBridge api;
  final String id;
  final _Row config;
  @override
  State<_QueueSession> createState() => _QueueSessionState();
}

class _QueueSessionState extends State<_QueueSession> {
  _Row? selected;
  String search = '';
  late Future<List<_Row>> resources = widget.api.inspect(widget.id, {'op': 'list'});
  void _refresh() => setState(() {
    resources = widget.api.inspect(widget.id, {'op': 'list'});
  });
  @override
  Widget build(BuildContext context) {
    final l = context.l10n, t = GlassTokens.of(context);
    final kind = widget.config['kind'] as String;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 840;
        final list = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Text(
                kind == 'kafka' || kind == 'redpanda' ? l.queuesTopics : l.queuesTitle,
                style: t.typography.bodyEmph,
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
              child: TextField(
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  labelText: l.commonSearch,
                  isDense: true,
                ),
                onChanged: (v) => setState(() => search = v.toLowerCase()),
              ),
            ),
            Expanded(
              child: FutureBuilder<List<_Row>>(
                future: resources,
                builder: (context, snap) {
                  if (snap.connectionState != ConnectionState.done) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snap.hasError) {
                    return Center(
                      child: TextButton.icon(
                        onPressed: _refresh,
                        icon: const Icon(Icons.refresh),
                        label: Text(_error(l, snap.error)),
                      ),
                    );
                  }
                  final rows = snap.requireData
                      .where((r) => '${r['name']} ${r['vhost'] ?? ''}'.toLowerCase().contains(search))
                      .toList();
                  if (rows.isEmpty) return Center(child: Text(l.queuesEmpty));
                  return ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    itemCount: rows.length,
                    itemBuilder: (context, i) {
                      final r = rows[i];
                      return ListTile(
                        dense: true,
                        selected: selected?['name'] == r['name'] && selected?['vhost'] == r['vhost'],
                        leading: Icon(_brokerIcon(kind), size: 18),
                        title: Text('${r['name']}', maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: r['vhost'] == null
                            ? null
                            : Text(
                                "${r['vhost']}   ·   ${l.queuesReady}\u00a0${r['ready'] ?? '—'}   ·   ${l.queuesUnacked}\u00a0${r['unacked'] ?? '—'}",
                                maxLines: 2,
                                style: t.typography.caption,
                                overflow: TextOverflow.ellipsis,
                              ),
                        onTap: () => setState(() => selected = r),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        );
        final detail = selected == null
            ? Center(child: Text(l.queuesSelect))
            : _QueueDetail(
                key: ValueKey((widget.id, selected!['vhost'], selected!['name'])),
                api: widget.api,
                id: widget.id,
                kind: kind,
                row: selected!,
              );
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
              child: Row(
                children: [
                  if (!wide && selected != null)
                    IconButton(
                      tooltip: l.commonBack,
                      onPressed: () => setState(() => selected = null),
                      icon: const Icon(Icons.arrow_back),
                    ),
                  Icon(_brokerIcon(kind), size: 18, color: t.secondaryLabel),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      "${_brokers[kind]}  ·  ${widget.config['host']}:${widget.config['port']}",
                      style: t.typography.caption.copyWith(color: t.secondaryLabel),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(onPressed: _refresh, tooltip: l.dbRefresh, icon: const Icon(Icons.refresh, size: 18)),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: wide
                  ? Row(
                      children: [
                        SizedBox(width: (constraints.maxWidth * 0.25).clamp(220.0, 300.0).toDouble(), child: list),
                        const VerticalDivider(width: 1),
                        Expanded(
                          child: Align(
                            alignment: AlignmentDirectional.topStart,
                            child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 960), child: detail),
                          ),
                        ),
                      ],
                    )
                  : IndexedStack(index: selected == null ? 0 : 1, sizing: StackFit.expand, children: [list, detail]),
            ),
          ],
        );
      },
    );
  }
}
