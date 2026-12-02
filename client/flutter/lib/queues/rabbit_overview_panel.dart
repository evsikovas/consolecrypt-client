part of 'queues_screen.dart';

enum _RabbitTab {
  overview,
  connections,
  channels,
  consumers,
  nodes;

  String label(AppLocalizations l) => switch (this) {
    overview => l.kubeOverview,
    connections => l.rabbitOverviewConnections,
    channels => l.rabbitOverviewChannels,
    consumers => l.queuesConsumers,
    nodes => l.rabbitOverviewNodes,
  };
}

class RabbitOverviewPanel extends ConsumerStatefulWidget {
  const RabbitOverviewPanel({required this.sessionId, required this.api, required this.active, super.key});
  final String sessionId;
  final QueueBridge api;
  final bool active;

  @override
  ConsumerState<RabbitOverviewPanel> createState() => _RabbitOverviewPanelState();
}

class _RabbitOverviewPanelState extends ConsumerState<RabbitOverviewPanel> with WidgetsBindingObserver {
  _RabbitTab tab = _RabbitTab.overview;
  int page = 1;
  int generation = 0;
  bool visible = false, autoRefresh = true, loading = false;
  bool tickerEnabled = true, routeVisible = true;
  AppLifecycleState? lifecycle;
  Timer? timer;
  bool closing = false;
  _Row? data, nodes;
  Object? error, nodeError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    lifecycle = WidgetsBinding.instance.lifecycleState;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    tickerEnabled = TickerMode.valuesOf(context).enabled;
    routeVisible = ModalRoute.isCurrentOf(context) ?? true;
    _visibility();
  }

  @override
  void didUpdateWidget(RabbitOverviewPanel old) {
    super.didUpdateWidget(old);
    if (widget.sessionId != old.sessionId || widget.api != old.api) {
      _reset();
      tab = _RabbitTab.overview;
      page = 1;
      visible = false;
    }
    _visibility();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    lifecycle = state;
    _visibility();
  }

  void _visibility() {
    final active =
        widget.active && tickerEnabled && routeVisible && (lifecycle == null || lifecycle == AppLifecycleState.resumed);
    if (active == visible) return;
    visible = active;
    if (active) {
      unawaited(_load());
    } else {
      timer?.cancel();
      generation++;
      loading = false;
    }
  }

  void _reset() {
    timer?.cancel();
    generation++;
    loading = false;
    data = nodes = null;
    error = nodeError = null;
  }

  void _select(_RabbitTab next, [int nextPage = 1]) {
    if (tab == next && page == nextPage) return;
    setState(() {
      _reset();
      tab = next;
      page = nextPage;
    });
    unawaited(_load());
  }

  bool _denied(Object? e) => e is BridgeError && const {'authentication', 'forbidden'}.contains(e.details['rule']);

  Future<void> _load({bool manual = false}) async {
    if (!visible || loading) return;
    timer?.cancel();
    final ticket = ++generation;
    setState(() => loading = true);
    Future<_Row> read(_Row request) async {
      final result = await widget.api.inspect(widget.sessionId, request);
      if (result.isEmpty) throw const FormatException();
      return result.first;
    }

    Future<void> loadNodes() async {
      if (!manual && _denied(nodeError)) return;
      try {
        final next = await read({'op': 'rabbit_list', 'resource': 'nodes', 'page': 1, 'page_size': 5});
        if (ticket == generation && mounted) {
          nodes = next;
          nodeError = null;
        }
      } catch (e) {
        if (ticket == generation && mounted) {
          if (_denied(e)) nodes = null;
          nodeError = e;
        }
      }
    }

    Future<void> loadPrimary() async {
      try {
        final next = await read(
          tab == _RabbitTab.overview
              ? {'op': 'rabbit_overview'}
              : {'op': 'rabbit_list', 'resource': tab.name, 'page': page, 'page_size': 50},
        );
        if (ticket == generation && mounted) {
          data = next;
          error = null;
        }
      } catch (e) {
        if (ticket == generation && mounted) {
          if (_denied(e)) data = nodes = null;
          error = e;
        }
      }
    }

    await Future.wait([loadPrimary(), if (tab == _RabbitTab.overview) loadNodes()]);
    if (!mounted || generation != ticket) return;
    setState(() => loading = false);
    if (visible && autoRefresh && !_denied(error)) {
      timer = Timer(const Duration(seconds: 5), () => unawaited(_load()));
    }
  }

  Future<void> _closeConnection(String name) async {
    if (closing || !widget.active || tab != _RabbitTab.connections) return;
    final id = widget.sessionId, api = ref.read(rabbitManagementProvider), l = context.l10n;
    setState(() => closing = true);
    try {
      final confirm = await showConfirmDialog(
        context,
        secure: true,
        destructive: true,
        title: l.rabbitOverviewClose,
        message: l.rabbitOverviewCloseWarning,
        extra: SelectableText(name, style: GlassTokens.of(context).typography.mono),
        confirmLabel: l.rabbitOverviewClose,
      );
      if (!confirm || !mounted || widget.sessionId != id || !widget.active || tab != _RabbitTab.connections) {
        return;
      }
      await api.mutate(id, {'op': 'close_connection', 'name': name});
      if (!mounted || widget.sessionId != id || tab != _RabbitTab.connections) return;
      generation++;
      loading = false;
      await _load(manual: true);
    } catch (e) {
      if (mounted && widget.sessionId == id) showSnack(context, _rabbitMutationError(l, e), error: true);
    } finally {
      if (mounted) setState(() => closing = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    timer?.cancel();
    generation++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, t = GlassTokens.of(context);
    Widget tool(IconData icon, String label, VoidCallback? action, {bool selected = false}) => GlassIconButton(
      icon: icon,
      tooltip: label,
      onPressed: action,
      selected: selected,
      style: GlassIconButtonStyle.plain,
    );
    final rows = (data?['items'] as List?)?.whereType<_Row>().toList() ?? [];
    final pages = (data?['page_count'] as num?)?.toInt() ?? 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: LayoutBuilder(
            builder: (context, bounds) {
              return Row(
                children: [
                  Expanded(
                    child: bounds.maxWidth < 760
                        ? Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: DropdownButtonHideUnderline(
                              child: DropdownButton<_RabbitTab>(
                                key: const ValueKey('rabbit-tab-picker'),
                                value: tab,
                                isDense: true,
                                isExpanded: true,
                                items: [
                                  for (final value in _RabbitTab.values)
                                    DropdownMenuItem(
                                      value: value,
                                      child: Text(value.label(l), maxLines: 1, overflow: TextOverflow.ellipsis),
                                    ),
                                ],
                                onChanged: (value) {
                                  if (value != null) _select(value);
                                },
                              ),
                            ),
                          )
                        : Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: GlassSegmented<_RabbitTab>(
                                inChrome: false,
                                selected: tab,
                                onChanged: _select,
                                segments: [
                                  for (final value in _RabbitTab.values)
                                    GlassSegment(
                                      value: value,
                                      label: value.label(l),
                                      key: ValueKey('rabbit-tab-${value.name}'),
                                    ),
                                ],
                              ),
                            ),
                          ),
                  ),
                  tool(Icons.autorenew_rounded, l.dbAutoRefresh, () {
                    setState(() => autoRefresh = !autoRefresh);
                    if (autoRefresh) {
                      unawaited(_load(manual: true));
                    } else {
                      timer?.cancel();
                    }
                  }, selected: autoRefresh),
                  tool(Icons.refresh_rounded, l.dbRefresh, loading ? null : () => unawaited(_load(manual: true))),
                ],
              );
            },
          ),
        ),
        const Divider(height: 1),
        if (error != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(_error(l, error), style: t.typography.callout.copyWith(color: t.palette.danger)),
          ),
        if (loading && data == null) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: data == null
              ? const SizedBox.shrink()
              : ListView(
                  key: ValueKey((widget.sessionId, tab, page)),
                  padding: const EdgeInsets.all(12),
                  children: tab == _RabbitTab.overview
                      ? [
                          _RabbitSummary(data: data!),
                          const SizedBox(height: 12),
                          Text(l.rabbitOverviewNodes, style: t.typography.bodyEmph),
                          if (nodeError != null)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Text(_error(l, nodeError)),
                            ),
                          if (nodes != null)
                            _RabbitTable(
                              tab: _RabbitTab.nodes,
                              rows: (nodes!['items'] as List?)?.whereType<_Row>().toList() ?? [],
                            ),
                          if (((nodes?['total_count'] as num?) ?? 0) > 5)
                            Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: GlassButton.plain(
                                label: l.rabbitOverviewNodes,
                                icon: Icons.arrow_forward,
                                onPressed: () => _select(_RabbitTab.nodes),
                              ),
                            ),
                        ]
                      : [_RabbitTable(tab: tab, rows: rows, onClose: closing ? null : _closeConnection)],
                ),
        ),
        if (tab != _RabbitTab.overview && (pages > 1 || page > 1))
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              tool(Icons.chevron_left, l.rabbitOverviewPrevious, page > 1 ? () => _select(tab, page - 1) : null),
              Text('$page / $pages', style: t.typography.caption),
              tool(Icons.chevron_right, l.rabbitOverviewNext, page < pages ? () => _select(tab, page + 1) : null),
            ],
          ),
      ],
    );
  }
}

