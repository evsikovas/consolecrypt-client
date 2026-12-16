import 'dart:async';

import 'package:consolecrypt/automation/ansible_editor_folding.dart';
import 'package:consolecrypt/editor/editor_extensions.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_highlight/languages/all.dart';
import 'package:re_highlight/re_highlight.dart';
import 'package:re_highlight/styles/atom-one-dark.dart';
import 'package:re_highlight/styles/atom-one-light.dart';

enum AnsibleTokenKind {
  key,
  keyword,
  module,
  string,
  scalar,
  comment,
  anchor,
  jinjaDelimiter,
  jinjaExpression,
  jinjaFilter,
}

class AnsibleSyntaxToken {
  const AnsibleSyntaxToken(this.start, this.end, this.kind);
  final int start, end;
  final AnsibleTokenKind kind;
}

const _directives = {
  'name',
  'hosts',
  'tasks',
  'pre_tasks',
  'post_tasks',
  'handlers',
  'roles',
  'vars',
  'vars_files',
  'become',
  'become_user',
  'when',
  'changed_when',
  'failed_when',
  'loop',
  'with_items',
  'register',
  'notify',
  'tags',
  'block',
  'rescue',
  'always',
  'delegate_to',
  'run_once',
  'no_log',
  'check_mode',
  'environment',
  'collections',
  'import_tasks',
  'include_tasks',
  'include_role',
  'import_role',
};
final _yamlKey = RegExp(r'''^(\s*(?:-\s+)?)([A-Za-z_][\w.-]*)(\s*:)(?=\s|$)''');
final _scalar = RegExp(
  r'(?:true|false|yes|no|on|off|null|none|~|[-+]?(?:0x[0-9a-f]+|\d+(?:\.\d+)?(?:e[-+]?\d+)?))(?=$|[\s,\]}#])',
  caseSensitive: false,
);
final _anchor = RegExp(r'[&*!][A-Za-z_][\w.:-]*');
final _scalarBoundary = RegExp(r'[\s\[,{:]');

