part of 'queues_screen.dart';

String _queueTime(Object? raw) {
  final epoch = int.tryParse('$raw');
  if (epoch == null || epoch < 0 || epoch > 8640000000000000) return raw == null || epoch == -1 ? '—' : '$raw';
  final time = DateTime.fromMillisecondsSinceEpoch(epoch, isUtc: true);
  return "${DateFormat('yyyy-MM-dd HH:mm:ss.SSS', 'en').format(time)} UTC";
}

class _QueueProperty extends StatelessWidget {
  const _QueueProperty({required this.label, required this.value});
  final String label, value;
  @override
  Widget build(BuildContext context) {
    final t = GlassTokens.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Flexible(
            flex: 2,
            fit: FlexFit.tight,
            child: Text(label, style: t.typography.callout.copyWith(color: t.secondaryLabel)),
          ),
          const SizedBox(width: 8),
          Flexible(
            flex: 3,
            fit: FlexFit.tight,
            child: SelectableText(value, style: t.typography.mono),
          ),
        ],
      ),
    );
  }
}

class _RabbitOverview extends StatelessWidget {
  const _RabbitOverview({required this.row});
  final _Row row;
  @override
  Widget build(BuildContext context) {
    final t = GlassTokens.of(context), l = context.l10n;
    final ready = row['ready'] as int?, pending = row['unacked'] as int?;
    final running = row['state'] == 'running';
    final state = running ? l.dockerStateRunning : (row['state']?.toString() ?? '—');
    final metrics = [
      (l.queuesReady, ready, t.palette.accent),
      (l.queuesUnacked, pending, t.palette.warning),
      (l.queuesConsumers, row['consumers'] as int?, t.palette.label),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 4,
                children: [
                  Text(l.queuesDelivery, style: t.typography.title3),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        running ? Icons.check_circle_outline : Icons.info_outline,
                        size: 15,
                        color: running ? t.palette.success : t.secondaryLabel,
                      ),
                      const SizedBox(width: 6),
                      Text(state, style: t.typography.callout),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 16),
              LayoutBuilder(
                builder: (_, bounds) {
                  final stacked = bounds.maxWidth < 280 || MediaQuery.textScalerOf(context).scale(14) > 21;
                  final numbers = NumberFormat.decimalPattern(Localizations.localeOf(context).toLanguageTag());
                  if (stacked) {
                    return Column(
                      spacing: 8,
                      children: [
                        for (final (label, value, color) in metrics)
                          Row(
                            children: [
                              Expanded(
                                flex: 3,
                                child: Text(label, style: t.typography.callout.copyWith(color: t.secondaryLabel)),
                              ),
                              const SizedBox(width: 8),
                              Flexible(
                                flex: 2,
                                child: Text(
                                  value == null ? '—' : numbers.format(value),
                                  style: t.typography.title2.copyWith(color: color),
                                ),
                              ),
                            ],
                          ),
                      ],
                    );
                  }
                  const gap = 12.0;
                  final width = (bounds.maxWidth - 2 * gap) / 3;
                  return Wrap(
                    spacing: gap,
                    runSpacing: 8,
                    children: [
                      for (final (label, value, color) in metrics)
                        SizedBox(
                          width: width,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                value == null
                                    ? '—'
                                    : NumberFormat.decimalPattern(Localizations.localeOf(context).toLanguageTag())
                                          .format(value),
                                style: t.typography.largeTitle.copyWith(color: color),
                              ),
                              Text(label, style: t.typography.callout.copyWith(color: t.secondaryLabel)),
                            ],
                          ),
                        ),
                    ],
                  );
                },
              ),
              if (ready != null && pending != null) ...[
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: SizedBox(
                    height: 6,
                    child: ColoredBox(
                      color: t.surfaces.separator,
                      child: Row(
                        children: [
                          if (ready > 0)
                            Expanded(
                              flex: ready,
                              child: ColoredBox(color: t.palette.accent, child: const SizedBox.expand()),
                            ),
                          if (pending > 0)
                            Expanded(
                              flex: pending,
                              child: ColoredBox(color: t.palette.warning, child: const SizedBox.expand()),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
              if (row['publishedPerSecond'] is num || row['ackedPerSecond'] is num) ...[
                const SizedBox(height: 16),
                Wrap(
                  spacing: 24,
                  runSpacing: 8,
                  children: [
                    for (final (key, label, icon) in [
                      ('publishedPerSecond', l.queuesPublished, Icons.south_east),
                      ('ackedPerSecond', l.queuesAcked, Icons.done_all),
                    ])
                      if (row[key] case final num rate)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(icon, size: 15, color: t.secondaryLabel),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                '$label   ${l.queuesRate(NumberFormat.decimalPatternDigits(locale: Localizations.localeOf(context).toLanguageTag(), decimalDigits: 2).format(rate))}',
                                style: t.typography.callout,
                              ),
                            ),
                          ],
                        ),
                  ],
                ),
              ],
              const SizedBox(height: 24),
              const Divider(height: 1),
              const SizedBox(height: 12),
              _QueueProperty(label: l.queuesVhost, value: "${row['vhost'] ?? '—'}"),
              _QueueProperty(label: l.queuesQueueType, value: "${row['type'] ?? '—'}"),
            ],
          ),
        ),
      ),
    );
  }
}

