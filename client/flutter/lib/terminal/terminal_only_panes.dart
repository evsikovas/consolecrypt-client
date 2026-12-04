import 'dart:async';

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

    Widget buildNode(TerminalPaneLayout node) {
      switch (node) {
        case TerminalPanePair(:final axis, :final first, :final second):
          return Flex(
            direction: axis,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            textDirection: TextDirection.ltr,
            children: [
              Expanded(child: buildNode(first)),
              const SizedBox.square(dimension: GlassSpacing.s4),
              Expanded(child: buildNode(second)),
            ],
          );
        case TerminalPaneLeaf(:final tab):
          final active = identical(tab, host.focused);
          return Listener(
            key: GlobalObjectKey(tab),
            behavior: HitTestBehavior.translucent,
            onPointerDown: (_) => controller.focusPane(tab),
            child: DecoratedBox(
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
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (multiple)
                      SizedBox(
                        height: GlassSizes.tab,
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                tab.displayTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: tokens.typography.caption.copyWith(
                                  color: foreground.withValues(alpha: active ? .85 : .6),
                                ),
                              ),
                            ),
                            GlassIconButton(
                              key: ValueKey('terminal-only-close-${tab.sessionId.value}'),
                              icon: Icons.close_rounded,
                              tooltip: l.terminalClosePane,
                              size: GlassSizes.tab,
                              iconSize: GlassSizes.iconRow,
                              style: GlassIconButtonStyle.plain,
                              onPressed: () => unawaited(controller.close(tab)),
                            ),
                          ],
                        ),
                      ),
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
          );
      }
    }

    return buildNode(host.paneLayout ?? TerminalPaneLeaf(host));
  }
}
