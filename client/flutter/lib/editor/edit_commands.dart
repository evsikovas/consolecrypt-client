import 'package:flutter/services.dart';

/// Prefer the document's indentation when multiple lines agree.
String indentUnit(String text, String? language) {
  final votes = <int, int>{};
  var previous = 0;
  for (final m in RegExp(
    r'^([ \t]*)\S',
    multiLine: true,
  ).allMatches(text.length > 16000 ? text.substring(0, 16000) : text).take(200)) {
    final prefix = m[1]!;
    if (prefix.startsWith('\t')) {
      votes[0] = (votes[0] ?? 0) + 1;
    } else {
      final delta = (prefix.length - previous).abs();
      if (const [2, 3, 4, 8].contains(delta)) votes[delta] = (votes[delta] ?? 0) + 1;
    }
    previous = prefix.length;
  }
  var best = 1, width = language == 'yaml' ? 2 : 4;
  for (final entry in votes.entries) {
    if (entry.value > best) {
      best = entry.value;
      width = entry.key;
    }
  }
  return width == 0 ? '\t' : ' ' * width;
}

String? commentMarker(String? language) => switch (language) {
  'sql' || 'lua' || 'haskell' => '--',
  'yaml' ||
  'python' ||
  'bash' ||
  'dockerfile' ||
  'makefile' ||
  'powershell' ||
  'ruby' ||
  'perl' ||
  'ini' ||
  'properties' ||
  'hcl' ||
  'r' => '#',
  'javascript' ||
  'typescript' ||
  'java' ||
  'rust' ||
  'cpp' ||
  'c' ||
  'csharp' ||
  'go' ||
  'dart' ||
  'swift' ||
  'kotlin' ||
  'scala' ||
  'php' ||
  'json' => '//',
  _ => null,
};

/// Intercept only a single committed keystroke. Composition, platform
/// corrections, pasted text and the controller's undo history stay intact.
class CodePairs extends TextInputFormatter {
  CodePairs(this.unit, this.language);
  final String unit;
  final String? language;
  static const pairs = {'(': ')', '{': '}', '[': ']', '"': '"', "'": "'", '\u0060': '\u0060'};
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final selection = oldValue.selection, text = oldValue.text;
    if (!selection.isValid ||
        oldValue.isComposingRangeValid ||
        newValue.isComposingRangeValid ||
        !newValue.selection.isCollapsed ||
        newValue.selection.start != selection.start + 1 ||
        newValue.text.length != text.length - selection.end + selection.start + 1) {
      return newValue;
    }
    final start = selection.start, end = selection.end;
    final char = newValue.text[start];
    final next = end == text.length ? '' : text[end];
    final previous = start == 0 ? '' : text[start - 1];
    if (!pairs.containsKey(char) && !pairs.containsValue(char) && char != '\n') return newValue;
    if (text.replaceRange(start, end, char) != newValue.text) return newValue;
    TextEditingValue insert(String value, int offset) => TextEditingValue(
      text: text.replaceRange(start, end, value),
      selection: TextSelection.collapsed(offset: start + offset),
    );
    if (char == '\n') {
      final line = text.substring(start == 0 ? 0 : text.lastIndexOf('\n', start - 1) + 1, start);
      final indent = RegExp(r'^[ \t]*').stringMatch(line)!;
      final extra =
          '[{('.contains(previous) && previous.isNotEmpty ||
          (previous == ':' && (language == 'yaml' || language == 'python'));
      final prefix = extra ? '\n$indent$unit' : '\n$indent';
      return insert(extra && pairs[previous] == next ? '$prefix\n$indent' : prefix, prefix.length);
    }
    if (previous == '\\') return newValue;
    if (selection.isCollapsed && next == char && pairs.containsValue(char)) {
      return oldValue.copyWith(selection: TextSelection.collapsed(offset: start + 1));
    }
    final close = pairs[char];
    if (close == null) return newValue;
    if (!selection.isCollapsed) {
      final selected = text.substring(start, end);
      return insert('$char$selected$close', end - start + 1).copyWith(
        selection: TextSelection(baseOffset: start + 1, extentOffset: end + 1),
      );
    }
    if (next.isNotEmpty && !RegExp(r'[\s,\]\)};:]').hasMatch(next)) return newValue;
    if (close == char && RegExp(r'[\p{L}\d_]', unicode: true).hasMatch(previous)) return newValue;
    return insert('$char$close', 1);
  }
}
