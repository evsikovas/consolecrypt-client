import 'package:consolecrypt/app/theme/glass_tokens.dart';
import 'package:material_ui/material_ui.dart';

/// The same bounded content can be hosted in the app workspace or a secondary dialog.
class AutomationWorkspacePanel extends StatelessWidget {
  const AutomationWorkspacePanel({
    super.key,
    required this.title,
    required this.content,
    required this.actions,
    this.embedded = false,
  });
  final Widget title, content;
  final List<Widget> actions;
  final bool embedded;
  @override
  Widget build(BuildContext context) {
    if (!embedded) {
      final body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: content),
          if (actions.isNotEmpty) const Divider(height: 1),
        ],
      );
      return AlertDialog(
        title: title,
        content: SizedBox(width: 760, height: MediaQuery.sizeOf(context).height * .65, child: body),
        actions: actions,
      );
    }
    final surfaces = GlassTokens.of(context).surfaces;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
          child: DefaultTextStyle(style: Theme.of(context).textTheme.titleLarge!, child: title),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            // Keep scrolling ink inside the viewport, including during overscroll.
            child: Material(type: MaterialType.transparency, clipBehavior: Clip.hardEdge, child: content),
          ),
        ),
        if (actions.isNotEmpty)
          Material(
            key: const ValueKey('automation-workspace-footer'),
            color: surfaces.contentSolid,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Divider(height: 1, color: surfaces.separator),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  child: Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.end, children: actions),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
