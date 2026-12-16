import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/editor/quick_open.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

typedef EditorChoice<T> = ({String name, String detail, T value});

Future<T?> pickEditorItem<T>(BuildContext context, String title, List<EditorChoice<T>> items) =>
    showAppDialog<T>(context, builder: (_) => EditorPicker<T>(title, items));

class EditorPicker<T> extends StatefulWidget {
  const EditorPicker(this.title, this.items, {super.key});
  final String title;
  final List<EditorChoice<T>> items;
  @override
  State<EditorPicker<T>> createState() => _PickerState<T>();
}

class _PickerState<T> extends State<EditorPicker<T>> {
  late List<EditorChoice<T>> matches = widget.items;
  int active = 0;
  final scroll = ScrollController();
  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  void move(int delta) {
    if (matches.isEmpty) return;
    setState(() => active = (active + delta) % matches.length);
    if (scroll.hasClients) {
      final top = active * 36.0;
      if (top < scroll.offset) scroll.jumpTo(top);
      if (top + 36 > scroll.offset + scroll.position.viewportDimension) {
        scroll.jumpTo(top + 36 - scroll.position.viewportDimension);
      }
    }
  }

  @override
  Widget build(BuildContext context) => GlassDialog(
    width: 560,
    title: widget.title,
    content: SizedBox(
      height: 392,
      child: Column(
        children: [
          CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.arrowDown): () => move(1),
              const SingleActivator(LogicalKeyboardKey.arrowUp): () => move(-1),
            },
            child: GlassField(
              search: true,
              autofocus: true,
              placeholder: context.l10n.commonSearch,
              onSubmitted: (_) {
                if (matches.isNotEmpty) closeDialog(context, matches[active].value);
              },
              onChanged: (q) {
                setState(() {
                  active = 0;
                  matches = widget.items
                      .where((item) => fileScore(item.name.toLowerCase(), q.trim().toLowerCase()) != null)
                      .toList();
                });
                if (scroll.hasClients) scroll.jumpTo(0);
              },
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: matches.isEmpty
                ? Center(child: Text(context.l10n.externalVaultNoMatches))
                : ListView.builder(
                    controller: scroll,
                    itemExtent: 36,
                    itemCount: matches.length,
                    itemBuilder: (context, index) {
                      final item = matches[index];
                      return Material(
                        color: index == active
                            ? Theme.of(context).colorScheme.primary.withValues(alpha: .14)
                            : Colors.transparent,
                        child: InkWell(
                          onTap: () => closeDialog(context, item.value),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Row(
                              children: [
                                Expanded(child: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                                if (item.detail.isNotEmpty)
                                  Flexible(
                                    child: Align(
                                      alignment: Alignment.centerRight,
                                      child: Text(
                                        item.detail,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(context).textTheme.labelSmall,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    ),
  );
}
