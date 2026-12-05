import 'dart:async';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:material_ui/material_ui.dart';

typedef SettingsSearchArea = ({GlobalKey root, String title});
typedef _Match = ({String label, String section, Element? target, int area});

/// Single source of the search label for custom controls without a standard
/// title, such as a keyboard shortcut row.
class SettingsSearchLabel extends StatelessWidget {
  const SettingsSearchLabel({required this.label, required this.child, super.key});
  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}

class SettingsSearchField extends StatefulWidget {
  const SettingsSearchField({required this.areas, this.onReveal, super.key});
  final List<SettingsSearchArea> areas;
  final void Function(int area, BuildContext target)? onReveal;

  @override
  State<SettingsSearchField> createState() => _SettingsSearchFieldState();
}

class _SettingsSearchFieldState extends State<SettingsSearchField> {
  final _query = TextEditingController();
  final _focus = FocusNode();

  @override
  void dispose() {
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  Iterable<_Match> _matches(TextEditingValue value) {
    String normalize(String s) => s.toLowerCase().replaceAll('ё', 'е');
    final query = normalize(value.text.trim());
    if (query.isEmpty) return const [];
    final words = query.split(RegExp(r'\s+'));
    final results = <(String, String), _Match>{};
    void visit(Element e, int area, String section) {
      final w = e.widget;
      if (w is SectionCard) section = w.title;
      final label = switch (w) {
        SectionCard(:final title) => title,
        SettingsSearchLabel(:final label) || LabeledValue(:final label) || GlassButton(:final label) => label,
        CheckboxListTile(title: Text(:final data)) ||
        SwitchListTile(title: Text(:final data)) ||
        ExpansionTile(title: Text(:final data)) => data,
        GlassSelect(:final semanticLabel) || GlassSegmented(:final semanticLabel) => semanticLabel,
        InputDecorator(:final decoration) => decoration.labelText,
        _ => null,
      };
      if (label != null && label.isNotEmpty && words.every(normalize('$section $label').contains)) {
        results.putIfAbsent((section, label), () => (label: label, section: section, target: e, area: area));
      }
      // Never index profile/team/provider names, text input values, or
      // dropdown options. Search only the labels of settings controls.
      if (w is ListTile ||
          w is Text ||
          w is EditableText ||
          w is GlassButton ||
          w is SettingsSearchLabel ||
          w is GlassSelect ||
          w is GlassSegmented ||
          w is InputDecorator ||
          w is CheckboxListTile ||
          w is SwitchListTile) {
        return;
      }
      e.visitChildElements((child) => visit(child, area, section));
    }

    for (final (i, area) in widget.areas.indexed) {
      final root = area.root.currentContext;
      if (root is Element) visit(root, i, area.title);
    }
    if (results.isEmpty) return [(label: value.text, section: '', target: null, area: -1)];
    return results.values;
  }

  void _reveal(_Match hit) {
    final target = hit.target;
    if (target == null || !target.mounted) return;
    _query.clear();
    _focus.unfocus();
    widget.onReveal?.call(hit.area, target);
    SectionCard.expand(target);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!target.mounted) return;
      final render = target.findRenderObject();
      if (render != null) {
        unawaited(Scrollable.maybeOf(target, axis: Axis.vertical)?.position.ensureVisible(render, alignment: .23));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final tokens = GlassTokens.of(context);
    return SizedBox(
      width: 288,
      child: LayoutBuilder(
        builder: (context, bounds) => RawAutocomplete<_Match>(
          textEditingController: _query,
          focusNode: _focus,
          displayStringForOption: (hit) => hit.label,
          optionsBuilder: _matches,
          onSelected: _reveal,
          fieldViewBuilder: (_, controller, focus, submit) => ValueListenableBuilder<TextEditingValue>(
            valueListenable: controller,
            builder: (_, value, _) => GlassField(
              fieldKey: const ValueKey('settings-search'),
              controller: controller,
              focusNode: focus,
              placeholder: l.settingsSearchHint,
              semanticLabel: l.settingsSearchHint,
              leadingIcon: Icons.search_rounded,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => submit(),
              trailing: value.text.isEmpty
                  ? null
                  : GlassIconButton(
                      tooltip: l.sftpSearchClear,
                      icon: Icons.close_rounded,
                      size: 22,
                      iconSize: 14,
                      style: GlassIconButtonStyle.plain,
                      onPressed: () {
                        controller.clear();
                        focus.requestFocus();
                      },
                    ),
            ),
          ),
          optionsViewBuilder: (context, select, options) {
            final highlighted = AutocompleteHighlightedOption.of(context);
            return Align(
              alignment: AlignmentDirectional.topStart,
              child: Container(
                width: bounds.maxWidth,
                constraints: const BoxConstraints(maxHeight: 248),
                margin: const EdgeInsets.only(top: GlassSpacing.s4),
                child: Material(
                  color: tokens.surfaces.paper,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(tokens.radii.md),
                    side: BorderSide(color: tokens.surfaces.hairlineCard),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: SingleChildScrollView(
                    primary: false,
                    padding: const EdgeInsets.all(GlassSpacing.s4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final (i, hit) in options.indexed)
                          if (hit.target == null)
                            Padding(
                              padding: const EdgeInsets.all(GlassSpacing.s8),
                              child: Text(l.settingsSearchEmpty, style: tokens.typography.callout),
                            )
                          else
                            Builder(
                              builder: (row) {
                                if (i == highlighted) {
                                  WidgetsBinding.instance.addPostFrameCallback((_) {
                                    if (row.mounted) unawaited(Scrollable.ensureVisible(row, alignment: .5));
                                  });
                                }
                                return InkWell(
                                  onTap: () => select(hit),
                                  child: Ink(
                                    color: i == highlighted ? tokens.surfaces.fillPressed : null,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: GlassSpacing.s8,
                                      vertical: GlassSpacing.s6,
                                    ),
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(hit.label, style: tokens.typography.body),
                                        if (hit.label != hit.section && hit.section.isNotEmpty)
                                          Text(
                                            hit.section,
                                            style: tokens.typography.caption.copyWith(color: tokens.secondaryLabel),
                                          ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
