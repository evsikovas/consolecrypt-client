import 'dart:convert';
import 'dart:io';

import 'package:consolecrypt/automation/ansible_editor_controller.dart';
import 'package:consolecrypt/editor/editor_extensions.dart';
import 'package:consolecrypt/editor/merge_editor.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/editor/project_search.dart';
import 'package:consolecrypt/editor/source_tools.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  AnsibleEditorDocument make(String text, {int limit = 1024}) {
    final source = TextEditingController(text: text);
    addTearDown(source.dispose);
    final doc = AnsibleEditorDocument(source, maxBytes: limit, language: 'dart');
    addTearDown(doc.dispose);
    return doc;
  }

  test('select next edits all ranges with one undo, then supports multiple insertion points', () {
    final doc = make('word aa word');
    doc.selectRange(2, 2);
    doc.selectNext();
    expect(doc.selectedText, 'word');
    doc.selectNext();
    expect(doc.secondary.single.start, 8);
    doc.display.value = const TextEditingValue(text: 'X aa word', selection: TextSelection.collapsed(offset: 1));
    expect(doc.source.text, 'X aa X');
    expect(doc.secondary.single.start, 6);
    doc.undo();
    expect(doc.source.text, 'word aa word');
    doc.selectRange(0, 0);
    doc.addCaret(doc.selectedSource, const TextSelection.collapsed(offset: 8));
    doc.replaceSelection('>');
    expect(doc.source.text, '>word aa >word');
  });

  test('oversize multi-edit never applies only the first range', () {
    final doc = make('a a', limit: 4);
    doc.selectRange(0, 1);
    doc.selectNext();
    expect(doc.replaceSelection('123'), isFalse);
    expect(doc.source.text, 'a a');
  });

  test('snippet tab stops follow typed replacement and indentation', () {
    final doc = make('  ');
    doc.selectRange(2, 2);
    doc.insertTemplate(
      r'${1:first}'
      '\n'
      r'${2:second}$0',
    );
    expect(doc.selectedText, 'first');
    doc.replaceSelection('q');
    expect(doc.advanceStop(), isTrue);
    expect(doc.selectedText, 'second');
    doc.replaceSelection('value');
    expect(doc.advanceStop(), isTrue);
    expect(doc.source.text, '  q\n  value');
    expect(doc.selectedSource.start, doc.source.text.length);
    expect(doc.advanceStop(), isFalse);
  });

  test('line commands move a selection and duplicate without losing the final newline', () {
    final doc = make('a\nbb\nccc\n');
    doc.selectRange(2, 4);
    doc.lines(1);
    expect(doc.source.text, 'a\nccc\nbb\n');
    expect(doc.selectedText, 'bb');
    doc.lines(-1, duplicate: true);
    expect(doc.source.text, 'a\nccc\nbb\nbb\n');
    doc.undo();
    doc.lines(-1);
    expect(doc.source.text, 'a\nbb\nccc\n');
  });

  test('ignore braces in quoted text and comments when matching and folding', () {
    const input = 'f() {\n  print("}"); // {\n  work();\n}\n';
    final doc = make(input);
    expect(doc.structure.pairs[input.indexOf('{')], input.lastIndexOf('}'));
    doc.selectRange(9, 9);
    doc.foldCurrent();
    expect(doc.display.text, isNot(contains('work')));
    doc.expandAll();
    expect(doc.display.text, input);
    expect(SourceStructure('def f():\n  x = 1\nf()', 'python').regions.single.endLine, 2);
    expect(suggestWords('', 'yaml', 'ansible.builtin.'), contains('ansible.builtin.copy'));
  });

  test('merge accepts independent changes and detects overlapping edits and insertions', () {
    const first = (oldStart: 0, oldEnd: 1, start: 0, end: 1);
    const second = (oldStart: 1, oldEnd: 2, start: 1, end: 2);
    final items = mergeBlocks('a\nb\n', 'A\nb\n', 'a\nB\n', [first], [second]);
    expect(items.any((m) => m.conflict), isFalse);
    expect(items.expand((m) => m.automatic).join('\n'), 'A\nB\n');
    expect(mergeBlocks('a', 'A', 'B', [first], [first]).single.conflict, isTrue);
    expect(mergeBlocks('a', 'A', 'A', [first], [first]).single.conflict, isFalse);
    const insert = (oldStart: 0, oldEnd: 0, start: 0, end: 1);
    expect(mergeBlocks('a', 'A\na', 'B\na', [insert], [insert]).first.conflict, isTrue);
    expect(mergeBlocks('a', 'A', 'B', null, null).single.conflict, isTrue);
  });

  group('local project', () {
    late Directory dir;
    late ProjectFiles files;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('cc-tools-');
      files = await ProjectFiles.open(dir.path);
    });
    tearDown(() async {
      await dir.delete(recursive: true);
    });
    File file(String name) => File(p.normalize(p.join(files.root, name)));
    test('search prefers draft, resumes inside large files, skips binaries', () async {
      final path = file('draft').path;
      await file('draft').writeAsString('not on disk');
      await file('binary').writeAsBytes([0, 255]);
      await file('nested/sub.txt').create(recursive: true);
      await file('nested/sub.txt').writeAsString('first\n😀 NEEDLE');
      final batch = SearchBatch(files, {path: 'needle\n' * 202}, 'needle');
      await batch.read(() => true, () {});
      expect(batch.hits.length, 200);
      expect(batch.more, isTrue);
      await batch.read(() => true, () {});
      expect(batch.hits.length, 203);
      expect(batch.hits[201].line, 202);
      expect(batch.hits.last.offset, 9);
      expect(batch.hits.last.line, 2);
      expect(batch.skipped, isTrue);
      expect(batch.more, isFalse);
    });
    test('declarative snippets and local grammar references are language scoped', () async {
      await file('package.json').writeAsString(
        jsonEncode({
          'main': 'ignored.js',
          'contributes': {
            'languages': [
              {
                'id': 'sample',
                'extensions': ['.demo'],
              },
            ],
            'snippets': [
              {'language': 'sample', 'path': './snippets.json'},
              {'path': '../outside'},
            ],
            'grammars': [
              {'language': 'sample', 'path': './syntax.json'},
            ],
          },
        }),
      );
      await file('snippets.json').writeAsString(
        jsonEncode({
          'loop': {
            'prefix': ['loop', 'again'],
            'body': [r'${1:name}', r'$0'],
          },
        }),
      );
      await file('syntax.json').writeAsString(
        jsonEncode({
          'patterns': [
            {'include': '#keyword'},
            {'name': 'string.demo', 'begin': '"', 'end': '"'},
          ],
          'repository': {
            'keyword': {
              'patterns': [
                {'include': '#keyword'},
                {'name': 'keyword.demo', 'match': 'test'},
              ],
            },
          },
        }),
      );
      final data = (await EditorExtension.load(files.root))!;
      expect(
        data.snippetsFor('x.demo')['again'],
        r'${1:name}'
        '\n'
        r'$0',
      );
      expect(data.snippetsFor('other.py'), isEmpty);
      expect(data.grammarFor('x.demo')!.map((r) => r.scope), ['keyword.demo', 'string.demo']);
    });
    test('Git HEAD reads tracked bytes from a nested directory with spaces', () async {
      Future<void> git(List<String> args) async {
        final result = await Process.run('git', args, workingDirectory: files.root);
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }

      final target = file('my folder/some file.txt');
      await target.create(recursive: true);
      await target.writeAsString('original');
      await git(['init', '-q']);
      await git(['add', '.']);
      await git([
        '-c',
        'user.name=Test',
        '-c',
        'user.email=test@example.invalid',
        '-c',
        'commit.gpgsign=false',
        'commit',
        '-qm',
        'Initial',
      ]);
      await target.writeAsString('working');
      expect((await files.head(target.path))?.text, 'original');
      expect(await target.readAsString(), 'working');
      expect(await files.head(file('missing').path), isNull);
    });
  });
}
