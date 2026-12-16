import 'package:consolecrypt/app/theme.dart';
import 'package:consolecrypt/automation/ansible_code_editor.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/editor/code_decorations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('short playbooks keep natural line pitch without a viewport overlay', () {
    final short = MinimapLayout(1330, 6, 1330, 0);
    expect(short.track, 24);
    expect(short.thumb, 0);
    expect(short.offset(640, 0), 0);
  });
  testWidgets('minimap scales with each editor pane and reserves the same space for wrapping', (tester) async {
    final text = TextEditingController(text: 'key: ${'value ' * 40}');
    addTearDown(text.dispose);
    const mapKey = ValueKey('editor-minimap');
    for (final (width, expected) in [(800.0, 180.0), (480.0, 120.0), (320.0, 80.0), (316.0, 0.0)]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(platform: TargetPlatform.windows),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: SizedBox(
              width: width,
              child: AnsibleCodeEditor(controller: text, minimap: true, softWrap: true),
            ),
          ),
        ),
      );
      await tester.pump();
      final map = find.byKey(mapKey);
      final editor = tester.widget<CodeOverview>(find.byType(CodeOverview));
      expect(tester.getSize(find.byWidget(editor.child)).width, width - expected);
      if (expected == 0) {
        expect(map, findsNothing);
      } else {
        expect(tester.getSize(map).width, expected);
      }
    }
  });
  test('scroll position maps to both ends and preserves the grab offset', () {
    for (final rows in [200.0, 100000.0]) {
      final layout = MinimapLayout(800, rows, 800, rows * 20 - 800);
      expect(layout.top(0), 4);
      expect(layout.top(layout.extent) + layout.thumb, closeTo(layout.track + 4, .001));
      final offset = layout.extent * .63;
      expect(layout.offset(layout.top(offset) + 7, 7), closeTo(offset, .001));
      expect(layout.offset(-50, 0), 0);
      expect(layout.offset(900, 0), layout.extent);
    }
  });

  testWidgets('folding a long block shrinks the map and removes scroll range', (tester) async {
    final text = TextEditingController(text: '- name: test\n${'  key: value\n' * 90}- name: end');
    addTearDown(text.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(platform: TargetPlatform.windows),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(body: AnsibleCodeEditor(controller: text, minimap: true)),
      ),
    );
    await tester.pumpAndSettle();
    final scroll = tester.widget<CodeOverview>(find.byType(CodeOverview)).scroll;
    expect(scroll.position.maxScrollExtent, greaterThan(0));
    await tester.tap(find.byKey(const ValueKey('ansible-fold-1')));
    await tester.pumpAndSettle();
    expect(scroll.position.maxScrollExtent, 0);
    await tester.tap(find.byKey(const ValueKey('editor-minimap')));
    await tester.pump();
    expect(scroll.offset, 0);
  });
  for (final wrap in [false, true]) {
    testWidgets('map scrolls a long document by click and drag, wrap=$wrap', (tester) async {
      final text = TextEditingController(text: List.generate(250, (i) => '  key_$i: ${'value ' * 12}').join('\n'));
      addTearDown(text.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(platform: TargetPlatform.windows),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: AnsibleCodeEditor(controller: text, softWrap: wrap, minimap: true),
          ),
        ),
      );
      await tester.pump();
      final map = find.byKey(const ValueKey('editor-minimap'));
      final rect = tester.getRect(map);
      final scroll = tester.widget<CodeOverview>(find.byType(CodeOverview)).scroll;
      expect(scroll.position.maxScrollExtent, greaterThan(0));
      await tester.tapAt(rect.bottomCenter - const Offset(0, 2));
      await tester.pump();
      expect(scroll.offset, closeTo(scroll.position.maxScrollExtent, .01));
      await tester.dragFrom(rect.bottomCenter - const Offset(0, 8), Offset(0, -rect.height));
      await tester.pump();
      expect(scroll.offset, 0);
      text.text = '---\nname: example\n';
      await tester.pumpAndSettle();
      expect(scroll.position.maxScrollExtent, 0);
      await tester.tapAt(rect.center);
      await tester.pump();
      expect(scroll.offset, 0);
    });
  }
}
