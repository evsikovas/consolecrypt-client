import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:material_ui/material_ui.dart';

/// Shows the layout that pressing the button will switch to.
class ViewModeToggle extends StatelessWidget {
  const ViewModeToggle({
    required this.compact,
    required this.onPressed,
    this.compactLabel,
    this.detailedLabel,
    super.key,
  });

  final bool compact;
  final VoidCallback onPressed;
  final String? compactLabel;
  final String? detailedLabel;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return GlassIconButton(
      selected: compact,
      style: GlassIconButtonStyle.plain,
      icon: compact ? Icons.view_agenda_outlined : Icons.view_headline_rounded,
      tooltip: compact ? (detailedLabel ?? l.monitorDetailed) : (compactLabel ?? l.monitorMinimal),
      onPressed: onPressed,
    );
  }
}
