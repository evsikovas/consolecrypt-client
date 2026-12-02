import 'dart:convert';

import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

const nerdSymbolFontFamily = 'ConsoleCryptSymbols';

Future<Map<String, int>> loadNerdSymbols() => rootBundle.loadStructuredData<Map<String, int>>(
  'assets/nerd-fonts/symbols.json',
  (text) async => (jsonDecode(text) as Map<String, dynamic>).cast<String, int>(),
);

/// Render as text so the entire catalog remains available in release builds.
class NerdFontGlyph extends StatelessWidget {
  const NerdFontGlyph({super.key, required this.code, this.size});
  final int code;
  final double? size;

  @override
  Widget build(BuildContext context) {
    final theme = IconTheme.of(context);
    final extent = size ?? theme.size ?? 24;
    return SizedBox.square(
      dimension: extent,
      child: ExcludeSemantics(
        child: Center(
          child: Text(
            String.fromCharCode(code),
            textDirection: TextDirection.ltr,
            textScaler: TextScaler.noScaling,
            style: TextStyle(
              inherit: false,
              fontFamily: nerdSymbolFontFamily,
              fontSize: extent,
              height: 1,
              color: theme.color,
            ),
          ),
        ),
      ),
    );
  }
}

class NerdSymbolGrid extends StatefulWidget {
  const NerdSymbolGrid({super.key, required this.onSelected, this.selected});
  final ValueChanged<int> onSelected;
  final int? selected;

  @override
  State<NerdSymbolGrid> createState() => _NerdSymbolGridState();
}

class _NerdSymbolGridState extends State<NerdSymbolGrid> {
  late final _catalog = loadNerdSymbols();
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Column(
      children: [
        TextField(
          key: const ValueKey('nerd-symbol-search'),
          decoration: InputDecoration(labelText: l.keepassNerdIconSearch, prefixIcon: const Icon(Icons.search)),
          onChanged: (value) => setState(() => _query = value.trim().toLowerCase().replaceAll(RegExp(r'[\s-]+'), '_')),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: FutureBuilder<Map<String, int>>(
            future: _catalog,
            builder: (context, snapshot) {
              if (snapshot.hasError) return Center(child: Text(l.keepassNerdIconLoadFailed));
              if (!snapshot.hasData) return const Center(child: CircularProgressIndicator());
              final matches = snapshot.requireData.entries.where((entry) => entry.key.contains(_query)).toList();
              if (matches.isEmpty) return Center(child: Text(l.wslcNoMatches));
              if (_query.isEmpty && widget.selected != null) {
                final selected = matches.indexWhere((symbol) => symbol.value == widget.selected);
                if (selected > 0) matches.insert(0, matches.removeAt(selected));
              }
              return GridView.builder(
                key: ValueKey(_query),
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 56,
                  mainAxisExtent: 48,
                ),
                itemCount: matches.length,
                itemBuilder: (_, index) {
                  final symbol = matches[index];
                  final selected = widget.selected == symbol.value;
                  final label = symbol.key.replaceAll('_', ' ');
                  return Semantics(
                    button: true,
                    selected: selected,
                    label: label,
                    child: Tooltip(
                      message: label,
                      excludeFromSemantics: true,
                      child: Ink(
                        color: selected ? Theme.of(context).colorScheme.secondaryContainer : null,
                        child: InkWell(
                          key: ValueKey('nerd-symbol-${symbol.key}'),
                          onTap: () => widget.onSelected(symbol.value),
                          child: Center(child: NerdFontGlyph(code: symbol.value, size: 23)),
                        ),
                      ),
                    ),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }
}
