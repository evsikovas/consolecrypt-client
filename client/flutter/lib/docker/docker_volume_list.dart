import 'dart:async';

import 'package:consolecrypt/app/tool_icons.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/docker/docker_format.dart';
import 'package:consolecrypt/docker/docker_host_path.dart';
import 'package:consolecrypt/docker/docker_providers.dart';
import 'package:consolecrypt/docker/docker_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

/// Engine volumes grouped by compose project (unlabelled ones last), each
/// with its driver, mount point and the containers that use it.
class DockerVolumeList extends ConsumerStatefulWidget {
  const DockerVolumeList({required this.service, required this.session, this.query = '', super.key});
  final DockerService service;
  final DockerSessionInfo session;
  final String query;
  @override
  ConsumerState<DockerVolumeList> createState() => DockerVolumeListState();
}

class DockerVolumeListState extends ConsumerState<DockerVolumeList> {
  late final _scope = ref.read(dockerScopeProvider);
  List<DockerVolume>? _volumes;
  Object? _error;
  int _generation = 0;
  final _selected = <String>{};
  bool _deleting = false;
  bool _current(String session) =>
      mounted && widget.session.id == session && identical(_scope, ref.read(dockerScopeProvider));

  @override
  void didUpdateWidget(DockerVolumeList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.query != widget.query) _selected.clear();
    if (oldWidget.session.id != widget.session.id) {
      _selected.clear();
      _volumes = null;
      _error = null;
      unawaited(refresh());
    }
  }

  Future<void> _delete(List<DockerVolume> targets) async {
    if (_deleting || targets.isEmpty) return;
    final l = context.l10n, session = widget.session.id, host = widget.session.hostName;
    setState(() => _deleting = true);
    try {
      final confirmed = await showAppDialog<bool>(
        context,
        builder: (ctx) => GlassDialog(
          title: l.dockerImageDeleteSelected(targets.length),
          icon: Icons.delete_outline,
          iconTone: GlassTone.danger,
          content: SingleChildScrollView(
            child: Text(['$host\n${l.dockerRemovalVolumeWarning}', ...targets.map((v) => v.name)].join('\n')),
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
            label: l.commonDelete,
            onPressed: () => closeDialog(ctx, true),
          ),
        ),
      );
      if (confirmed != true || !_current(session)) return;
      final issues = <String>[];
      for (final v in targets) {
        if (!_current(session)) return;
        try {
          if (!await widget.service.removeVolume(session, v)) issues.add('${v.name} — ${l.dockerRemovalInUse}');
        } catch (error) {
          issues.add('${v.name} — ${dockerErrorText(l, error)}');
        }
      }
      if (!_current(session)) return;
      _selected.clear();
      await refresh();
      if (!mounted || !_current(session) || issues.isEmpty) return;
      await showAppDialog<void>(
        context,
        builder: (ctx) => GlassDialog(
          title: l.dockerImageRetained,
          content: SingleChildScrollView(child: SelectableText(issues.join('\n'))),
          primaryAction: GlassButton(label: l.commonClose, onPressed: () => closeDialog<void>(ctx)),
        ),
      );
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(refresh());
  }

  Future<void> refresh() async {
    final generation = ++_generation;
    try {
      final volumes = await widget.service.volumes(widget.session.id);
      if (mounted && generation == _generation && identical(_scope, ref.read(dockerScopeProvider))) {
        setState(() {
          _selected.retainAll(volumes.where((v) => v.usedBy.isEmpty).map((v) => v.identity));
          _volumes = volumes;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted && generation == _generation) setState(() => _error = error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final tokens = GlassTokens.of(context);
    final volumes = _volumes;
    if (_error != null) {
      return Center(
        child: InfoBanner(
          key: const ValueKey('docker-volumes-error'),
          tone: BannerTone.danger,
          message: l.dockerRequestFailed,
          action: GlassButton(label: l.dockerRetry, onPressed: refresh),
        ),
      );
    }
    if (volumes == null) return const Center(child: CircularProgressIndicator());
    final needle = widget.query.trim().toLowerCase();
    final visible = [
      for (final volume in volumes)
        if (needle.isEmpty ||
            volume.name.toLowerCase().contains(needle) ||
            volume.usedBy.any((name) => name.toLowerCase().contains(needle)))
          volume,
    ];
    if (visible.isEmpty) {
      return EmptyState(
        key: const ValueKey('docker-no-volumes'),
        icon: Icons.storage_rounded,
        title: volumes.isEmpty ? l.dockerNoVolumes : l.dockerNoMatches,
      );
    }
    final eligible = visible.where((v) => v.usedBy.isEmpty && v.identity.isNotEmpty).toList();
    final selected = eligible.where((v) => _selected.contains(v.identity)).toList();
    final groups = <String?, List<DockerVolume>>{};
    for (final volume in visible) {
      groups.putIfAbsent(volume.composeProject, () => []).add(volume);
    }
    final keys = groups.keys.toList()..sort((a, b) => a == null ? 1 : (b == null ? -1 : a.compareTo(b)));
    final mono = tokens.typography.mono.copyWith(fontSize: 12, color: tokens.secondaryLabel);
    final toolbar = Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        GlassIconButton(
          icon: Icons.select_all_rounded,
          tooltip: l.dockerVolumeSelectUnused,
          onPressed: eligible.isEmpty || _deleting
              ? null
              : () => setState(() {
                  if (selected.length == eligible.length) {
                    _selected.clear();
                  } else {
                    _selected.addAll(eligible.map((v) => v.identity));
                  }
                }),
        ),
        if (selected.isNotEmpty)
          GlassButton(
            label: l.dockerImageDeleteSelected(selected.length),
            icon: Icons.delete_outline,
            onPressed: _deleting ? null : () => _delete(selected),
          ),
      ],
    );
    final list = ListView(
      key: const ValueKey('docker-volumes'),
      padding: const EdgeInsets.only(bottom: GlassSpacing.s12),
      children: [
        for (final key in keys)
          Padding(
            padding: const EdgeInsets.only(bottom: GlassSpacing.s8),
            child: DecoratedBox(
              key: ValueKey('docker-volume-block-${key ?? ''}'),
              decoration: ShapeDecoration(
                color: tokens.surfaces.fillField,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(tokens.radii.card),
                  side: BorderSide(color: tokens.surfaces.hairlineCard),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.all(GlassSpacing.s8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 2, 4, 6),
                      child: Row(
                        children: [
                          Icon(
                            key == null ? Icons.storage_rounded : Icons.layers_outlined,
                            size: 16,
                            color: tokens.secondaryLabel,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              key ?? l.dockerVolumesOther,
                              style: tokens.typography.bodyEmph.copyWith(color: tokens.palette.label),
                            ),
                          ),
                          Text(
                            l.dockerVolumeCount(groups[key]!.length),
                            style: tokens.typography.caption.copyWith(color: tokens.secondaryLabel),
                          ),
                        ],
                      ),
                    ),
                    for (final volume in groups[key]!)
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Checkbox(
                            key: ValueKey('docker-volume-select-${volume.name}'),
                            semanticLabel: volume.name,
                            value: _selected.contains(volume.identity),
                            onChanged: volume.usedBy.isNotEmpty || volume.identity.isEmpty || _deleting
                                ? null
                                : (v) => setState(() {
                                    if (v == true) {
                                      _selected.add(volume.identity);
                                    } else {
                                      _selected.remove(volume.identity);
                                    }
                                  }),
                          ),
                          Expanded(
                            child: Padding(
                              key: ValueKey('docker-volume-${volume.name}'),
                              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SelectableText(
                                    volume.name,
                                    style: tokens.typography.bodyEmph.copyWith(color: tokens.palette.label),
                                  ),
                                  const SizedBox(height: 2),
                                  Row(
                                    children: [
                                      if (volume.driver.isNotEmpty) Text('${volume.driver} · ', style: mono),
                                      Flexible(
                                        child: DockerHostPathLink(
                                          session: widget.session,
                                          path: volume.mountpoint,
                                          volume: true,
                                          style: mono,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    children: [
                                      if (volume.usedBy.isEmpty)
                                        GlassBadge(label: l.dockerVolumeUnused, tone: GlassTone.neutral, dense: true)
                                      else
                                        for (final name in volume.usedBy)
                                          GlassBadge(
                                            label: name,
                                            tone: GlassTone.info,
                                            icon: ToolIcons.docker,
                                            dense: true,
                                          ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        toolbar,
        Expanded(child: list),
      ],
    );
  }
}
