import 'dart:convert';

import 'package:consolecrypt/automation/ansible_editor_folding.dart';
import 'package:consolecrypt/automation/ansible_editor_syntax.dart';
import 'package:consolecrypt/editor/source_tools.dart';
import 'package:flutter/widgets.dart';

part 'ansible_edit_actions.dart';

class _History {
  _History(this.value, Set<int> folds) : folds = Set.of(folds);
  final TextEditingValue value;
  final Set<int> folds;
}

/// The supplied controller is the only canonical document. Projection markers
/// and fold operations never become source/save bytes. Dispose on mask/source
/// controller identity changes; no history survives that security boundary.
class AnsibleEditorDocument extends ChangeNotifier {
  AnsibleEditorDocument(
    TextEditingController source, {
    this.readOnly = false,
    this.language,
    this.maxBytes = 1024 * 1024,
    this.onChanged,
  }) : _source = source {
    _lastSource = source.value;
    projection = AnsibleProjection(source.text, const [], const {});
    _rebuild();
    source.addListener(_external);
    display.addListener(_displayChanged);
  }
  String? language;
  String? _parsedText, _parsedLanguage;
  late SourceStructure structure;
  final secondary = <TextSelection>[], stops = <TextSelection>[];
  void _refreshView() {
    _rebuild();
    notifyListeners();
  }

  final int maxBytes;
  TextEditingController? _source;
  TextEditingController get source => _source!;
  final display = AnsibleSyntaxController();
  final collapsed = <int>{};
  final _undo = <_History>[], _redo = <_History>[];
  late TextEditingValue _lastSource;
  late TextEditingValue _lastDisplay;
  late AnsibleProjection projection;
  List<AnsibleFoldRegion> regions = const [];
  bool readOnly, _writing = false, _disposed = false;
  bool get disposed => _disposed;
  int revision = 0;
  bool editRejected = false;
  ValueChanged<String>? onChanged;
  bool get canUndo => !readOnly && _undo.isNotEmpty;
  bool get canRedo => !readOnly && _redo.isNotEmpty;
  void _remember(List<_History> history, _History value) {
    history.add(value);
    var size = history.fold<int>(0, (sum, item) => sum + item.value.text.length);
    while (history.length > 100 || size > 2 * 1024 * 1024) {
      size -= history.removeAt(0).value.text.length;
    }
  }

  void _external() {
    if (_writing || _disposed) return;
    secondary.clear();
    stops.clear();
    if (source.text != _lastSource.text) {
      revision++;
      if (source.text.isEmpty) {
        _undo.clear();
        _redo.clear();
      } else {
        _remember(_undo, _History(_lastSource, collapsed));
        _redo.clear();
      }
      collapsed.clear();
    } else {
      for (final region in regions) {
        if (source.selection.isValid &&
            (source.selection.start >= region.hiddenStart && source.selection.start < region.hiddenEnd)) {
          collapsed.remove(region.headerOffset);
        }
      }
    }
    _lastSource = source.value;
    _rebuild();
    notifyListeners();
  }

  TextSelection get selectedSource {
    final selection = display.selection;
    if (!selection.isValid) return const TextSelection.collapsed(offset: 0);
    if (selection.start == 0 && selection.end == display.text.length && !selection.isCollapsed) {
      return selection.copyWith(
        baseOffset: selection.baseOffset == 0 ? 0 : source.text.length,
        extentOffset: selection.extentOffset == 0 ? 0 : source.text.length,
      );
    }
    final start = projection.toSource(selection.start), end = projection.toSource(selection.end, downstream: true);
    return selection.copyWith(
      baseOffset: selection.baseOffset <= selection.extentOffset ? start : end,
      extentOffset: selection.baseOffset <= selection.extentOffset ? end : start,
    );
  }

  String get selectedText {
    if (_disposed) return '';
    final selection = selectedSource;
    return source.text.substring(selection.start, selection.end);
  }

  void selectAll() {
    display.selection = TextSelection(baseOffset: 0, extentOffset: display.text.length);
  }

  void _rebuild() {
    if (_parsedText != source.text || _parsedLanguage != language) {
      _parsedLanguage = language;
      _parsedText = source.text;
      structure = SourceStructure(source.text, language);
    }
    regions = structure.regions;
    collapsed.retainWhere((offset) => regions.any((region) => region.headerOffset == offset));
    projection = AnsibleProjection(source.text, regions, collapsed);
    final selection = source.selection;
    final visible = selection.isValid
        ? selection.copyWith(
            baseOffset: projection.toVisible(selection.baseOffset),
            extentOffset: projection.toVisible(selection.extentOffset),
          )
        : const TextSelection.collapsed(offset: 0);
    final composing = source.value.composing;
    _writing = true;
    display.value = TextEditingValue(
      text: projection.text,
      selection: visible,
      composing: composing.isValid
          ? TextRange(start: projection.toVisible(composing.start), end: projection.toVisible(composing.end))
          : TextRange.empty,
    );
    _lastDisplay = display.value;
    _writing = false;
  }

