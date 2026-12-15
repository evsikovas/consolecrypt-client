import 'dart:async';
import 'dart:convert';

import 'package:consolecrypt/automation/ansible_editor_controller.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/editor/editor_toolbar_button.dart';
import 'package:consolecrypt/src/rust/api/editor.dart' as native;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

enum FindMode { find, replace, line }

typedef _Hit = ({int start, int end, String value});

class EditorFind extends StatefulWidget {
  const EditorFind({super.key, required this.document, required this.onClose, required this.reveal});
  final AnsibleEditorDocument document;
  final VoidCallback onClose;
  final VoidCallback reveal;
  @override
  State<EditorFind> createState() => EditorFindState();
}

class EditorFindState extends State<EditorFind> {
  final query = TextEditingController(), replacement = TextEditingController();
  final input = FocusNode();
  FindMode? mode;
  bool exact = false, regex = false;
  int index = 0, generation = 0, revision = -1;
  Timer? timer;
  List<_Hit> _hits = [];
  String? error;
  AnsibleEditorDocument get doc => widget.document;

  void open(FindMode next) {
    if (next == FindMode.replace && doc.readOnly) return;
    if (next == FindMode.line || mode == FindMode.line) {
      query.clear();
    }
    query.selection = TextSelection(baseOffset: 0, extentOffset: query.text.length);
    setState(() => mode = next);
    input.requestFocus();
    _schedule();
  }

  void close() {
    doc.highlightMatch(false);
    timer?.cancel();
    generation++;
    setState(() {
      mode = null;
      _hits = [];
    });
    widget.onClose();
  }

  @override
  void initState() {
    super.initState();
    doc.addListener(_changed);
  }

  void _changed() {
    if (mode != null && doc.revision != revision) _schedule(select: false);
  }

  @override
  void dispose() {
    doc.removeListener(_changed);
    timer?.cancel();
    input.dispose();
    query.dispose();
    replacement.dispose();
    super.dispose();
  }

  void _schedule({bool select = true}) {
    if (select) doc.highlightMatch(false);
    timer?.cancel();
    final id = ++generation;
    revision = doc.revision;
    setState(() {
      _hits = [];
      index = 0;
      error = null;
    });
    if (mode == FindMode.line || query.text.isEmpty) return;
    timer = Timer(const Duration(milliseconds: 120), () => _search(id, select));
  }

  Future<void> _search(int id, bool select) async {
    final text = doc.source.text, q = query.text, r = mode == FindMode.replace ? replacement.text : '';
    final result = <_Hit>[];
    final l = context.l10n;
    String? issue;
    if (regex) {
      try {
        final data = jsonDecode(await native.editorRegex(text: text, query: q, replacement: r, caseSensitive: exact));
        if (data is List) {
          for (final item in data.cast<List<Object?>>()) {
            result.add((start: item[0] as int, end: item[1] as int, value: item[2] as String));
          }
        } else {
          issue = data == false ? l.kubeLogRegexInvalid : l.editorSearchLimit;
        }
      } catch (_) {
        issue = l.kubeLogRegexInvalid;
      }
    } else if (q.length > 2048) {
      issue = l.editorSearchLimit;
    } else {
      final pattern = RegExp(RegExp.escape(q), caseSensitive: exact, unicode: true);
      for (final m in pattern.allMatches(text)) {
        if (result.length >= 10000) {
          issue = l.editorSearchLimit;
          break;
        }
        result.add((start: m.start, end: m.end, value: r));
      }
    }
    if (!mounted || id != generation || doc.disposed || doc.revision != revision) return;
    setState(() {
      error = issue;
      _hits = issue == null ? result : [];
      final from = doc.selectedSource.start;
      final first = _hits.indexWhere((h) => h.start >= from);
      index = first < 0 ? 0 : first;
    });
    if (select && _hits.isNotEmpty) _move(0);
  }

  void _move(int delta) {
    if (_hits.isEmpty || revision != doc.revision) return;
    setState(() => index = (index + delta) % _hits.length);
    final h = _hits[index];
    doc.selectRange(h.start, h.end);
    doc.highlightMatch(true);
    widget.reveal();
  }