/// Bounded lexical coloring, not YAML/Jinja evaluation or validation.
List<AnsibleSyntaxToken> ansibleSyntaxTokens(String source) {
  if (source.length > 200000) return const [];
  final out = <AnsibleSyntaxToken>[];
  void token(int start, int end, AnsibleTokenKind kind) {
    if (end > start) out.add(AnsibleSyntaxToken(start, end, kind));
  }

  int jinja(String line, int i, int base) {
    final opener = line.substring(i, i + 2);
    final closer = opener == '{{'
        ? '}}'
        : opener == '{%'
        ? '%}'
        : '#}';
    final found = line.indexOf(closer, i + 2), end = found < 0 ? line.length : found;
    token(base + i, base + i + 2, AnsibleTokenKind.jinjaDelimiter);
    if (opener == '{#') {
      token(base + i + 2, base + end, AnsibleTokenKind.comment);
    } else {
      var cursor = i + 2;
      for (final filter in RegExp(r'\|\s*([A-Za-z_]\w*)').allMatches(line.substring(cursor, end))) {
        final filterStart = i + 2 + filter.start, filterEnd = i + 2 + filter.end;
        token(base + cursor, base + filterStart, AnsibleTokenKind.jinjaExpression);
        token(base + filterStart, base + filterEnd, AnsibleTokenKind.jinjaFilter);
        cursor = filterEnd;
      }
      token(base + cursor, base + end, AnsibleTokenKind.jinjaExpression);
    }
    if (found >= 0) token(base + end, base + end + 2, AnsibleTokenKind.jinjaDelimiter);
    return found < 0 ? line.length : found + 2;
  }

  bool opens(String line, int i) =>
      i + 1 < line.length && (line.startsWith('{{', i) || line.startsWith('{%', i) || line.startsWith('{#', i));
  int? literalIndent;
  for (final line in ansibleSourceLines(source)) {
    final text = line.text;
    final literal = literalIndent != null && (text.trim().isEmpty || line.indent > literalIndent);
    if (!literal) literalIndent = null;
    var i = 0;
    final key = literal ? null : _yamlKey.firstMatch(text);
    if (key != null) {
      final name = key.group(2)!;
      final start = key.group(1)!.length;
      token(
        line.start + start,
        line.start + start + name.length,
        _directives.contains(name)
            ? AnsibleTokenKind.keyword
            : name.split('.').length >= 3
            ? AnsibleTokenKind.module
            : AnsibleTokenKind.key,
      );
      i = key.end;
    }
    if (literal) {
      var from = 0;
      while (i < text.length) {
        if (!opens(text, i)) {
          i++;
          continue;
        }
        token(line.start + from, line.start + i, AnsibleTokenKind.string);
        i = jinja(text, i, line.start);
        from = i;
      }
      token(line.start + from, line.start + text.length, AnsibleTokenKind.string);
      continue;
    }
    while (i < text.length) {
      if (opens(text, i)) {
        i = jinja(text, i, line.start);
        continue;
      }
      final c = text[i];
      if (c == '#' && (i == 0 || text[i - 1].trim().isEmpty)) {
        token(line.start + i, line.start + text.length, AnsibleTokenKind.comment);
        break;
      }
      if (c == '"' || c == "'") {
        final quote = c;
        var from = i++;
        while (i < text.length) {
          if (opens(text, i)) {
            token(line.start + from, line.start + i, AnsibleTokenKind.string);
            i = jinja(text, i, line.start);
            from = i;
            continue;
          }
          if (quote == '"' && text[i] == r'\') {
            i = (i + 2).clamp(0, text.length);
            continue;
          }
          if (text[i] == quote) {
            if (quote == "'" && i + 1 < text.length && text[i + 1] == quote) {
              i += 2;
              continue;
            }
            i++;
            break;
          }
          i++;
        }
        token(line.start + from, line.start + i, AnsibleTokenKind.string);
        continue;
      }
      if ((c == '&' || c == '*' || c == '!') && (i == 0 || text[i - 1].trim().isEmpty)) {
        final match = _anchor.matchAsPrefix(text, i);
        if (match != null) {
          token(line.start + i, line.start + match.end, AnsibleTokenKind.anchor);
          i = match.end;
          continue;
        }
      }
      if (i == 0 || _scalarBoundary.hasMatch(text[i - 1])) {
        final match = _scalar.matchAsPrefix(text, i);
        if (match != null) {
          token(line.start + i, line.start + match.end, AnsibleTokenKind.scalar);
          i = match.end;
          continue;
        }
      }
      i++;
    }
    if (RegExp(r':\s*[|>][+\-0-9]*\s*(?:#.*)?$').hasMatch(text)) literalIndent = line.indent;
  }
  return out;
}

TextSpan ansibleSyntaxSpan(
  String text,
  TextStyle? style,
  ColorScheme colors, {
  bool enabled = true,
  Iterable<AnsibleSyntaxToken>? tokens,
}) {
  if (!enabled) return TextSpan(text: text, style: style);
  final spans = <InlineSpan>[];
  var cursor = 0;
  for (final token in tokens ?? ansibleSyntaxTokens(text)) {
    if (token.start > cursor) spans.add(TextSpan(text: text.substring(cursor, token.start)));
    final color = switch (token.kind) {
      AnsibleTokenKind.comment => colors.onSurfaceVariant,
      AnsibleTokenKind.string => colors.tertiary,
      AnsibleTokenKind.scalar || AnsibleTokenKind.anchor => colors.secondary,
      AnsibleTokenKind.jinjaDelimiter || AnsibleTokenKind.jinjaFilter => colors.error,
      AnsibleTokenKind.jinjaExpression => colors.tertiary,
      _ => colors.primary,
    };
    spans.add(
      TextSpan(
        text: text.substring(token.start, token.end),
        style: TextStyle(
          color: color,
          fontWeight: token.kind == AnsibleTokenKind.keyword || token.kind == AnsibleTokenKind.module
              ? FontWeight.w600
              : null,
          fontStyle: token.kind == AnsibleTokenKind.comment ? FontStyle.italic : null,
        ),
      ),
    );
    cursor = token.end;
  }
  if (cursor < text.length) spans.add(TextSpan(text: text.substring(cursor)));
  return TextSpan(style: style, children: spans);
}