  bool toggleFold(int originalLine) {
    secondary.clear();
    if (source.value.composing.isValid && !source.value.composing.isCollapsed) return false;
    final region = regions.where((region) => region.headerLine == originalLine).firstOrNull;
    if (region == null) return false;
    if (!collapsed.remove(region.headerOffset)) collapsed.add(region.headerOffset);
    _rebuild();
    notifyListeners();
    return true;
  }

  void collapseAll() {
    secondary.clear();
    if (source.value.composing.isValid && !source.value.composing.isCollapsed) return;
    collapsed.addAll(regions.map((region) => region.headerOffset));
    _rebuild();
    notifyListeners();
  }

  void expandAll() {
    collapsed.clear();
    _rebuild();
    notifyListeners();
  }

  void reset() {
    secondary.clear();
    stops.clear();
    _undo.clear();
    _redo.clear();
    collapsed.clear();
    _rebuild();
    notifyListeners();
  }

  void _syncSelection(TextSelection selection, {TextRange composing = TextRange.empty}) {
    _writing = true;
    source.value = source.value.copyWith(selection: selection, composing: composing);
    _lastSource = source.value;
    _writing = false;
  }

  void _displayChanged() {
    if (_writing || _disposed) return;
    final next = display.value, previous = _lastDisplay;
    if (next.text == previous.text) {
      if (next.selection != previous.selection) secondary.clear();
      final marker = next.selection.isCollapsed ? projection.markerAt(next.selection.extentOffset) : null;
      final selection = selectedSource;
      if (marker != null) {
        collapsed.remove(marker.fold!.headerOffset);
        _syncSelection(TextSelection.collapsed(offset: marker.sourceStart));
        _rebuild();
      } else {
        final range = next.composing;
        _syncSelection(
          selection,
          composing: next.isComposingRangeValid
              ? TextRange(
                  start: projection.toSource(range.start),
                  end: projection.toSource(range.end, downstream: true),
                )
              : TextRange.empty,
        );
        _lastDisplay = next;
      }
      notifyListeners();
      return;
    }
    if (readOnly) {
      _rebuild();
      return;
    }
    final selection = previous.selection;
    if (secondary.isNotEmpty &&
        selection.isValid &&
        next.isComposingRangeValid == false &&
        next.text.startsWith(previous.text.substring(0, selection.start)) &&
        next.text.endsWith(previous.text.substring(selection.end))) {
      final insertedEnd = next.text.length - (previous.text.length - selection.end);
      if (insertedEnd >= selection.start &&
          _parallel(selection.start, selection.end, next.text.substring(selection.start, insertedEnd))) {
        return;
      }
    }
    if (selection.isValid &&
        !selection.isCollapsed &&
        next.text.startsWith(previous.text.substring(0, selection.start)) &&
        next.text.endsWith(previous.text.substring(selection.end))) {
      final end = next.text.length - (previous.text.length - selection.end);
      if (end >= selection.start) {
        final range = _sourceRange(selection, previous.text.length);
        _applyPlatformEdit(next, selection.start, selection.end, end, range);
        return;
      }
    }
    var start = 0, oldEnd = previous.text.length, newEnd = next.text.length;
    while (start < oldEnd && start < newEnd && previous.text.codeUnitAt(start) == next.text.codeUnitAt(start)) {
      start++;
    }
    while (oldEnd > start &&
        newEnd > start &&
        previous.text.codeUnitAt(oldEnd - 1) == next.text.codeUnitAt(newEnd - 1)) {
      oldEnd--;
      newEnd--;
    }
    final touched = projection.segments
        .where(
          (segment) =>
              segment.fold != null &&
              (start >= segment.start && start < segment.end ||
                  oldEnd > start && start < segment.end && oldEnd >= segment.start),
        )
        .toList();
    if (touched.isNotEmpty) {
      for (final marker in touched) {
        collapsed.remove(marker.fold!.headerOffset);
      }
      _syncSelection(TextSelection.collapsed(offset: touched.first.sourceStart));
      _rebuild();
      notifyListeners();
      return;
    }
    final range = TextRange(start: projection.toSource(start), end: projection.toSource(oldEnd, downstream: true));
    _applyPlatformEdit(next, start, oldEnd, newEnd, range);
  }

