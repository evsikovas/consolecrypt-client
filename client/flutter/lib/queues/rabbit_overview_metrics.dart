part of 'queues_screen.dart';

typedef RabbitMetricPoint = ({int time, double? value});
typedef _RabbitSeries = ({String label, Color color, num? current, List<RabbitMetricPoint> points});

/// Normalizes server timestamps and derives rates from monotonic counters.
List<RabbitMetricPoint> rabbitMetricSamples(Object? details, {required bool rate}) {
  if (details is! Map || details['samples'] is! List) return [];
  final values = <int, double>{};
  for (final point in details['samples'] as List) {
    if (point is! Map) continue;
    final value = point['sample'], time = point['timestamp'];
    if (value is num && value.isFinite && value >= 0 && time is int && time >= 0 && time <= 8640000000000000) {
      values[time] = value.toDouble();
    }
  }
  final times = values.keys.toList()..sort();
  if (!rate) return [for (final time in times) (time: time, value: values[time])];
  // Management API samples are cumulative counters. A broker restart can reset them.
  return [
    for (var i = 1; i < times.length; i++)
      (
        time: times[i],
        value: values[times[i]]! >= values[times[i - 1]]!
            ? (values[times[i]]! - values[times[i - 1]]!) * 1000 / (times[i] - times[i - 1])
            : null,
      ),
  ];
}

class _RabbitSummary extends StatelessWidget {
  const _RabbitSummary({required this.data});
  final _Row data;
  @override
  Widget build(BuildContext context) {
    final t = GlassTokens.of(context), l = context.l10n;
    final totals = data['object_totals'] as Map? ?? {};
    final locale = Localizations.localeOf(context).toString();
    final countFormat = NumberFormat.decimalPattern(locale);
    final versions = [
      if (data['rabbitmq_version'] case final String v) 'RabbitMQ $v',
      if (data['erlang_version'] case final String v) 'Erlang $v',
    ];
    _RabbitSeries series(String container, String key, String label, Color color, {bool rate = false}) {
      final collection = data[container] as Map?;
      final details = collection?['${key}_details'];
      final raw = rate ? (details is Map ? details['rate'] : null) : collection?[key];
      return (
        label: label,
        color: color,
        current: raw is num && raw.isFinite ? raw : null,
        points: rabbitMetricSamples(details, rate: rate),
      );
    }

    final depth = _RabbitChart(
      title: l.rabbitOverviewQueued,
      series: [
        series('queue_totals', 'messages_ready', l.queuesReady, t.palette.success),
        series('queue_totals', 'messages_unacknowledged', l.queuesUnacked, t.palette.warning),
        series('queue_totals', 'messages', l.rabbitOverviewTotal, t.palette.info),
      ],
    );
    final rates = _RabbitChart(
      title: l.rabbitOverviewRates,
      series: [
        series('message_stats', 'publish', l.rabbitOverviewPublish, t.palette.info, rate: true),
        series('message_stats', 'deliver_get', l.rabbitOverviewDeliver, t.palette.warning, rate: true),
        series('message_stats', 'ack', l.rabbitOverviewAck, t.palette.success, rate: true),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (data['cluster_name'] case final String name when name.isNotEmpty)
          SelectableText(name, style: t.typography.title3),
        if (versions.isNotEmpty)
          Text(versions.join(' · '), style: t.typography.callout.copyWith(color: t.secondaryLabel)),
        const SizedBox(height: 10),
        Wrap(
          spacing: 20,
          runSpacing: 8,
          children: [
            for (final (label, key) in [
              (l.rabbitOverviewConnections, 'connections'),
              (l.rabbitOverviewChannels, 'channels'),
              (l.rabbitOverviewExchanges, 'exchanges'),
              (l.queuesTitle, 'queues'),
              (l.queuesConsumers, 'consumers'),
            ])
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: t.typography.caption.copyWith(color: t.secondaryLabel)),
                  Text(totals[key] is num ? countFormat.format(totals[key]) : '—', style: t.typography.title3),
                ],
              ),
          ],
        ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, bounds) {
            if (bounds.maxWidth < 720) return Column(children: [depth, const SizedBox(height: 8), rates]);
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: depth),
                const SizedBox(width: 8),
                Expanded(child: rates),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _RabbitChart extends StatelessWidget {
  const _RabbitChart({required this.title, required this.series});
  final String title;
  final List<_RabbitSeries> series;

  @override
  Widget build(BuildContext context) {
    final t = GlassTokens.of(context);
    final number = NumberFormat.decimalPatternDigits(
      locale: Localizations.localeOf(context).toString(),
      decimalDigits: 2,
    )..minimumFractionDigits = 0;
    final points = series.expand((s) => s.points).where((p) => p.value != null);
    final axis = t.typography.caption.copyWith(color: t.secondaryLabel);
    Widget chart() {
      if (points.isEmpty) {
        return Center(
          child: Text(context.l10n.rabbitOverviewNoSamples, style: axis, textAlign: TextAlign.center),
        );
      }
      int first = points.first.time, last = first;
      double max = 0;
      for (final p in points) {
        if (p.time < first) first = p.time;
        if (p.time > last) last = p.time;
        if (p.value! > max) max = p.value!;
      }
      final clock = DateFormat.Hms(Localizations.localeOf(context).toString());
      String stamp(int time) => clock.format(DateTime.fromMillisecondsSinceEpoch(time));
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(number.format(max), style: axis),
          Expanded(
            child: RepaintBoundary(
              child: CustomPaint(painter: _RabbitPlot(series, first, last, max, t.surfaces.separator)),
            ),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(stamp(first), style: axis),
              if (last != first) Text(stamp(last), style: axis),
            ],
          ),
        ],
      );
    }

    String seriesLabel(_RabbitSeries entry) {
      final value = entry.current == null ? '—' : number.format(entry.current);
      return '${entry.label}  $value';
    }

    return ContentSurface(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: t.typography.bodyEmph),
          const SizedBox(height: 6),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              for (final s in series)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(color: s.color, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: 4),
                    Flexible(child: Text(seriesLabel(s), style: t.typography.caption)),
                  ],
                ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(height: 108, child: chart()),
        ],
      ),
    );
  }
}

class _RabbitPlot extends CustomPainter {
  const _RabbitPlot(this.series, this.first, this.last, this.maxValue, this.grid);
  final List<_RabbitSeries> series;
  final int first, last;
  final double maxValue;
  final Color grid;

  @override
  void paint(Canvas canvas, Size size) {
    final line = Paint()
      ..color = grid
      ..strokeWidth = 0.6;
    for (final fraction in [0.0, 0.5, 1.0]) {
      final y = (size.height - 2) * fraction + 1;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), line);
    }
    for (final s in series) {
      final pen = Paint()
        ..color = s.color
        ..strokeWidth = 1.6;
      Offset? previous;
      for (final p in s.points) {
        if (p.value == null) {
          previous = null;
          continue;
        }
        final x = last == first ? size.width / 2 : (p.time - first) / (last - first) * (size.width - 4) + 2;
        final y = size.height - 2 - (maxValue > 0 ? p.value! / maxValue * (size.height - 4) : 0);
        final current = Offset(x, y);
        if (previous != null) {
          canvas.drawLine(previous, current, pen);
        } else {
          canvas.drawCircle(current, 1.4, pen);
        }
        previous = current;
      }
    }
  }

  @override
  bool shouldRepaint(_RabbitPlot old) => series != old.series || grid != old.grid;
}
