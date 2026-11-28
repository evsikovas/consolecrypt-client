import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/util/formatting.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/docker/docker_format.dart';
import 'package:consolecrypt/docker/docker_service.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

class DockerDiskUsage extends StatefulWidget {
  const DockerDiskUsage({required this.service, required this.session, required this.query, super.key});
  final DockerObservationService service;
  final DockerSessionInfo session;
  final String query;

  @override
  State<DockerDiskUsage> createState() => DockerDiskUsageState();
}

class DockerDiskUsageState extends State<DockerDiskUsage> {
  bool _details = false;
  bool _cleaning = false;
  String? _feedback;
  Future<DockerJson>? _records;
  bool _loading = false;
  late Future<DockerJson> _data = _load();

  Future<DockerJson> _load() async {
    _loading = true;
    try {
      return await widget.service.diskUsage(widget.session.id);
    } finally {
      _loading = false;
    }
  }

  void refresh() {
    if (_cleaning) return;
    if (_details) {
      setState(() => _records = widget.service.buildCache(widget.session.id));
    } else if (!_loading) {
      setState(() => _data = _load());
    }
  }

  @override
  void didUpdateWidget(DockerDiskUsage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.session.id != oldWidget.session.id) {
      _details = false;
      _cleaning = false;
      _feedback = null;
      _records = null;
      _data = _load();
    }
  }

  void _openCache() => setState(() {
    _feedback = null;
    _details = true;
    _records = widget.service.buildCache(widget.session.id);
  });

  Future<void> _prune(int unused, int? estimate) async {
    if (_cleaning || unused == 0) return;
    final session = widget.session, l = context.l10n;
    setState(() => _cleaning = true);
    try {
      final confirmed = await showAppDialog<bool>(
        context,
        builder: (ctx) => GlassDialog(
          title: l.dockerCacheConfirm(session.hostName),
          icon: Icons.delete_outline,
          iconTone: GlassTone.danger,
          content: SingleChildScrollView(
            child: Text(
              [
                l.dockerCacheUnusedCount(unused),
                if (estimate != null) l.dockerReclaimable(formatBytes(l, estimate)),
                '',
                l.dockerCacheImpact,
              ].join('\n'),
            ),
          ),
          secondaryActions: [
            GlassButton(
              key: const ValueKey('confirm-cancel'),
              label: l.commonCancel,
              autofocus: true,
              onPressed: () => closeDialog(ctx, false),
            ),
          ],
          primaryAction: GlassButton.destructive(
            key: const ValueKey('confirm-ok'),
            label: l.dockerCacheClean,
            onPressed: () => closeDialog(ctx, true),
          ),
        ),
      );
      if (confirmed != true || !mounted || widget.session.id != session.id) return;
      String message;
      try {
        final bytes = await widget.service.pruneBuildCache(session.id);
        message = l.dockerCacheFreed(formatBytes(l, bytes));
      } catch (e) {
        message = dockerErrorText(l, e);
      }
      if (!mounted || widget.session.id != session.id) return;
      setState(() {
        _feedback = message;
        _records = widget.service.buildCache(session.id);
      });
    } finally {
      if (mounted && widget.session.id == session.id) setState(() => _cleaning = false);
    }
  }

  Widget _cacheView(BuildContext context) {
    final l = context.l10n, t = GlassTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            GlassIconButton(
              icon: Icons.arrow_back,
              tooltip: l.dockerDiskUsage,
              onPressed: _cleaning
                  ? null
                  : () => setState(() {
                      _details = false;
                      _data = _load();
                    }),
            ),
            const SizedBox(width: 8),
            Expanded(child: Text('${l.dockerBuildCache} · ${widget.session.hostName}', style: t.typography.bodyEmph)),
          ],
        ),
        const SizedBox(height: 8),
        Text(l.dockerCacheHelp),
        if (_feedback case final message?) Padding(padding: const EdgeInsets.only(top: 8), child: Text(message)),
        Expanded(
          child: FutureBuilder<DockerJson>(
            future: _records,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CircularProgressIndicator());
              }
              if (snapshot.hasError) {
                return Center(
                  child: Wrap(
                    spacing: 8,
                    children: [
                      Text(dockerErrorText(l, snapshot.error!)),
                      GlassButton(label: l.dockerRetry, onPressed: refresh),
                    ],
                  ),
                );
              }
              final data = snapshot.requireData, items = (data['items'] as List).cast<DockerJson>();
              final estimate = data['reclaimable'] as int?;
              final unused = items.where((r) => r['inUse'] == false).length;
              final query = widget.query.trim().toLowerCase();
              final rows = items
                  .where(
                    (r) => [
                      l.dockerBuildCache,
                      r['id'],
                      r['type'],
                      r['description'],
                      r['inUse'] == true ? l.dockerImageUsed : l.dockerImageUnused,
                    ].whereType<String>().any((s) => s.toLowerCase().contains(query)),
                  )
                  .toList();

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Wrap(
                      spacing: 12,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(l.dockerCacheUnusedCount(unused)),
                        if (estimate != null) Text(l.dockerReclaimable(formatBytes(l, estimate))),
                        GlassButton(
                          key: const ValueKey('docker-cache-clean'),
                          label: l.dockerCacheClean,
                          icon: Icons.delete_outline,
                          style: GlassButtonStyle.destructiveQuiet,
                          onPressed: _cleaning || unused == 0 ? null : () => _prune(unused, estimate),
                        ),
                        if (_cleaning)
                          const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      ],
                    ),
                  ),
                  Expanded(
                    child: rows.isEmpty
                        ? Center(child: Text(items.isEmpty ? l.dockerCacheEmpty : l.dockerNoMatches))
                        : ListView.separated(
                            itemCount: rows.length,
                            separatorBuilder: (_, _) => const Divider(height: 1),
                            itemBuilder: (context, i) {
                              final r = rows[i], id = r['id'] as String;
                              final description = r['description'] as String?;
                              return Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    SelectableText(
                                      description == null || description.isEmpty ? id : description,
                                      style: t.typography.bodyEmph,
                                    ),
                                    Text(
                                      [
                                        if (description != null && description.isNotEmpty) id,
                                        if (r['type'] case final String type) type,
                                        if (r['bytes'] case final int bytes) formatBytes(l, bytes),
                                        r['inUse'] == true ? l.dockerImageUsed : l.dockerImageUnused,
                                      ].join(' · '),
                                      style: t.typography.caption.copyWith(color: t.secondaryLabel),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, t = GlassTokens.of(context);
    if (_details) return _cacheView(context);
    final caption = t.typography.caption.copyWith(color: t.secondaryLabel);
    final query = widget.query.trim().toLowerCase();
    final categories = [
      ('images', l.kubeImages, Icons.layers_outlined),
      ('containers', l.dockerStandalone, Icons.view_in_ar_outlined),
      ('volumes', l.dockerVolumes, Icons.storage_outlined),
      ('cache', l.dockerBuildCache, Icons.build_outlined),
    ].where((entry) => entry.$2.toLowerCase().contains(query)).toList();
    return FutureBuilder<DockerJson>(
      future: _data,
      builder: (context, snapshot) {
        if (snapshot.hasError) return Center(child: Text(dockerErrorText(l, snapshot.error!)));
        final data = snapshot.data?.cast<String, DockerJson>();
        if (data == null) return const Center(child: CircularProgressIndicator());
        if (categories.isEmpty) return Center(child: Text(l.dockerNoMatches));
        return LayoutBuilder(
          builder: (context, constraints) {
            const gap = 8.0;
            final columns = ((constraints.maxWidth + gap) / (MediaQuery.textScalerOf(context).scale(205) + gap))
                .floor()
                .clamp(1, 4);
            final width = (constraints.maxWidth - (columns - 1) * gap) / columns;
            return SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final (key, name, icon) in categories)
                    SizedBox(
                      width: width,
                      child: ContentSurface(
                        key: ValueKey('docker-usage-$key'),
                        kind: ContentSurfaceKind.inset,
                        padding: EdgeInsets.zero,
                        child: InkWell(
                          onTap: key == 'cache' ? _openCache : null,
                          borderRadius: BorderRadius.circular(t.radii.md),
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(icon, size: 15, color: t.secondaryLabel),
                                    const SizedBox(width: 6),
                                    Expanded(child: Text(name, style: t.typography.callout)),
                                    if (key == 'cache') Icon(Icons.chevron_right, size: 18, color: t.secondaryLabel),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Text(switch (data[key]?['bytes']) {
                                  final int bytes => formatBytes(l, bytes),
                                  _ => '—',
                                }, style: t.typography.title2),
                                if (data[key]?['count'] case final int count)
                                  Text(l.dockerObjectsCount(count), style: caption),
                                if (data[key]?['reclaimable'] case final int bytes)
                                  Text(l.dockerReclaimable(formatBytes(l, bytes)), style: caption),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class DockerEventJournal extends StatefulWidget {
  const DockerEventJournal({required this.service, required this.sessionId, required this.query, super.key});
  final DockerObservationService service;
  final String sessionId;
  final String query;

  @override
  State<DockerEventJournal> createState() => DockerEventJournalState();
}

class DockerEventJournalState extends State<DockerEventJournal> {
  List<DockerJson>? _events;
  Object? _error;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    refresh();
  }

  Future<void> refresh() async {
    if (_loading) return;
    _loading = true;
    try {
      final events = await widget.service.recentEvents(widget.sessionId);
      if (mounted) {
        setState(() {
          _events = events;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      _loading = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, t = GlassTokens.of(context);
    final data = _events;
    final failure = _error;
    if (data == null) {
      return Center(child: failure == null ? const CircularProgressIndicator() : Text(dockerErrorText(l, failure)));
    }
    final caption = t.typography.caption.copyWith(color: t.secondaryLabel, fontSize: 11);
    final query = widget.query.trim().toLowerCase();
    final dateFormat = DateFormat.yMd(l.localeName).add_Hms();
    String label(String action) => l.dockerLifecycleAction(action.replaceFirst('health_status: ', ''));
    final rows = data
        .where(
          (e) =>
              query.isEmpty ||
              [
                e['name'],
                e['id'],
                e['action'],
                label(e['action'] as String),
              ].whereType<String>().any((s) => s.toLowerCase().contains(query)),
        )
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(l.dockerRecentLifecycle, style: caption),
        ),
        if (failure != null)
          Text(dockerErrorText(l, failure), style: t.typography.caption.copyWith(color: t.palette.danger)),
        Expanded(
          child: rows.isEmpty
              ? Center(child: Text(query.isEmpty ? l.dockerJournalEmpty : l.dockerNoMatches))
              : ListView.separated(
                  itemCount: rows.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 4),
                  itemBuilder: (context, index) {
                    final e = rows[index], action = e['action'] as String;
                    final name = e['name'] as String?, id = e['id'] as String? ?? '';
                    final exitCode = e['exitCode'] as int?;
                    final time = DateTime.fromMillisecondsSinceEpoch(e['timeMs'] as int);
                    return ContentSurface(
                      kind: ContentSurfaceKind.inset,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                      child: Row(
                        children: [
                          Icon(
                            switch (action) {
                              'start' || 'unpause' => Icons.play_arrow_rounded,
                              'restart' => Icons.restart_alt,
                              'die' || 'stop' || 'kill' => Icons.stop_outlined,
                              'destroy' => Icons.delete_outline,
                              'oom' => Icons.warning_amber_rounded,
                              _ => Icons.history_rounded,
                            },
                            size: 15,
                            color: action == 'oom' || (exitCode != null && exitCode != 0)
                                ? t.palette.danger
                                : t.secondaryLabel,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Wrap(
                              spacing: 12,
                              runSpacing: 2,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  name?.isNotEmpty == true ? name! : id,
                                  style: t.typography.bodyEmph.copyWith(fontSize: 12),
                                ),
                                Text(label(action), style: t.typography.callout),
                                if (exitCode != null) Text(l.dockerKubeExitCode(exitCode), style: caption),
                                Text(dateFormat.format(time), style: caption),
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
