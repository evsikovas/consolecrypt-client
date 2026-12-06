import 'package:consolecrypt/core/glass/glass.dart';
import 'package:material_ui/material_ui.dart';

/// A full-width action. Independent controls (e.g. help or dismiss) are siblings.
class ActionListRow extends StatelessWidget {
  const ActionListRow({super.key, required this.title, required this.onPressed, this.subtitle, this.selected});

  final String title;
  final String? subtitle;
  final bool? selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    final shape = GlassRadii.shape(tokens.radii.md);
    final chosen = selected == true;
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: selected != null,
      child: OutlinedButton(
        onPressed: onPressed,
        style: ButtonStyle(
          shape: WidgetStatePropertyAll(shape),
          padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) return BorderSide(color: tokens.focusRingColor, width: 2);
            if (chosen || states.contains(WidgetState.pressed)) return BorderSide(color: tokens.palette.accent);
            return BorderSide(
              color: states.contains(WidgetState.hovered) ? tokens.secondaryLabel : tokens.surfaces.separator,
            );
          }),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.pressed)) return tokens.surfaces.fillPressed;
            if (chosen) return tokens.rowSelection;
            return states.contains(WidgetState.hovered) ? tokens.surfaces.fillHover : Colors.transparent;
          }),
          overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: tokens.typography.body),
                  if (subtitle case final detail?) ...[
                    const SizedBox(height: 2),
                    Text(detail, style: tokens.typography.callout.copyWith(color: tokens.secondaryLabel)),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (selected == null)
              Icon(Icons.chevron_right_rounded, size: 18, color: tokens.secondaryLabel)
            else
              Icon(
                chosen ? Icons.radio_button_checked : Icons.radio_button_off,
                size: 18,
                color: chosen ? tokens.palette.accent : tokens.secondaryLabel,
              ),
          ],
        ),
      ),
    );
  }
}