class _MessageRow extends StatefulWidget {
  const _MessageRow({super.key, required this.row, required this.expanded});
  final _Row row;
  final bool expanded;
  @override
  State<_MessageRow> createState() => _MessageRowState();
}

class _MessageRowState extends State<_MessageRow> {
  late bool expanded = widget.expanded;
  Object? document;
  String? event;
  void parse() {
    document = null;
    event = null;
    final raw = widget.row['value'];
    if (raw is! String || widget.row['encoding'] == 'base64') return;
    final text = raw.trimLeft();
    if (!text.startsWith('{') && !text.startsWith('[')) return;
    try {
      document = decodeDbDocument(text);
      if (document case {'event': final String name}) event = name;
    } on FormatException {
      // The broker may return a truncated preview.
    }
  }

  @override
  void initState() {
    super.initState();
    parse();
  }

  @override
  void didUpdateWidget(_MessageRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.row['value'] != widget.row['value'] || oldWidget.row['encoding'] != widget.row['encoding']) parse();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, t = GlassTokens.of(context), row = widget.row;
    final raw = row['value']?.toString();
    final offset = row['offset'];
    final fields = switch (document) {
      final Map<String, Object?> map => map.length,
      final List<Object?> list => list.length,
      _ => 0,
    };
    final lineHeight = MediaQuery.textScalerOf(context).scale(16) + 22;
    final treeHeight = (44 + (fields + 1) * lineHeight).clamp(96.0, 248.0).toDouble();
    final title = event ?? (raw == null || raw.isEmpty ? l.queuesUnnamedPayload : raw);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          dense: true,
          leading: Icon(expanded ? Icons.expand_more : Icons.chevron_right, size: 18),
          title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.typography.bodyEmph),
          subtitle: Text(
            [
              if (offset != null) '${l.queuesOffset} $offset',
              if (row.containsKey('timestamp')) _queueTime(row['timestamp']),
              if (row['routing_key'] != null) "${row['routing_key']}",
            ].join('   ·   '),
            style: t.typography.caption.copyWith(color: t.secondaryLabel),
          ),
          onTap: () => setState(() => expanded = !expanded),
        ),
        if (expanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (row.containsKey('key'))
                  _QueueProperty(label: l.queuesMessageKey, value: row['key']?.toString() ?? '—'),
                if (row.containsKey('routing_key'))
                  _QueueProperty(label: l.queuesRoutingKey, value: "${row['routing_key'] ?? '—'}"),
                if (row.containsKey('exchange'))
                  _QueueProperty(
                    label: l.queuesExchange,
                    value: row['exchange'] == '' ? l.queuesDefaultExchange : "${row['exchange'] ?? '—'}",
                  ),
                if (row.containsKey('encoding'))
                  _QueueProperty(label: l.dbCsvEncoding, value: "${row['encoding'] ?? '—'}"),
                if (row['bytes'] != null) _QueueProperty(label: l.queuesBytes, value: "${row['bytes']} ${l.unitBytes}"),
                const SizedBox(height: 8),
                Text(l.queuesPayload, style: t.typography.bodyEmph),
                const SizedBox(height: 8),
                Material(
                  color: t.surfaces.paper,
                  borderRadius: BorderRadius.circular(8),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: document != null
                        ? SizedBox(
                            height: treeHeight,
                            child: DbDocumentView(document: document, rawText: raw, textStyle: t.typography.mono),
                          )
                        : SelectableText(raw ?? '—', style: t.typography.mono),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