class _RabbitTable extends StatelessWidget {
  const _RabbitTable({required this.tab, required this.rows, this.onClose});
  final ValueChanged<String>? onClose;
  final _RabbitTab tab;
  final List<_Row> rows;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, t = GlassTokens.of(context);
    String field(_Row r, String key) {
      final nested = key.split('.');
      dynamic value = r;
      for (final item in nested) {
        if (value is! Map) return '—';
        value = value[item];
      }
      if (value is bool && key == 'running') return value ? l.rabbitOverviewOnline : l.rabbitOverviewOffline;
      if (value is bool) return value ? l.automationConfigYes : l.automationConfigNo;
      if (value is num && (key == 'disk_free' || key == 'mem_used')) return formatBytes(l, value.toInt());
      return value?.toString() ?? '—';
    }

    final columns = switch (tab) {
      _RabbitTab.connections => [
        (l.commonName, 'name'),
        (l.dbUsername, 'user'),
        (l.portCheckProtocol, 'protocol'),
        (l.rabbitOverviewChannels, 'channels'),
        (l.queuesState, 'state'),
      ],
      _RabbitTab.channels => [
        (l.commonName, 'name'),
        (l.dbUsername, 'user'),
        (l.queuesVhost, 'vhost'),
        (l.queuesUnacked, 'messages_unacknowledged'),
        (l.rabbitOverviewPrefetch, 'prefetch_count'),
      ],
      _RabbitTab.consumers => [
        (l.queuesConsumers, 'consumer_tag'),
        (l.queuesTitle, 'queue.name'),
        (l.queuesVhost, 'queue.vhost'),
        (l.rabbitOverviewChannels, 'channel_details.name'),
        (l.rabbitOverviewAckRequired, 'ack_required'),
        (l.rabbitOverviewPrefetch, 'prefetch_count'),
      ],
      _RabbitTab.nodes => [
        (l.kubeNode, 'name'),
        (l.queuesState, 'running'),
        (l.kubeOverviewMemory, 'mem_used'),
        (l.rabbitOverviewDiskFree, 'disk_free'),
      ],
      _RabbitTab.overview => throw StateError('Expected a resource tab'),
    };
    if (rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Text(l.rabbitOverviewEmpty, style: t.typography.callout),
      );
    }
    Widget close(String? connection) => GlassIconButton(
      key: ValueKey('rabbit-close-$connection'),
      icon: Icons.link_off_rounded,
      tooltip: l.rabbitOverviewClose,
      style: GlassIconButtonStyle.plain,
      onPressed: onClose == null || connection == null || connection.isEmpty ? null : () => onClose!(connection),
    );
    Widget line(List<String> cells, {bool header = false, String? connection}) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
      child: Row(
        children: [
          for (final (index, cell) in cells.indexed)
            Expanded(
              flex: index == 0 ? 2 : 1,
              child: Padding(
                padding: const EdgeInsetsDirectional.only(end: 8),
                child: Tooltip(
                  message: cell,
                  child: Text(
                    cell,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: header ? t.typography.caption.copyWith(color: t.secondaryLabel) : t.typography.callout,
                  ),
                ),
              ),
            ),
          if (tab == _RabbitTab.connections) SizedBox(width: 48, child: header ? null : close(connection)),
        ],
      ),
    );
    return LayoutBuilder(
      builder: (context, bounds) {
        if (bounds.maxWidth < columns.length * 105) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, row) in rows.indexed) ...[
                if (index > 0) const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(child: SelectableText(field(row, columns.first.$2), style: t.typography.bodyEmph)),
                          if (tab == _RabbitTab.connections) close(row['name'] as String?),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 16,
                        runSpacing: 4,
                        children: [
                          for (final c in columns.skip(1))
                            Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(c.$1, style: t.typography.caption.copyWith(color: t.secondaryLabel)),
                                Text(field(row, c.$2), style: t.typography.callout),
                              ],
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ],
          );
        }
        return Column(
          children: [
            line([for (final c in columns) c.$1], header: true),
            for (final row in rows) ...[
              const Divider(height: 1),
              line([for (final c in columns) field(row, c.$2)], connection: row['name'] as String?),
            ],
          ],
        );
      },
    );
  }
}
