part of 'ansible_editor_controller.dart';

extension DocumentActions on AnsibleEditorDocument {
  void clearExtras() {
    secondary.clear();
    stops.clear();
    _refreshView();
  }

  void selectNext() {
    final text = source.text;
    final s = selectedSource;
    if (s.isCollapsed) {
      var a = s.start, b = a;
      final word = RegExp(r'[\p{L}\d_]', unicode: true);
      while (a > 0 && word.hasMatch(text[a - 1])) {
        a--;
      }
      while (b < text.length && word.hasMatch(text[b])) {
        b++;
      }
      if (b > a) selectRange(a, b);
      return;
    }
    final needle = s.textInside(text);
    if (needle.isEmpty || secondary.length >= 255) return;
    final start = secondary.isEmpty ? s.end : secondary.last.end;
    var next = text.indexOf(needle, start);
    if (next < 0) next = text.indexOf(needle);
    if (next < 0) return;
    addCaret(s, TextSelection(baseOffset: next, extentOffset: next + needle.length));
  }

  void addCaret(TextSelection main, TextSelection extra) {
    if (readOnly || disposed || secondary.length >= 255 || source.value.isComposingRangeValid) return;
    if (!main.isValid || !extra.isValid || main.end > source.text.length || extra.end > source.text.length) return;
    if ([main, ...secondary].any((s) => s.start == extra.start || s.start < extra.end && s.end > extra.start)) return;
    if (collapsed.isNotEmpty) expandAll();
    stops.clear();
    secondary.add(extra);
    _syncSelection(main);
    _refreshView();
  }

  bool _parallel(int start, int end, String insert) {
    final main = source.selection;
    if (secondary.isEmpty || !main.isValid) return false;
    final ranges = [main, ...secondary]..sort((a, b) => a.start.compareTo(b.start));
    final left = main.start - start, right = end - main.end;
    if (insert.length * ranges.length > maxBytes) {
      editRejected = true;
      _refreshView();
      return true;
    }
    if (left < 0 || right < 0 || left + right > 2) {
      secondary.clear();
      return false;
    }
    final out = StringBuffer();
    var cursor = 0;
    late TextSelection primary;
    final others = <TextSelection>[];
    for (final range in ranges) {
      final a = range.start - left, b = range.end + right;
      if (a < cursor ||
          b > source.text.length ||
          (a > 0 && a < source.text.length && _lowSurrogate(source.text.codeUnitAt(a))) ||
          (b < source.text.length && _lowSurrogate(source.text.codeUnitAt(b)))) {
        secondary.clear();
        return false;
      }
      out
        ..write(source.text.substring(cursor, a))
        ..write(insert);
      final caret = TextSelection.collapsed(offset: out.length);
      if (range == main) {
        primary = caret;
      } else {
        others.add(caret);
      }
      cursor = b;
    }
    out.write(source.text.substring(cursor));
    secondary
      ..clear()
      ..addAll(others.toSet()..remove(primary));
    _apply(0, source.text.length, out.toString(), selection: primary, parallel: true);
    return true;
  }

  void insertTemplate(String raw, {int prefix = 0}) {
    if (disposed || readOnly) return;
    final selection = selectedSource;
    final start = selection.start - prefix;
    if (start < 0) return;
    final line = start == 0 ? 0 : source.text.lastIndexOf('\n', start - 1) + 1;
    final indent = RegExp(r'^[ \t]*').stringMatch(source.text.substring(line, start))!;
    final template = CodeTemplate(raw.replaceAll('\n', '\n$indent'));
    stops.clear();
    if (!_apply(start, selection.end, template.text)) return;
    for (final (_, s) in template.stops) {
      stops.add(TextSelection(baseOffset: start + s.start, extentOffset: start + s.end));
    }
    advanceStop();
  }

  bool advanceStop() {
    if (stops.isEmpty) return false;
    final s = stops.removeAt(0);
    selectRange(s.start, s.end);
    return true;
  }

  void lines(int direction, {bool duplicate = false}) {
    if (disposed || readOnly || source.value.isComposingRangeValid) return;
    final s = selectedSource, all = projection.sourceLines;
    final first = projection.sourceLine(s.start) - 1;
    final last = projection.sourceLine(s.isCollapsed ? s.start : s.end - 1) - 1;
    final a = all[first].start, b = all[last].contentEnd;
    final text = source.text, block = text.substring(a, b);
    void move(int start, int end, String value, int delta) {
      final limit = text.length + value.length - (end - start);
      _apply(
        start,
        end,
        value,
        selection: TextSelection(
          baseOffset: (s.baseOffset + delta).clamp(0, limit),
          extentOffset: (s.extentOffset + delta).clamp(0, limit),
        ),
      );
    }

    if (duplicate) {
      move(a, b, '$block\n$block', direction < 0 ? 0 : block.length + 1);
    } else if (direction < 0 && first > 0) {
      final prev = all[first - 1];
      move(prev.start, b, '$block\n${prev.text}', prev.start - a);
    } else if (direction > 0 && last + 1 < all.length) {
      final next = all[last + 1];
      if (next.start == text.length && text.endsWith('\n')) return;
      move(a, next.contentEnd, '${next.text}\n$block', next.text.length + 1);
    }
  }

  void foldCurrent() {
    final line = projection.sourceLine(selectedSource.start);
    final r = regions.where((r) => r.headerLine <= line && r.endLine >= line).lastOrNull;
    if (r != null) toggleFold(r.headerLine);
  }
}

bool _lowSurrogate(int code) => code >= 0xdc00 && code <= 0xdfff;