  void _applyPlatformEdit(TextEditingValue next, int start, int oldEnd, int newEnd, TextRange range) {
    final from = range.start, to = range.end, insert = next.text.substring(start, newEnd);
    int map(int offset) {
      if (offset <= start) return projection.toSource(offset);
      if (offset >= newEnd) {
        return projection.toSource(offset - (newEnd - start) + (oldEnd - start), downstream: true) +
            insert.length -
            (to - from);
      }
      return from + offset - start;
    }

    final mapped = next.selection.isValid
        ? next.selection.copyWith(
            baseOffset: map(next.selection.baseOffset),
            extentOffset: map(next.selection.extentOffset),
          )
        : TextSelection.collapsed(offset: from + insert.length);
    final composing = next.isComposingRangeValid
        ? TextRange(start: map(next.composing.start), end: map(next.composing.end))
        : TextRange.empty;
    if (!composing.isValid && _parallel(from, to, insert)) return;
    _apply(from, to, insert, selection: mapped, composing: composing);
  }

  TextRange _sourceRange(TextSelection selection, int length) {
    if (selection.start == 0 && selection.end == length) return TextRange(start: 0, end: source.text.length);
    return TextRange(
      start: projection.toSource(selection.start),
      end: projection.toSource(selection.end, downstream: true),
    );
  }

  bool replaceSource(int start, int end, String value) {
    if (_disposed || readOnly || source.value.isComposingRangeValid) return false;
    return _apply(start, end, value);
  }

  void highlightMatch(bool enabled) {
    if (_disposed) return;
    _writing = true;
    try {
      display.showMatch(enabled ? display.selection : null);
    } finally {
      _writing = false;
    }
  }

  void selectRange(int start, int end) {
    secondary.clear();
    if (_disposed || source.value.isComposingRangeValid) return;
    for (final r in regions) {
      if (start < r.hiddenEnd && end >= r.hiddenStart) collapsed.remove(r.headerOffset);
    }
    _syncSelection(TextSelection(baseOffset: start, extentOffset: end));
    _rebuild();
    notifyListeners();
  }

  void comment(String marker) {
    if (readOnly || _disposed || source.value.isComposingRangeValid) return;
    final s = selectedSource, text = source.text;
    final start = s.start == 0 ? 0 : text.lastIndexOf('\n', s.start - 1) + 1;
    final next = text.indexOf('\n', s.isCollapsed ? s.start : s.end - 1);
    final end = next < 0 ? text.length : next;
    final lines = text.substring(start, end).split('\n');
    final content = lines.where((line) => line.trim().isNotEmpty);
    final remove = content.isNotEmpty && content.every((line) => line.trimLeft().startsWith(marker));
    final result = lines
        .map((line) {
          final value = line.trimLeft();
          if (value.isEmpty && lines.length > 1) return line;
          final indent = line.substring(0, line.length - value.length);
          if (!remove) return '$indent$marker $value';
          return indent + value.substring(marker.length + (value.startsWith('$marker ') ? 1 : 0));
        })
        .join('\n');
    _apply(
      start,
      end,
      result,
      selection: s.isCollapsed
          ? TextSelection.collapsed(
              offset: (s.start + result.length - (end - start)).clamp(start, start + result.length),
            )
          : TextSelection(baseOffset: start, extentOffset: start + result.length),
    );
  }

  void indent({required bool outdent, required int width, bool tabs = false}) {
    if (readOnly || _disposed) return;
    final selection = selectedSource;
    final text = source.text;
    final start = selection.start;
    final first = start == 0 ? 0 : text.lastIndexOf('\n', start - 1) + 1;
    if (selection.isCollapsed && !outdent) {
      replaceSelection(tabs ? '\t' : ' ' * (width - (start - first) % width));
      return;
    }

    // An endpoint at the start of the next line does not select that line.
    final last = selection.isCollapsed ? start : selection.end - 1;
    final newline = text.indexOf('\n', last);
    final end = newline < 0 ? text.length : newline;
    final lines = text.substring(first, end).split('\n');
    var offset = first;
    var base = selection.baseOffset;
    var extent = selection.extentOffset;
    final result = <String>[];
    for (final line in lines) {
      var removed = 0;
      if (outdent) {
        if (line.startsWith('\t')) {
          removed = 1;
        } else {
          while (removed < width && removed < line.length && line[removed] == ' ') {
            removed++;
          }
        }
      }
      final prefix = outdent
          ? ''
          : tabs
          ? '\t'
          : ' ' * width;
      int adjustment(int position) => position < offset ? 0 : prefix.length - (position - offset).clamp(0, removed);
      base += adjustment(selection.baseOffset);
      extent += adjustment(selection.extentOffset);
      result.add(prefix + line.substring(removed));
      offset += line.length + 1;
    }
    final replacement = result.join('\n');
    if (replacement != text.substring(first, end)) {
      _apply(
        first,
        end,
        replacement,
        selection: TextSelection(baseOffset: base, extentOffset: extent),
      );
    }
  }

