import 'dart:math' as math;

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/terminal.dart';
import 'package:consolecrypt/terminal/terminal_pane.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:material_ui/material_ui.dart';

/// Each split divides only the focused session, in either terminal.
class TerminalSplitPanes extends StatelessWidget {
  const TerminalSplitPanes({
    super.key,
    required this.host,
    required this.controller,
    required this.foreground,
    this.current = true,
    this.sessionBuilder,
  });

  final TerminalTab host;
  final TerminalTabsController controller;
  final Color foreground;
  final bool current;
  final Widget Function(TerminalTab tab, bool active)? sessionBuilder;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final tokens = GlassTokens.of(context);
    final multiple = host.panes.isNotEmpty;

    // Bisect the focused pane as usual, giving a crowded branch enough space
    // for its terminal rows and close buttons when it is split repeatedly.
    double preferredExtent(TerminalPaneLayout node, Axis direction) => switch (node) {
      TerminalPaneLeaf() => direction == Axis.horizontal ? 128 : 72,
      TerminalPanePair(:final axis, :final first, :final second) =>
        axis == direction
            ? preferredExtent(first, direction) + GlassSpacing.s4 + preferredExtent(second, direction)
            : math.max(preferredExtent(first, direction), preferredExtent(second, direction)),
    };

    Widget buildNode(TerminalPaneLayout node, Size size) {
      switch (node) {
        case final TerminalPanePair pair:
          final TerminalPanePair(:axis, :first, :second) = pair;
          final horizontal = axis == Axis.horizontal;
          final extent = horizontal ? size.width : size.height;
          final gap = math.min(GlassSpacing.s4, extent);
          final available = extent - gap;
          final firstMinimum = preferredExtent(first, axis);
          final secondMinimum = preferredExtent(second, axis);
          final preferredTotal = firstMinimum + secondMinimum;
          final preferredFirst = available >= preferredTotal
              ? (available / 2).clamp(firstMinimum, available - secondMinimum)
              : available * firstMinimum / preferredTotal;
          final scale = math.min(1.0, available / preferredTotal);
          // Dragging may shrink a branch past its comfortable width, but
          // always leave space for the shells on both sides of the divider.
          final firstExtent = pair.fraction == null
              ? preferredFirst.toDouble()
              : (available * pair.fraction!)
                    .clamp(firstMinimum * scale * .65, available - secondMinimum * scale * .65)
                    .toDouble();
          Size childSize(double length) => horizontal ? Size(length, size.height) : Size(size.width, length);

          final firstSize = childSize(firstExtent);
          return Flex(
            direction: axis,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            textDirection: TextDirection.ltr,
            children: [
              SizedBox.fromSize(size: firstSize, child: buildNode(first, firstSize)),
              MouseRegion(
                cursor: horizontal ? SystemMouseCursors.resizeColumn : SystemMouseCursors.resizeRow,
                child: GestureDetector(
                  key: ObjectKey(pair),
                  behavior: HitTestBehavior.opaque,
                  onPanUpdate: (event) {
                    if (available == 0) return;
                    final delta = horizontal ? event.delta.dx : event.delta.dy;
                    controller.resizeSplit(pair, (firstExtent + delta) / available);
                  },
                  child: SizedBox.square(dimension: gap),
                ),
              ),
              Expanded(child: buildNode(second, childSize(available - firstExtent))),
            ],
          );
        case TerminalPaneLeaf(:final tab):
          final active = current && identical(tab, host.focused);
          return DecoratedBox(
            key: GlobalObjectKey(tab),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(GlassSpacing.s8),
              border: multiple
                  ? Border.all(
                      color: active ? tokens.palette.accent.withValues(alpha: .6) : foreground.withValues(alpha: .16),
                    )
                  : null,
            ),
            child: Padding(
              padding: EdgeInsets.all(multiple ? GlassSpacing.s4 : 0),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Listener(
                    behavior: HitTestBehavior.translucent,
                    onPointerDown: (_) => controller.focusPane(tab),
                    child: Padding(
                      padding: EdgeInsetsDirectional.only(end: multiple ? GlassSizes.tab : 0),
                      child:
                          sessionBuilder?.call(tab, active) ??
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (tab.encodingRejected) Text(l.terminalEncodingError),
                              if (tab.state == SessionConnectionState.connecting) const LinearProgressIndicator(),
                              Expanded(
                                child: TerminalPane(
                                  key: ValueKey((tab.sessionId, tab.renderGeneration)),
                                  surfacePaintsBackground: true,
                                  tab: tab,
                                  active: active,
                                ),
                              ),
                              if (tab.state == SessionConnectionState.disconnected)
                                Text(tab.exited ? l.terminalOnlyShellExited : l.terminalOnlyShellError),
                            ],
                          ),
                    ),
                  ),
                  if (multiple)
                    PositionedDirectional(
                      top: 0,
                      end: 0,
                      child: GlassIconButton(
                        key: ValueKey('terminal-only-close-${tab.sessionId.value}'),
                        tooltip: l.terminalClosePane,
                        icon: Icons.close_rounded,
                        size: GlassSizes.tab,
                        iconSize: GlassSizes.iconRow,
                        style: GlassIconButtonStyle.plain,
                        onPressed: () => controller.close(tab),
                      ),
                    ),
                ],
              ),
            ),
          );
      }
    }

    return LayoutBuilder(builder: (_, bounds) => buildNode(host.paneLayout ?? TerminalPaneLeaf(host), bounds.biggest));
  }
}

Iterable<Widget> terminalSplitButtons(
  BuildContext context,
  TerminalTab? active,
  ValueChanged<Axis> onSplit, {
  bool busy = false,
}) {
  final l = context.l10n;
  final full = (active?.owner ?? active)?.allPanes.length == TerminalTabsController.maxPanes;
  Widget splitButton(Axis axis, String label) => IconButton(
    key: ValueKey('terminal-only-split-${axis.name}'),
    constraints: const BoxConstraints.tightFor(width: GlassSizes.tab, height: GlassSizes.tab),
    padding: EdgeInsets.zero,
    icon: Builder(
      builder: (context) {
        final ink = IconTheme.of(context).color ?? Theme.of(context).colorScheme.onSurface;
        return Container(
          width: 16,
          height: 12,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            border: Border.all(color: ink, width: 1.4),
            borderRadius: BorderRadius.circular(2),
          ),
          child: SizedBox(
            width: axis == Axis.horizontal ? 1.4 : double.infinity,
            height: axis == Axis.vertical ? 1.4 : double.infinity,
            child: ColoredBox(color: ink),
          ),
        );
      },
    ),
    tooltip: full ? '$label · ${l.terminalSplitFull(TerminalTabsController.maxPanes)}' : label,
    onPressed: active == null || full || busy ? null : () => onSplit(axis),
  );
  return [splitButton(Axis.horizontal, l.terminalSplitRight), splitButton(Axis.vertical, l.terminalSplitDown)];
}
