import 'package:consolecrypt/automation/ansible_editor_folding.dart';
import 'package:flutter/services.dart';

/// Offsets are always in the original UTF-16 document, including folded text.
class SourceStructure {
  final pairs = <int, int>{};
  final regions = <AnsibleFoldRegion>[];
  SourceStructure(String text, String? language) {
    if (text.length > 500000) return;
    final yaml = language == null || language == 'yaml' || language == 'jinja';
    if (yaml) regions.addAll(ansibleFoldRegions(text));
    final lines = ansibleSourceLines(text);
    if (lines.length > 20000) return;
    final opens = <(int, String, int)>[];
    final used = <int>{};
    final hash = yaml || const {'python', 'bash', 'ruby', 'powershell', 'dockerfile', 'ini', 'hcl'}.contains(language);
    final slash = !yaml && !const {'python', 'bash', 'ruby', 'ini', 'dockerfile'}.contains(language);
    const closing = {')': '(', ']': '[', '}': '{'};
    String quote = '';
    var block = false;
    void fold(int i, int last) {
      if (last <= i || !used.add(i)) return;
      final line = lines[i];
      regions.add(
        AnsibleFoldRegion(
          headerLine: i + 1,
          headerOffset: line.start,
          headerEnd: line.end,
          hiddenStart: line.end,
          hiddenEnd: lines[last].end,
          endLine: last + 1,
          indent: line.indent,
          task: false,
        ),
      );
    }

    final indents = <int>[];
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i], s = line.text;
      if (!yaml && s.trim().isNotEmpty) {
        while (indents.isNotEmpty && line.indent <= lines[indents.last].indent) {
          fold(indents.removeLast(), i - 1);
        }
        if (indents.length < 64 && RegExp(r'(:|then|do|else|try)\s*(#.*)?$').hasMatch(s)) indents.add(i);
      }
      for (var j = 0; j < s.length; j++) {
        final c = s[j], next = j + 1 < s.length ? s[j + 1] : '';
        if (block) {
          if (c == '*' && next == '/') {
            block = false;
            j++;
          }
          continue;
        }
        if (quote.isNotEmpty) {
          if (c == '\\') {
            j++;
            continue;
          }
          if (c == quote) quote = '';
          continue;
        }
        if (hash && c == '#' || slash && c == '/' && next == '/' || language == 'sql' && c == '-' && next == '-') break;
        if (slash && c == '/' && next == '*') {
          block = true;
          j++;
          continue;
        }
        if (c == "'" || c == '"' || c == '`') {
          quote = c;
          continue;
        }
        final offset = line.start + j;
        if ('([{'.contains(c)) {
          if (opens.length < 512) opens.add((offset, c, i));
        } else if (opens.isNotEmpty && closing[c] == opens.last.$2) {
          final open = opens.removeLast();
          pairs[open.$1] = offset;
          pairs[offset] = open.$1;
          if (!yaml && i > open.$3) fold(open.$3, i - 1);
        }
      }
      if (quote != '`') quote = '';
    }
    for (final i in indents) {
      fold(i, lines.last.text.isEmpty ? lines.length - 2 : lines.length - 1);
    }
    regions.sort((a, b) => a.headerOffset.compareTo(b.headerOffset));
  }
}

class CodeTemplate {
  CodeTemplate(String template) {
    final buffer = StringBuffer();
    var start = 0;
    for (final m in RegExp(r'\$(?:\{(\d+)(?::([^}]*))?\}|(\d+))').allMatches(template)) {
      final number = int.tryParse(m[1] ?? m[3]!);
      if (number == null) continue;
      buffer.write(template.substring(start, m.start));
      final from = buffer.length;
      buffer.write(m[2] ?? '');
      stops.add((number, TextSelection(baseOffset: from, extentOffset: buffer.length)));
      start = m.end;
    }
    buffer.write(template.substring(start));
    text = buffer.toString();
    stops.sort(
      (a, b) => a.$1 == 0
          ? (b.$1 == 0 ? 0 : 1)
          : b.$1 == 0
          ? -1
          : a.$1.compareTo(b.$1),
    );
  }
  late final String text;
  final stops = <(int, TextSelection)>[];
}

// l10n-ignore: Literal snippet trigger shared by completion and Tab expansion.
const composeSnippetKey = 'Docker Compose · service';

Map<String, String> templatesFor(String? lang) => switch (lang) {
  'yaml' || 'jinja' => const {
    'Ansible · task':
        // l10n-ignore: Ansible YAML source inserted into the document.
        r'- name: ${1:Install package}'
        '\n  ansible.builtin.package:\n    name: '
        r'${2:nginx}'
        '\n    state: present\n'
        r'$0',
    composeSnippetKey:
        'services:\n  '
        r'${1:web}:'
        '\n    image: '
        r'${2:nginx:alpine}'
        '\n    ports:\n      - "'
        r'${3:8080}:80"'
        '\n'
        r'$0',
    'Kubernetes · Service':
        // l10n-ignore: Kubernetes YAML keys and resource kind.
        'apiVersion: v1\nkind: Service\nmetadata:\n  name: '
        r'${1:web}'
        // l10n-ignore: Kubernetes service selector.
        '\nspec:\n  selector:\n    app: '
        r'${2:web}'
        '\n  ports:\n    - port: '
        r'${3:80}'
        '\n'
        r'$0',
  },
  'bash' => const {
    'if':
        'if '
        r'${1:condition}'
        '; then\n  '
        r'${2:echo ok}'
        '\nfi\n'
        r'$0',
    'for':
        'for '
        r'${1:item} in ${2:items}'
        '; do\n  '
        r'${3:echo "$item"}'
        '\ndone\n'
        r'$0',
  },
  'python' => const {
    'def':
        r'def ${1:name}(${2:args}):'
        '\n    '
        r'${3:pass}'
        '\n'
        r'$0',
    'if':
        r'if ${1:condition}:'
        '\n    '
        r'${2:pass}'
        '\n'
        r'$0',
  },
  'dockerfile' => const {
    'FROM':
        // l10n-ignore: Dockerfile instructions.
        r'FROM ${1:alpine:latest}'
        '\nWORKDIR /app\nCOPY . .\n'
        r'$0',
  },
  _ => const {
    'for':
        r'for (${1:condition}) {'
        '\n    '
        r'${2:body}'
        '\n}\n'
        r'$0',
  },
};

Iterable<String> suggestWords(String text, String? lang, String prefix) {
  final words = <String>{
    if (lang == 'yaml' || lang == 'jinja')
      // l10n-ignore: Literal completion keys for Kubernetes, Compose and Ansible.
      ...'apiVersion kind metadata name namespace labels spec selector containers image ports containerPort replicas template env volumeMounts volumes configMap resources limits requests services build environment restart depends_on networks hosts become tasks roles vars ansible.builtin.copy ansible.builtin.package ansible.builtin.service ansible.builtin.template when loop register state'
          .split(' '),
    if (lang == 'bash')
      ...'export echo printf set source read while do done then fi else case esac return function'.split(' '),
    if (lang == 'dockerfile') ...'FROM RUN WORKDIR COPY ADD CMD ENV EXPOSE ENTRYPOINT ARG USER'.split(' '),
    for (final m in RegExp(r'[A-Za-z_][\w.-]{1,80}').allMatches(text).take(10000)) m[0]!,
  };
  return words.where((s) => s != prefix && s.toLowerCase().startsWith(prefix.toLowerCase())).take(100);
}
