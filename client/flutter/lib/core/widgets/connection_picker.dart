import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

class ConnectionDensityButton extends ConsumerWidget {
  const ConnectionDensityButton(this.section, {super.key});
  final String section;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final compact = ref.watch(localSettingsProvider).value?.compactConnectionLists.contains(section) ?? false;
    return GlassIconButton(
      key: ValueKey('$section-density'),
      selected: compact,
      style: GlassIconButtonStyle.plain,
      icon: compact ? Icons.view_agenda_outlined : Icons.view_headline_rounded,
      tooltip: compact ? context.l10n.monitorDetailed : context.l10n.monitorMinimal,
      onPressed: () async {
        final service = ref.read(settingsServiceProvider);
        final settings = service.currentLocal;
        final sections = {...settings.compactConnectionLists};
        if (!sections.remove(section)) sections.add(section);
        try {
          await service.updateLocal(settings.copyWith(compactConnectionLists: sections));
        } catch (_) {
          if (context.mounted) showSnack(context, context.l10n.dbFailed, error: true);
        }
      },
    );
  }
}

class ConnectionPicker extends ConsumerWidget {
  const ConnectionPicker({
    required this.section,
    required this.title,
    required this.onNew,
    required this.onSearch,
    required this.count,
    required this.empty,
    required this.itemBuilder,
    super.key,
  });
  final String section, title, empty;
  final VoidCallback? onNew;
  final ValueChanged<String> onSearch;
  final int count;
  final Widget Function(BuildContext, int, bool) itemBuilder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final compact = ref.watch(localSettingsProvider).value?.compactConnectionLists.contains(section) ?? false;
    return PageScaffold(
      title: title,
      actions: [
        GlassButton(key: ValueKey('$section-new'), label: l.shellNewConnection, icon: Icons.add, onPressed: onNew),
      ],
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 320),
                    child: GlassField(search: true, placeholder: l.commonSearch, onChanged: onSearch),
                  ),
                ),
              ),
              ConnectionDensityButton(section),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: ContentList(
              itemCount: count == 0 ? 1 : count,
              itemBuilder: (context, i) => count == 0
                  ? Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(empty, style: GlassTokens.of(context).typography.callout),
                    )
                  : Padding(padding: const EdgeInsets.symmetric(vertical: 3), child: itemBuilder(context, i, compact)),
            ),
          ),
        ],
      ),
    );
  }
}

class SavedConnectionRow extends StatelessWidget {
  const SavedConnectionRow({
    required this.name,
    required this.detail,
    required this.icon,
    required this.compact,
    required this.onOpen,
    required this.menu,
    this.open = false,
    this.busy = false,
    super.key,
  });
  final String name, detail;
  final IconData icon;
  final bool compact, open, busy;
  final VoidCallback? onOpen;
  final Widget menu;
  @override
  Widget build(BuildContext context) {
    final t = GlassTokens.of(context), l = context.l10n;
    return GlassInteractive(
      semanticLabel: '$name, $detail',
      onPressed: onOpen,
      builder: (context, state) => GlassFocusRing(
        visible: state.focusVisible,
        shape: GlassRadii.shape(t.radii.row),
        child: DecoratedBox(
          decoration: ShapeDecoration(
            shape: GlassRadii.shape(t.radii.row),
            color: state.hovered ? t.surfaces.fillHover : Colors.transparent,
          ),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 10, vertical: compact ? 2 : 8),
            child: LayoutBuilder(
              builder: (context, bounds) => Row(
                children: [
                  Icon(icon, color: t.palette.accent, size: compact ? 18 : 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: t.typography.bodyEmph,
                              ),
                            ),
                            if (open)
                              Padding(
                                padding: const EdgeInsetsDirectional.only(start: 6),
                                child: Icon(
                                  Icons.link,
                                  size: 14,
                                  color: t.palette.success,
                                  semanticLabel: l.queuesConnected,
                                ),
                              ),
                          ],
                        ),
                        if (!compact)
                          Text(
                            detail,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.typography.caption.copyWith(color: t.secondaryLabel),
                          ),
                      ],
                    ),
                  ),
                  if (busy)
                    const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  else if (compact || bounds.maxWidth < 440)
                    GlassIconButton(
                      icon: Icons.play_arrow_rounded,
                      tooltip: l.commonConnect,
                      onPressed: onOpen,
                      style: GlassIconButtonStyle.plain,
                    )
                  else
                    GlassButton.prominent(label: l.commonConnect, icon: Icons.play_arrow_rounded, onPressed: onOpen),
                  menu,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