class AnsibleSyntaxController extends TextEditingController {
  AnsibleSyntaxController({super.text});
  bool highlight = true;
  List<GrammarRule>? grammar;
  Timer? _timer;
  int _revision = 0;
  (String, List<GrammarRule>)? _request;
  List<AnsibleSyntaxToken>? _custom;

  void _highlightExtension() {
    final rules = grammar, source = text;
    final request = rules == null || !highlight || source.length > 200000 ? null : (source, rules);
    if (_request == request) return;
    _request = request;
    _timer?.cancel();
    final rev = ++_revision;
    _custom = null;
    if (request == null || rules == null) return;
    _timer = Timer(const Duration(milliseconds: 200), () async {
      bool active() => _revision == rev;
      final matches = await grammarMatches(source, rules, active);
      if (!active() || matches.isEmpty) return;
      _custom = [
        for (final m in matches)
          AnsibleSyntaxToken(m.start, m.end, switch (m.scope.split('.').first) {
            'comment' => AnsibleTokenKind.comment,
            'string' => AnsibleTokenKind.string,
            'constant' || 'variable' => AnsibleTokenKind.scalar,
            'keyword' || 'storage' => AnsibleTokenKind.keyword,
            _ => AnsibleTokenKind.key,
          }),
      ];
      notifyListeners();
    });
  }

  TextSelection? _match;

  // TextField hides its native selection while the query field owns focus.
  void showMatch(TextSelection? value) {
    if (_match == value) return;
    _match = value;
    notifyListeners();
  }

  TextSpan _mark(TextSpan root, Color color) {
    final range = _match;
    if (range == null || range != selection || range.isCollapsed || !range.isValid) return root;
    var offset = 0;
    InlineSpan visit(InlineSpan span) {
      if (span is! TextSpan) return span;
      final value = span.text ?? '';
      final from = (range.start - offset).clamp(0, value.length);
      final to = (range.end - offset).clamp(0, value.length);
      offset += value.length;
      final children = span.children?.map(visit).toList();
      if (from == to && children == null) return span;
      return TextSpan(
        style: span.style,
        children: [
          if (from == to)
            TextSpan(text: value)
          else ...[
            if (from > 0) TextSpan(text: value.substring(0, from)),
            TextSpan(
              text: value.substring(from, to),
              style: TextStyle(backgroundColor: color),
            ),
            if (to < value.length) TextSpan(text: value.substring(to)),
          ],
          ...?children,
        ],
      );
    }

    return visit(root) as TextSpan;
  }

  String? language = 'yaml';
  static final _grammars = Highlight()..registerLanguages(builtinAllLanguages);
  (String, String, Brightness, TextStyle?)? _last;
  TextSpan? _span;

  @override
  void dispose() {
    _timer?.cancel();
    _revision++;
    _span = null;
    _last = null;
    super.dispose();
  }

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    if (withComposing && value.isComposingRangeValid && !value.composing.isCollapsed) {
      return super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    }
    final theme = Theme.of(context);
    return _mark(_syntax(style, theme), theme.colorScheme.primary.withValues(alpha: .32));
  }

  TextSpan _syntax(TextStyle? style, ThemeData theme) {
    _highlightExtension();
    if (_custom != null) return ansibleSyntaxSpan(text, style, theme.colorScheme, tokens: _custom);
    final lang = language;
    if (!highlight || lang == null || text.length > 200000) return TextSpan(text: text, style: style);
    if (lang == 'yaml' || lang == 'jinja') return ansibleSyntaxSpan(text, style, theme.colorScheme);
    final key = (text, lang, theme.brightness, style);
    if (key != _last) {
      final renderer = TextSpanRenderer(
        style,
        theme.brightness == Brightness.dark ? atomOneDarkTheme : atomOneLightTheme,
      );
      _grammars.highlight(code: text, language: lang).render(renderer);
      _span = renderer.span;
      _last = key;
    }
    return _span ?? TextSpan(text: text, style: style);
  }
}