  void _go() {
    final lines = doc.projection.sourceLines;
    final line = int.tryParse(query.text.trim());
    if (line == null || line < 1 || line > lines.length) {
      setState(() => error = '1 – ${lines.length}');
      return;
    }
    final start = lines[line - 1].start;
    doc.selectRange(start, start);
    close();
    widget.reveal();
  }

  void _replace(bool all) {
    if (_hits.isEmpty || doc.readOnly || doc.revision != revision) return;
    final text = doc.source.text;
    final selected = all ? _hits : [_hits[index]];
    var cursor = selected.first.start;
    final buffer = StringBuffer();
    for (final h in selected) {
      if (buffer.length + h.start - cursor + h.value.length > doc.maxBytes) {
        setState(() => error = context.l10n.editorSearchLimit);
        return;
      }
      buffer
        ..write(text.substring(cursor, h.start))
        ..write(h.value);
      cursor = h.end;
    }
    if (doc.replaceSource(selected.first.start, cursor, buffer.toString())) _schedule();
  }

  @override
  Widget build(BuildContext context) {
    if (mode == null) return const SizedBox.shrink();
    final line = mode == FindMode.line, l = context.l10n;
    final available = _hits.isNotEmpty;
    final current = available ? index + 1 : 0, total = _hits.length;
    final replace = mode == FindMode.replace && !doc.readOnly;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): close,
        if (!line) const SingleActivator(LogicalKeyboardKey.enter, shift: true): () => _move(-1),
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: GlassField(
                    fieldKey: const ValueKey('editor-query'),
                    controller: query,
                    focusNode: input,
                    placeholder: line ? l.editorLine : l.editorFind,
                    onChanged: (_) => _schedule(),
                    onSubmitted: (_) {
                      input.requestFocus();
                      line ? _go() : _move(1);
                    },
                  ),
                ),
                if (!line) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text('$current/$total', style: Theme.of(context).textTheme.labelSmall),
                  ),
                  EditorToolbarButton(
                    icon: Icons.keyboard_arrow_up,
                    tooltip: l.editorPrevious,
                    onPressed: available ? () => _move(-1) : null,
                  ),
                  EditorToolbarButton(
                    icon: Icons.keyboard_arrow_down,
                    tooltip: l.commonNext,
                    onPressed: available ? () => _move(1) : null,
                  ),
                ],
                EditorToolbarButton(icon: Icons.close, tooltip: l.commonClose, onPressed: close),
              ],
            ),
            if (!line)
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 4,
                children: [
                  EditorToolbarButton(
                    icon: Icons.text_fields,
                    tooltip: l.editorCase,
                    selected: exact,
                    onPressed: () {
                      exact = !exact;
                      _schedule();
                    },
                  ),
                  EditorToolbarButton(
                    icon: Icons.data_object,
                    tooltip: l.kubeLogRegex,
                    selected: regex,
                    onPressed: () {
                      regex = !regex;
                      _schedule();
                    },
                  ),
                  if (!doc.readOnly)
                    EditorToolbarButton(
                      icon: Icons.find_replace,
                      tooltip: l.dbFindReplace,
                      selected: replace,
                      onPressed: () {
                        mode = replace ? FindMode.find : FindMode.replace;
                        _schedule();
                      },
                    ),
                  if (replace) ...[
                    SizedBox(
                      width: 168,
                      child: GlassField(
                        fieldKey: const ValueKey('editor-replacement'),
                        controller: replacement,
                        placeholder: l.dbReplace,
                        onChanged: (_) => _schedule(),
                        onSubmitted: (_) => _replace(false),
                      ),
                    ),
                    TextButton(onPressed: available ? () => _replace(false) : null, child: Text(l.dbReplace)),
                    TextButton(onPressed: available ? () => _replace(true) : null, child: Text(l.dbReplaceAll)),
                  ],
                ],
              ),
            if (error != null) Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
        ),
      ),
    );
  }
}