  bool replaceSelection(String insert) {
    if (readOnly || _disposed) return false;
    final range = _sourceRange(
      display.selection.isValid ? display.selection : const TextSelection.collapsed(offset: 0),
      display.text.length,
    );
    if (secondary.isNotEmpty && _parallel(range.start, range.end, insert)) return !editRejected;
    return _apply(range.start, range.end, insert);
  }

  bool _apply(
    int start,
    int end,
    String insert, {
    TextSelection? selection,
    TextRange composing = TextRange.empty,
    bool parallel = false,
  }) {
    final text = source.text.replaceRange(start, end, insert);
    if (text.length > maxBytes || utf8.encode(text).length > maxBytes) {
      secondary.clear();
      stops.clear();
      editRejected = true;
      _rebuild();
      notifyListeners();
      return false;
    }
    _remember(_undo, _History(source.value, collapsed));
    _redo.clear();
    final keep = <int>{}, delta = insert.length - (end - start);
    if (!parallel) secondary.clear();
    if (stops.any((s) => s.start < end)) {
      stops.clear();
    } else {
      for (var i = 0; i < stops.length; i++) {
        final s = stops[i];
        stops[i] = TextSelection(baseOffset: s.start + delta, extentOffset: s.end + delta);
      }
    }
    for (final region in regions) {
      if (!collapsed.contains(region.headerOffset)) continue;
      if (start < region.hiddenEnd && end > region.headerOffset ||
          start >= region.headerOffset && start < region.hiddenEnd) {
        continue;
      }
      keep.add(end <= region.headerOffset ? region.headerOffset + delta : region.headerOffset);
    }
    collapsed
      ..clear()
      ..addAll(keep);
    _writing = true;
    source.value = TextEditingValue(
      text: text,
      selection: selection ?? TextSelection.collapsed(offset: start + insert.length),
      composing: composing,
    );
    _lastSource = source.value;
    _writing = false;
    editRejected = false;
    revision++;
    _rebuild();
    notifyListeners();
    onChanged?.call(source.text);
    return true;
  }

  void undo() => _restore(_undo, _redo);
  void redo() => _restore(_redo, _undo);
  void _restore(List<_History> from, List<_History> to) {
    if (readOnly || from.isEmpty) return;
    secondary.clear();
    stops.clear();
    final previous = from.removeLast();
    _remember(to, _History(source.value, collapsed));
    _writing = true;
    source.value = previous.value.copyWith(composing: TextRange.empty);
    _lastSource = source.value;
    _writing = false;
    revision++;
    collapsed
      ..clear()
      ..addAll(previous.folds);
    _rebuild();
    notifyListeners();
    onChanged?.call(source.text);
  }

  @override
  void dispose() {
    _disposed = true;
    source.removeListener(_external);
    _parsedText = null;
    secondary.clear();
    stops.clear();
    _source = null;
    display.removeListener(_displayChanged);
    _undo.clear();
    _redo.clear();
    collapsed.clear();
    regions = const [];
    projection = AnsibleProjection('', const [], const {});
    _lastSource = _lastDisplay = TextEditingValue.empty;
    display.clear();
    display.dispose();
    super.dispose();
  }
}

/// Optional command handle for the root-owned settings menu. No text getters.
class AnsibleEditorViewController extends ChangeNotifier {
  AnsibleEditorDocument? _document;
  bool get canUndo => _document?.canUndo ?? false;
  bool get canRedo => _document?.canRedo ?? false;
  void collapseAll() => _document?.collapseAll();
  void expandAll() => _document?.expandAll();
  void undo() => _document?.undo();
  void redo() => _document?.redo();
  void reset() => _document?.reset();
  void attach(AnsibleEditorDocument? document) {
    _document?.removeListener(notifyListeners);
    _document = document;
    _document?.addListener(notifyListeners);
  }

  @override
  void dispose() {
    attach(null);
    super.dispose();
  }
}
