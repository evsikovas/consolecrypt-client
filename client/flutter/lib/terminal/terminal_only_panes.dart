import 'dart:math' as math;

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/terminal.dart';
import 'package:consolecrypt/terminal/terminal_pane.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:material_ui/material_ui.dart';

/// Each branch divides the space formerly occupied by one local shell.
class TerminalOnlyPanes extends StatelessWidget {
  const TerminalOnlyPanes({super.key, required this.host, required this.controller, required this.foreground});

  final TerminalTab host;
  final TerminalTabsController controller;
  final Color foreground;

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
        case TerminalPanePair(:final axis, :final first, :final second):
          final horizontal = axis == Axis.horizontal;
          final extent = horizontal ? size.width : size.height;
          final gap = math.min(GlassSpacing.s4, extent);
          final available = extent - gap;
          final firstMinimum = preferredExtent(first, axis);
          final secondMinimum = preferredExtent(second, axis);
          final preferredTotal = firstMinimum + secondMinimum;
          final firstExtent = available >= preferredTotal
              ? (available / 2).clamp(firstMinimum, available - secondMinimum).toDouble()
              : available * firstMinimum / preferredTotal;
          Size childSize(double length) => horizontal ? Size(length, size.height) : Size(size.width, length);

          final firstSize = childSize(firstExtent);
          return Flex(
            direction: axis,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            textDirection: TextDirection.ltr,
            children: [
              SizedBox.fromSize(size: firstSize, child: buildNode(first, firstSize)),
              SizedBox.square(dimension: gap),
              Expanded(child: buildNode(second, childSize(available - firstExtent))),
            ],
          );
        case TerminalPaneLeaf(:final tab):
          final active = identical(tab, host.focused);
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
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (tab.encodingRejected) Text(l.terminalEncodingError),
                          if (tab.state == SessionConnectionState.connecting) const LinearProgressIndicator(),
                          Expanded(
                            child: TerminalPane(
                              key: ValueKey((tab.sessionId, tab.renderGeneration)),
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
