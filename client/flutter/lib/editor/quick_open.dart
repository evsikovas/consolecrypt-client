import 'dart:async';
import 'dart:collection';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Rank basename prefixes above substring matches, then prefer short gaps.
int? fileScore(String path, String query) {
  if (query.isEmpty) return 0;
  final name = path.substring(path.lastIndexOf('/') + 1);
  if (name == query) return 0;
  if (name.startsWith(query)) return 1;
  if (name.contains(query)) return 2;
  if (path.contains(query)) return 3;
  var from = 0, cost = 4;
  for (var i = 0; i < query.length; i++) {
    final at = path.indexOf(query[i], from);
    if (at < 0) return null;
    cost += at - from;
    from = at + 1;
  }
  return cost;
}

class QuickOpen extends StatefulWidget {
  const QuickOpen({super.key, required this.project, required this.initial, required this.expanded, this.directory});
  final String? directory;
  final SearchableProject project;
  final List<String> initial, expanded;
  @override
  State<QuickOpen> createState() => _QuickOpenState();
}

class _QuickOpenState extends State<QuickOpen> {
  final files = <String, String>{};
  final scroll = ScrollController();
  List<String> matches = [];
  String query = '';
  int selected = 0;
  bool loading = true, partial = false;

  bool get active => mounted && ModalRoute.of(context)?.isActive == true;
  @override
  void initState() {
    super.initState();
    for (final path in widget.initial) {
      _add(path);
    }
    matches = files.keys.toList();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (active) unawaited(_list());
    });
  }

  void _add(String path) {
    final project = widget.project;
    files[path] = project.paths.split(project.paths.relative(path, from: project.root)).join('/');
  }

  Future<void> _list() async {
    final project = widget.project;
    final dirs = Queue.of([widget.directory ?? project.root, if (widget.directory == null) ...widget.expanded]);
    final seen = <String>{};
    while (dirs.isNotEmpty && seen.length < 96 && files.length < 5000) {
      if (!active) return;
      final dir = dirs.removeFirst();
      if (!seen.add(dir)) continue;
      if (dir != project.root && !project.paths.isWithin(project.root, dir)) continue;
      try {
        final entries = await project.children(dir);
        if (!active) return;
        for (final entry in entries) {
          project.checkChild(entry.path);
          if (entry.directory) {
            if (dirs.length < 256) {
              dirs.add(entry.path);
            } else {
              partial = true;
            }
          } else {
            _add(entry.path);
            if (files.length >= 5000) {
              partial = true;
              break;
            }
          }
        }
      } catch (_) {
        partial = true;
      }
      if (!active) return;
      if (seen.length == 1 || seen.length % 12 == 0) _filter();
    }
    if (!active) return;
    loading = false;
    partial |= dirs.isNotEmpty;
    _filter();
  }

  void _filter({bool reset = false}) {
    final old = matches.isEmpty || reset || selected == 0 ? null : matches[selected];
    final ranked = <(String, int)>[];
    for (final entry in files.entries) {
      final score = fileScore(entry.value.toLowerCase(), query);
      if (score != null) ranked.add((entry.key, score));
    }
    if (query.isNotEmpty) ranked.sort((a, b) => a.$2 != b.$2 ? a.$2.compareTo(b.$2) : a.$1.compareTo(b.$1));
    setState(() {
      matches = ranked.map((e) => e.$1).toList();
      selected = old == null ? 0 : matches.indexOf(old).clamp(0, matches.length);
    });
    if (reset && scroll.hasClients) scroll.jumpTo(0);
  }

  void _move(int delta) {
    if (matches.isEmpty) return;
    setState(() => selected = (selected + delta) % matches.length);
    if (scroll.hasClients) {
      final top = selected * 36.0;
      final height = scroll.position.viewportDimension;
      if (top < scroll.offset) scroll.jumpTo(top);
      if (top + 36 > scroll.offset + height) scroll.jumpTo(top + 36 - height);
    }
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return GlassDialog(
      title: l.editorQuick,
      width: 560,
      content: SizedBox(
        height: 384,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Focus(
              onKeyEvent: (_, event) {
                final key = event.logicalKey;
                if (key != LogicalKeyboardKey.arrowDown && key != LogicalKeyboardKey.arrowUp) {
                  return KeyEventResult.ignored;
                }
                if (event is! KeyUpEvent) _move(key == LogicalKeyboardKey.arrowDown ? 1 : -1);
                return KeyEventResult.handled;
              },
              child: GlassField(
                search: true,
                autofocus: true,
                placeholder: l.commonSearch,
                inputFormatters: [LengthLimitingTextInputFormatter(128)],
                onChanged: (value) {
                  query = value.trim().toLowerCase();
                  _filter(reset: true);
                },
                onSubmitted: (_) {
                  if (matches.isNotEmpty) Navigator.pop(context, matches[selected]);
                },
              ),
            ),
            const SizedBox(height: 8),
            if (loading) const LinearProgressIndicator(minHeight: 2),
            if (partial) Text(l.editorPartial, style: Theme.of(context).textTheme.labelSmall),
            Expanded(
              child: matches.isEmpty && !loading
                  ? Center(child: Text(l.externalVaultNoMatches))
                  : ListView.builder(
                      controller: scroll,
                      itemExtent: 36,
                      itemCount: matches.length,
                      itemBuilder: (context, i) {
                        final path = matches[i];
                        return Material(
                          color: i == selected
                              ? Theme.of(context).colorScheme.primary.withValues(alpha: .14)
                              : Colors.transparent,
                          child: InkWell(
                            onTap: () => Navigator.pop(context, path),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              child: Row(
                                children: [
                                  const Icon(Icons.insert_drive_file_outlined, size: 16),
                                  const SizedBox(width: 8),
                                  Expanded(child: Text(files[path]!, maxLines: 1, overflow: TextOverflow.ellipsis)),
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
}
