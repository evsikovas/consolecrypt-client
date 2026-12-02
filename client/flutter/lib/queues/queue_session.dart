part of 'queues_screen.dart';

IconData _brokerIcon(String kind) => switch (kind) {
  'rabbitmq' => Icons.inbox_outlined,
  'bullmq' => Icons.checklist_outlined,
  _ => Icons.layers_outlined,
};

class _QueueSession extends StatefulWidget {
  const _QueueSession({
    required this.api,
    required this.active,
    required this.id,
    required this.config,
    required this.tabStrip,
    required this.onBack,
  });
  final bool active;
  final Widget tabStrip;
  final VoidCallback onBack;
  final QueueBridge api;
  final String id;
  final _Row config;
  @override
  State<_QueueSession> createState() => _QueueSessionState();
}

class _QueueSessionState extends State<_QueueSession> {
  _Row? selected;
  String search = '';
  bool choosingTopic = false;
  String rabbitPage = 'queues';
  bool queueListChanged = false;
  late Future<List<_Row>> resources = widget.api.inspect(widget.id, {'op': 'list'});
  void _selectRabbitPage(String page) => setState(() {
    rabbitPage = page;
    if (page == 'queues' && queueListChanged) {
      queueListChanged = false;
      selected = null;
      resources = widget.api.inspect(widget.id, {'op': 'list'});
    }
  });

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
        final rabbit = kind == 'rabbitmq';
        final list = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              color: t.surfaces.fillField,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(Icons.account_tree_outlined, size: 15, color: t.secondaryLabel),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      kind == 'kafka' || kind == 'redpanda' ? l.queuesTopics : l.queuesTitle,
                      style: t.typography.caption.copyWith(color: t.secondaryLabel, fontWeight: FontWeight.w600),
                    ),
                  ),
                  GlassIconButton(
                    icon: Icons.refresh_rounded,
                    tooltip: l.dbRefresh,
                    size: 28,
                    iconSize: 16,
                    style: GlassIconButtonStyle.plain,
                    onPressed: _refresh,
                  ),
                ],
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
                        onTap: () => setState(() {
                          selected = r;
                          choosingTopic = false;
                        }),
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
        Widget panel(Widget child) => ContentSurface(
          padding: EdgeInsets.zero,
          child: ClipRRect(borderRadius: BorderRadius.circular(t.radii.card), child: child),
        );
        final inspector = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!rabbit) ...[widget.tabStrip, const SizedBox(height: 8)],
            Expanded(child: panel(detail)),
          ],
        );
        final backToTopics = (!rabbit || rabbitPage == 'queues') && !wide && selected != null && !choosingTopic;
        return Padding(
          padding: EdgeInsets.all(wide ? 12 : 8),
          child: Column(
            children: [
              ContentSurface(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                child: Row(
                  children: [
                    GlassIconButton(
                      key: const ValueKey('queue-manager'),
                      icon: Icons.arrow_back_rounded,
                      tooltip: l.commonBack,
                      size: 30,
                      iconSize: 17,
                      style: GlassIconButtonStyle.plain,
                      onPressed: () {
                        if (backToTopics) {
                          setState(() => choosingTopic = true);
                        } else {
                          setState(() => choosingTopic = false);
                          widget.onBack();
                        }
                      },
                    ),
                    const SizedBox(width: 6),
                    Icon(_brokerIcon(kind), size: 20, color: t.palette.accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.config['name'] as String,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.typography.bodyEmph,
                          ),
                          Text(
                            "${_brokers[kind]}  ·  ${widget.config['host']}:${widget.config['port']}",
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.typography.caption.copyWith(color: t.secondaryLabel),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              if (rabbit) ...[
                widget.tabStrip,
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    spacing: 6,
                    children: [
                      for (final (value, label) in [
                        ('overview', l.rabbitNavOverview),
                        ('queues', l.queuesTitle),
                        ('topology', l.rabbitNavTopology),
                        ('admin', l.rabbitNavAdmin),
                      ])
                        ChoiceChip(
                          key: ValueKey('rabbit-page-$value'),
                          label: Text(label),
                          showCheckmark: false,
                          selected: rabbitPage == value,
                          onSelected: (_) => _selectRabbitPage(value),
                        ),
                    ],
                  ),
                ),
              ],
              if (rabbit && rabbitPage != 'queues')
                Expanded(
                  child: panel(switch (rabbitPage) {
                    'overview' => RabbitOverviewPanel(sessionId: widget.id, api: widget.api, active: widget.active),
                    'topology' => _RabbitTopology(sessionId: widget.id, api: widget.api, onChanged: () => queueListChanged = true),
                    _ => RabbitAdminPanel(sessionId: widget.id, api: widget.api),
                  }),
                )
              else
                Expanded(
                  child: wide
                      ? Row(
                          children: [
                            SizedBox(
                              width: (constraints.maxWidth * 0.25).clamp(220.0, 300.0).toDouble(),
                              child: panel(list),
                            ),
                            const SizedBox(width: 8),
                            Expanded(child: inspector),
                          ],
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (!rabbit) ...[widget.tabStrip, const SizedBox(height: 8)],
                            Expanded(
                              child: panel(
                                IndexedStack(
                                  index: selected == null || choosingTopic ? 0 : 1,
                                  sizing: StackFit.expand,
                                  children: [list, detail],
                                ),
                              ),
                            ),
                          ],
                        ),
                ),
            ],
          ),
        );
      },
    );
  }
}
