import 'dart:convert';

import 'package:consolecrypt/editor/editor_language.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/src/rust/api/editor.dart' as native;
import 'package:path/path.dart' as p;

typedef GrammarRule = ({String scope, String pattern});
typedef GrammarMatch = ({int start, int end, String scope});

/// Declarative contributions only. Never load an extension's executable entry points.
class EditorExtension {
  final _languages = <String, String>{};
  final _snippets = <String, Map<String, String>>{};
  final _grammars = <String, List<GrammarRule>>{};
  String _language(String name) => _languages[p.extension(name).toLowerCase()] ?? editorLanguage(name) ?? 'plaintext';
  Map<String, String> snippetsFor(String name) => {...?_snippets['*'], ...?_snippets[_language(name)]};
  List<GrammarRule>? grammarFor(String name) => _grammars[_language(name)];

  static String _id(String id) => id == 'shellscript' ? 'bash' : id;
  static Iterable<String> _strings(Object? v) => v is String
      ? [v]
      : v is List
      ? v.whereType<String>()
      : const [];
  static Iterable<Map<String, dynamic>> _entries(Object? v) =>
      v is List ? v.whereType<Map<String, dynamic>>() : const [];

  static Future<EditorExtension?> load(String root) async {
    final files = await ProjectFiles.open(root);
    var budget = 8 * 1024 * 1024, count = 0;
    Future<Map<String, dynamic>?> read(Object? relative) async {
      if (relative is! String || p.isAbsolute(relative) || ++count > 48 || budget <= 0) return null;
      final path = p.normalize(p.join(files.root, relative));
      if (!p.isWithin(files.root, path)) return null;
      try {
        final file = await files.read(path);
        budget -= file.bytes.length;
        if (budget < 0) return null;
        final json = jsonDecode(file.text);
        return json is Map<String, dynamic> ? json : null;
      } on Exception {
        return null;
      }
    }

    final manifest = await read('package.json');
    final contributes = manifest?['contributes'];
    if (contributes is! Map<String, dynamic>) return null;
    final result = EditorExtension();
    for (final language in _entries(contributes['languages'])) {
      final id = language['id'];
      if (id is! String) continue;
      for (final ext in _strings(language['extensions'])) {
        result._languages[ext.toLowerCase()] = _id(id);
      }
    }
    var remaining = 512;
    for (final entry in _entries(contributes['snippets'])) {
      if (remaining <= 0) break;
      final data = await read(entry['path']);
      if (data == null) continue;
      for (final snippet in data.values.whereType<Map<String, dynamic>>()) {
        if (remaining <= 0) break;
        final body = _strings(snippet['body']).join('\n');
        if (body.isEmpty || body.length > 16384) continue;
        final ids = _strings(entry['language'] ?? snippet['scope'] ?? '*').expand((v) => v.split(',')).take(16);
        for (final prefix in _strings(snippet['prefix']).take(16)) {
          if (prefix.isEmpty || prefix.length > 120) continue;
          for (final id in ids) {
            if (remaining-- <= 0) break;
            (result._snippets[_id(id.trim())] ??= {})[prefix] = body;
          }
        }
      }
    }
    for (final entry in _entries(contributes['grammars'])) {
      final id = entry['language'];
      if (id is! String) continue;
      final data = await read(entry['path']);
      if (data == null) continue;
      final rules = grammarRules(data);
      if (rules.isNotEmpty) result._grammars[_id(id)] = rules;
    }
    return result._snippets.isEmpty && result._grammars.isEmpty ? null : result;
  }

  static List<GrammarRule> grammarRules(Map<String, dynamic> data) {
    final rules = <GrammarRule>[];
    final seen = <String>{};
    final repo = data['repository'];
    var budget = 1024;
    void visit(Map<String, dynamic> node, int depth) {
      if (depth > 24 || --budget < 0 || rules.length >= 48) return;
      final include = node['include'];
      if (include is String && include.startsWith('#') && repo is Map<String, dynamic> && seen.add(include)) {
        final ref = repo[include.substring(1)];
        if (ref is Map<String, dynamic>) visit(ref, depth + 1);
      }
      final name = node['name'], start = node['begin'], end = node['end'];
      final pattern = node['match'] ?? (start is String && end is String ? '(?s:(?:$start).*?(?:$end))' : null);
      if (name is String && pattern is String && pattern.isNotEmpty && pattern.length <= 1024) {
        rules.add((scope: name, pattern: pattern));
      }
      for (final child in _entries(node['patterns'])) {
        if (budget <= 0 || rules.length >= 48) break;
        visit(child, depth + 1);
      }
    }

    visit(data, 0);
    return rules;
  }
}

/// Use the bounded native regex engine. Unsupported Oniguruma patterns are ignored.
Future<List<GrammarMatch>> grammarMatches(String text, List<GrammarRule> rules, bool Function() active) async {
  final matches = <GrammarMatch>[];
  for (final rule in rules) {
    if (!active() || matches.length >= 10000) break;
    try {
      final json = jsonDecode(
        await native.editorRegex(text: text, query: '(?m:${rule.pattern})', replacement: '', caseSensitive: true),
      );
      if (json is! List) continue;
      for (final row in json.cast<List<Object?>>()) {
        final a = row[0] as int, b = row[1] as int;
        if (a < b) matches.add((start: a, end: b, scope: rule.scope));
        if (matches.length >= 10000) break;
      }
    } catch (_) {
      break;
    }
  }
  matches.sort((a, b) => a.start != b.start ? a.start.compareTo(b.start) : b.end.compareTo(a.end));
  var end = 0;
  return matches.where((m) {
    if (m.start < end) return false;
    end = m.end;
    return true;
  }).toList();
}
