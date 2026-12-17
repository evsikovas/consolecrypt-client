import 'dart:io';

import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/editor/editor_screen.dart';
import 'package:consolecrypt/editor/large_file_viewer.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/editor/workspace_code_editor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/test_app.dart';

void main() {
  testWidgets('local tree offers a viewer for a single-line JSON over the edit limit', (tester) async {
    final dir = Directory.systemTemp.createTempSync('cc-large-open-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File(p.join(dir.path, 'binary.dat')).writeAsBytesSync([0, 1]);
    File(p.join(dir.path, 'sample.json')).writeAsStringSync('{"data":"${'x' * editorFileLimit}","end":true}');
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(
      tester,
      backend,
      locale: AppLocale.ru,
      overrides: [editorFolderPickerProvider.overrideWithValue(() async => dir.path)],
    );
    Future<void> waitFor(bool Function() ready) async {
      for (var i = 0; i < 120; i++) {
        await tester.pump(const Duration(milliseconds: 32));
        if (ready()) return;
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      }
      fail('Timed out waiting for editor');
    }

    await tapKey(tester, 'nav-editor');
    await settle(tester);
    final l = tester.element(find.byType(EditorScreen)).l10n;
    await tester.tap(find.text(l.editorOpen).first);
    await waitFor(() => find.text('sample.json').evaluate().isNotEmpty);
    await tester.tap(find.text('sample.json'));
    await waitFor(() => find.text(l.editorViewLarge).evaluate().isNotEmpty);
    expect(find.text(l.editorUnsupported), findsNothing);
    expect(find.textContaining('4 МиБ'), findsNothing);
    await settle(tester);
    await tester.tap(find.text(l.commonOpen).last);
    final pane = find.descendant(of: find.byType(LargeFileViewer), matching: find.byType(WorkspaceCodeEditor));
    await waitFor(
      () => pane.evaluate().isNotEmpty && tester.widget<WorkspaceCodeEditor>(pane).controller.text.isNotEmpty,
    );
    final viewer = tester.widget<WorkspaceCodeEditor>(pane);
    expect(viewer.readOnly, isTrue);
    expect(viewer.controller.text, startsWith('{"data":'));
    await tester.tap(find.byTooltip(l.editorViewLast));
    await waitFor(() => viewer.controller.text.endsWith('"end":true}'));
    expect(find.text(l.editorUnsupported), findsNothing);
    expect(find.textContaining('4 МиБ'), findsNothing);
    await tester.tap(find.text('binary.dat'));
    await waitFor(() => find.text(l.editorBinaryFile).evaluate().isNotEmpty);
    expect(find.textContaining('4 МиБ'), findsNothing);
    expect(viewer.controller.text, endsWith('"end":true}'));
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
