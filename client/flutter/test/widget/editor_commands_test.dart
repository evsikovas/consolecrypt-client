import 'package:consolecrypt/app/theme.dart';
import 'package:consolecrypt/automation/ansible_editor_controller.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/editor/edit_commands.dart';
import 'package:consolecrypt/editor/editor_extensions.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/editor/quick_open.dart';
import 'package:consolecrypt/editor/text_changes.dart';
import 'package:consolecrypt/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart' show RenderEditable;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'ansible_code_editor_test.dart' show ctrl, harness;

class _Files extends ProjectFiles {
  _Files() : super('/demo', p.posix);
  @override
  Future<List<ProjectEntry>> children(String path) async => [
    if (path == root) ...[
      (path: '/demo/folder', directory: true),
      (path: '/demo/nginx.conf', directory: false),
    ] else
      (path: '/demo/folder/nginx.conf', directory: false),
  ];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Native implements RustLibApi {
  @override
  Future<String> crateApiEditorEditorRegex({
    required String text,
    required String query,
    required String replacement,
    required bool caseSensitive,
  }) async {
    if (query == '(') return 'false';
    return '[[3,6,"RED"],[7,10,"RED"]]';
  }

  @override
  Future<String> crateApiEditorEditorDiff({required String before, required String after}) async =>
      '[[0,1,0,1],[2,3,2,3]]';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _app(Widget body) => MaterialApp(
  theme: AppTheme.dark(platform: TargetPlatform.windows),
  locale: const Locale('en'),
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  home: Scaffold(body: body),
);

void main() {
  testWidgets('diff shows separate changes and returns only the selected range', (tester) async {
    RustLib.initMock(api: _Native());
    addTearDown(RustLib.dispose);
    Hunk? selected;
    await tester.pumpWidget(
      _app(
        TextChanges(
          before: 'a\nmiddle\nc',
          after: 'A\nmiddle\nC',
          caption: 'values.yaml',
          onRevert: (h) => selected = h,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('middle', findRichText: true), findsNothing);
    expect(find.byTooltip('Revert this change'), findsNWidgets(2));
    await tester.tap(find.byTooltip('Revert this change').last);
    expect(selected, (oldStart: 2, oldEnd: 3, start: 2, end: 3));
  });
  testWidgets('quick open searches nested paths and accepts keyboard selection', (tester) async {
    String? opened;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              opened = await showDialog<String>(
                context: context,
                builder: (_) => QuickOpen(project: _Files(), initial: const [], expanded: const []),
              );
            },
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('folder/nginx.conf'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'nginx');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(opened, '/demo/nginx.conf');
  });
  const field = ValueKey('automation-editor');
  testWidgets('Tab expands a YAML snippet, then selects the next field', (tester) async {
    final raw = TextEditingController(text: '  task');
    await tester.pumpWidget(harness(raw));
    await tester.tap(find.byKey(field));
    raw.selection = const TextSelection.collapsed(offset: 6);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(raw.selection.textInside(raw.text), 'Install package');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(raw.selection.textInside(raw.text), 'nginx');
    expect(raw.text, contains('\n    ansible.builtin.package:'));
  });
  testWidgets('Ctrl+D uses every selected occurrence for the next text input', (tester) async {
    final raw = TextEditingController(text: 'red red');
    await tester.pumpWidget(harness(raw));
    await tester.tap(find.byKey(field));
    raw.selection = const TextSelection.collapsed(offset: 1);
    await tester.pump();
    await ctrl(tester, LogicalKeyboardKey.keyD);
    await ctrl(tester, LogicalKeyboardKey.keyD);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: 'X red', selection: TextSelection.collapsed(offset: 1)),
    );
    await tester.pump();
    expect(raw.text, 'X X');
  });
  testWidgets('Alt click adds a second insertion point at the pointed character', (tester) async {
    final raw = TextEditingController(text: 'one\ntwo');
    await tester.pumpWidget(harness(raw));
    await tester.tap(find.byKey(field), kind: PointerDeviceKind.mouse);
    raw.selection = const TextSelection.collapsed(offset: 0);
    await tester.pump();
    final RenderEditable render = tester.state<EditableTextState>(find.byType(EditableText)).renderEditable;
    final caret = render.getLocalRectForCaret(const TextPosition(offset: 4));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.tapAt(render.localToGlobal(caret.center), kind: PointerDeviceKind.mouse);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: 'Xone\ntwo', selection: TextSelection.collapsed(offset: 1)),
    );
    await tester.pump();
    expect(raw.text, 'Xone\nXtwo');
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  test('grammar highlights are ordered and never overlap', () async {
    RustLib.initMock(api: _Native());
    addTearDown(RustLib.dispose);
    final matches = await grammarMatches('😀 red red', [
      (scope: 'keyword', pattern: 'red'),
      (scope: 'constant', pattern: 'red'),
    ], () => true);
    expect(matches.map((m) => m.start), [3, 7]);
  });
  const query = ValueKey('editor-query');
  const replacement = ValueKey('editor-replacement');

  testWidgets('find and replace all uses the source even when folded and is one undo step', (tester) async {
    const original = 'tasks:\n  - name: 🚀 alpha\n  - name: ALPHA\n';
    final raw = TextEditingController(text: original);
    final commands = AnsibleEditorViewController();
    await tester.pumpWidget(harness(raw, commands: commands));
    await tester.tap(find.byKey(field));
    commands.collapseAll();
    await tester.pump();
    await ctrl(tester, LogicalKeyboardKey.keyH);
    await tester.enterText(find.byKey(query), 'alpha');
    await tester.pump(const Duration(milliseconds: 160));
    expect(raw.selection.textInside(raw.text).toLowerCase(), 'alpha');
    expect(find.textContaining('/2'), findsOneWidget);
    await tester.enterText(find.byKey(replacement), 'beta');
    await tester.pump(const Duration(milliseconds: 160));
    await tester.tap(find.text('Replace all'));
    await tester.pump(const Duration(milliseconds: 160));
    expect(raw.text, 'tasks:\n  - name: 🚀 beta\n  - name: beta\n');
    commands.undo();
    await tester.pump(const Duration(milliseconds: 160));
    expect(raw.text, original);
  });

  testWidgets('read-only search, navigation and escape never modify the buffer', (tester) async {
    const original = 'one\ntwo\nthree';
    final raw = TextEditingController(text: original);
    await tester.pumpWidget(harness(raw, readOnly: true));
    await tester.tap(find.byKey(field));
    await ctrl(tester, LogicalKeyboardKey.keyF);
    await tester.enterText(find.byKey(query), 'two');
    await tester.pump(const Duration(milliseconds: 160));
    expect(raw.selection.textInside(raw.text), 'two');
    expect(find.byKey(replacement), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(query), findsNothing);
    await ctrl(tester, LogicalKeyboardKey.keyG);
    await tester.enterText(find.byKey(query), '3');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(raw.selection.start, 8);
    expect(raw.text, original);
  });

  testWidgets('regular expression replacements use UTF-16 offsets and reject invalid patterns', (tester) async {
    RustLib.initMock(api: _Native());
    addTearDown(RustLib.dispose);
    final raw = TextEditingController(text: '🚀 red red');
    await tester.pumpWidget(harness(raw));
    await tester.tap(find.byKey(field));
    await ctrl(tester, LogicalKeyboardKey.keyH);
    await tester.tap(find.byTooltip('Regular expression'));
    await tester.enterText(find.byKey(query), '(');
    await tester.pump(const Duration(milliseconds: 160));
    await tester.pump();
    expect(find.text('Invalid or excessively complex pattern.'), findsOneWidget);
    expect(raw.text, '🚀 red red');
    await tester.enterText(find.byKey(query), '(red)');
    await tester.enterText(find.byKey(replacement), r'\U$1');
    await tester.pump(const Duration(milliseconds: 160));
    await tester.pump();
    await tester.tap(find.text('Replace all'));
    await tester.pump(const Duration(milliseconds: 160));
    expect(raw.text, '🚀 RED RED');
  });

  testWidgets('comment shortcut respects the end-of-line selection boundary', (tester) async {
    final raw = TextEditingController(text: '  a\n  b\nc');
    await tester.pumpWidget(harness(raw));
    await tester.tap(find.byKey(field));
    raw.selection = const TextSelection(baseOffset: 0, extentOffset: 8);
    await tester.pump();
    await ctrl(tester, LogicalKeyboardKey.slash);
    expect(raw.text, '  # a\n  # b\nc');
    await ctrl(tester, LogicalKeyboardKey.slash);
    expect(raw.text, '  a\n  b\nc');
  });

  test('indentation and paired delimiters respect Unicode, tabs and composition', () {
    expect(indentUnit('a\n  b\n    c', 'rust'), '  ');
    expect(indentUnit('a\n\tb\n\tc', 'rust'), '\t');
    final formatter = CodePairs('  ', 'yaml');
    TextEditingValue at(String text, int i) => TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: i),
    );
    expect(formatter.formatEditUpdate(at('🚀 ', 3), at('🚀 (', 4)), at('🚀 ()', 4));
    expect(formatter.formatEditUpdate(at('{}', 1), at('{\n}', 2)), at('{\n  \n}', 4));
    expect(formatter.formatEditUpdate(at('{}', 1), at('{}}', 2)), at('{}', 2));
    final composing = at('(', 1).copyWith(composing: const TextRange(start: 0, end: 1));
    expect(formatter.formatEditUpdate(at('', 0), composing), composing);
  });

  test('revert only selected hunk including insertion and final newline', () {
    expect(revertHunk('a\nb\nc\n', 'a\nB\nC\n', (oldStart: 1, oldEnd: 2, start: 1, end: 2)), 'a\nb\nC\n');
    expect(revertHunk('a\n', 'a', (oldStart: 1, oldEnd: 2, start: 1, end: 1)), 'a\n');
    expect(revertHunk('a', 'x\na', (oldStart: 0, oldEnd: 0, start: 0, end: 1)), 'a');
  });

  test('quick open ranks exact file names, prefixes and subsequences', () {
    expect(fileScore('etc/nginx', 'nginx'), 0);
    expect(fileScore('etc/nginx.conf', 'nginx'), 1);
    expect(fileScore('etc/nginx.conf', 'ngc'), isNotNull);
    expect(fileScore('etc/ssh/config', 'ngc'), isNull);
  });
}
