import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:consolecrypt/ai/markdown_text.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/ai_service.dart';
import 'package:consolecrypt/editor/editor_ai.dart';
import 'package:consolecrypt/editor/editor_ai_panel.dart';
import 'package:consolecrypt/editor/editor_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

class _RecordedModel extends Fake implements AiService {
  String message = '';
  late List<EditorFileEdit> edits;
  AiContextSelection? contextSent;
  List<ChatMessage> turns = [];
  @override
  Stream<AiStreamEvent> chat({
    required ObjectId providerId,
    required List<ChatMessage> history,
    AiContextSelection context = AiContextSelection.none,
  }) async* {
    contextSent = context;
    turns = history;
    yield AiCompleted(
      fullText: jsonEncode({
        'message': message,
        'files': [
          for (final e in edits) {'path': e.path, 'content': e.content},
        ],
      }),
      report: const SanitizationReport(profile: PrivacyProfile.local, redactions: 0, remote: false),
    );
  }
}

void main() {
  test('editor chat restores earlier messages and preserves literal draft notices', () {
    final history = EditorChatHistory()
      ..restore({
        'last': {'model': 'root'},
        'threads': {
          jsonEncode(['model', 'root']): [
            [false, '**Previous**'],
          ],
        },
      });
    expect(history.visible('model').single.text, '**Previous**');
    history.open('model', 'root').add((user: false, text: '**Saved**', notice: 'my_file_name.py'));
    final restored = EditorChatHistory()..restore(jsonDecode(jsonEncode(history.snapshot())) as Map<String, dynamic>);
    expect(restored.visible('model'), history.visible('model'));
  });

  test('editor rejects paths outside the project, ambiguous targets and partial responses', () {
    for (final paths in [
      ['../file'],
      ['/tmp/file'],
      [r'C:\file'],
      ['.Git/config'],
      ['a', 'a/b'],
      ['a', 'A'],
      ['NUL.txt'],
      ['x.'],
    ]) {
      expect(
        () => parseEditorReply(
          jsonEncode({
            'files': [
              for (final p in paths) {'path': p, 'content': 'ok'},
            ],
          }),
        ),
        throwsA(anything),
      );
    }
    expect(() => parseEditorReply('{"files":['), throwsFormatException);
    expect(parseEditorReply('{"message":"Hello","files":[]}').message, 'Hello');
  });

  testWidgets('right editor chat opens Python and nested Helm drafts, checks conflicts and saves the chart', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('cc-editor-ai-');
    final subdir = Directory('${root.path}/sandbox')..createSync();
    final destination = Directory(subdir.resolveSymbolicLinksSync());
    var pickerPath = root.path;
    addTearDown(() => root.deleteSync(recursive: true));
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    final ai = _RecordedModel();
    final model = AiProviderConfig.draft(AiProviderKind.ollama);
    await pumpApp(
      tester,
      backend,
      locale: AppLocale.en,
      overrides: [
        editorFolderPickerProvider.overrideWithValue(() async => pickerPath),
        aiServiceProvider.overrideWithValue(ai),
        aiProvidersProvider.overrideWith((ref) => Stream.value([model])),
      ],
    );
    Future<void> wait(bool Function() condition) async {
      for (var i = 0; i < 600; i++) {
        await tester.pump(const Duration(milliseconds: 25));
        if (condition()) return;
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 12)));
      }
      fail(
        'Editor did not reach expected state. Files: ${root.listSync(recursive: true).map((e) => e.path)}. '
        'Messages: ${tester.widgetList<Text>(find.byType(Text)).map((w) => w.data).whereType<String>().toList().reversed.take(24)}',
      );
    }

    await tapKey(tester, 'nav-editor');
    final container = ProviderScope.containerOf(tester.element(find.byType(EditorScreen)));
    final l = tester.element(find.byType(EditorScreen)).l10n;
    await tester.tap(find.text(l.editorOpen).first);
    await wait(() => container.read(editorAiTargetProvider).value != null);
    container.read(workspaceToolsProvider.notifier).open(WorkspaceTool.ai);
    await settle(tester);
    Future<void> ask(String question, List<EditorFileEdit> edits, {bool grant = false}) async {
      ai.edits = edits;
      await tester.enterText(find.byKey(const ValueKey('editor-ai-input')), question);
      await tester.tap(find.byKey(const ValueKey('editor-ai-send')));
      await tester.pump();
      if (grant) {
        final directory = find.byKey(ValueKey(destination.path));
        await wait(() => directory.evaluate().isNotEmpty);
        await tester.tap(directory);
        await tester.pump();
        final allow = find.byKey(const ValueKey('editor-ai-allow'));
        await wait(() => tester.widget<FilledButton>(allow).onPressed != null);
        await tester.tap(allow);
        await tester.pump();
      }
      await wait(
        () =>
            find.byKey(const ValueKey('editor-ai-revoke')).evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).hitTestable().evaluate().isEmpty &&
            tester.widget<TextField>(find.byKey(const ValueKey('editor-ai-input'))).controller!.text.isEmpty,
      );
      expect(ai.contextSent?.editor, true);
    }

    final chart = [
      (path: 'Chart.yaml', content: 'apiVersion: v2\nname: sample\nversion: 0.1.0\n'),
      (path: 'values.yaml', content: 'replicas: 1\n'),
      (path: 'templates/service.yaml', content: 'apiVersion: v1\nkind: Service\n'),
    ];
    await ask('Create a Helm chart', chart, grant: true);
    await wait(
      () =>
          File('${destination.path}/templates/service.yaml').existsSync() &&
          File('${destination.path}/templates/service.yaml').readAsStringSync() == chart.last.content,
    );
    await wait(() => find.text('• service.yaml').evaluate().isEmpty);
    await tester.pump();
    for (final e in chart) {
      expect(File('${destination.path}/${e.path}').readAsStringSync(), e.content);
      expect(File('${root.path}/${e.path}').existsSync(), false);
    }
    await ask('Create a Python service', [(path: 'server.py', content: 'def status():\n    return "ready"\n')]);
    await wait(
      () =>
          File('${destination.path}/server.py').existsSync() &&
          container.read(editorAiTargetProvider).value?.activePath?.endsWith('server.py') == true,
    );
    final target = container.read(editorAiTargetProvider).value!;
    final stale = target.capture(true, destination.path);
    final path = target.activePath!;
    await tester.enterText(find.byKey(ValueKey(path)), 'unsaved text');
    await expectLater(stale.stage([(path: 'server.py', content: 'stale')], () => true), throwsA(anything));
    await tester.tap(find.text(l.editorAiAttach('server.py')));
    await ask('Update this buffer', [(path: 'server.py', content: 'edited text')]);
    expect(ai.contextSent?.selectedTerminalText, 'unsaved text');
    expect(container.read(editorAiTargetProvider).value!.capture(true, destination.path).text, 'edited text');
    await ask('Make another chart', [(path: 'unused.txt', content: 'x'), (path: 'Chart.yaml', content: 'overwrite')]);
    expect(find.text(l.editorAiConflict), findsOneWidget);
    expect(find.text('• unused.txt'), findsNothing);
    expect(File('${destination.path}/Chart.yaml').readAsStringSync(), chart.first.content);
    await tester.tap(find.text(l.kubeAiGeneralChat).last);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(EditorAiPanel), matching: find.text(l.editorTitle)).first);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('editor-ai-input')), findsOneWidget);
    expect(find.text(l.editorAiConflict), findsOneWidget);
    expect(find.byKey(const ValueKey('editor-ai-revoke')), findsNothing);
    ai.message = '**Details**\n1. Read `info.txt`\n```bash\n./server_info.sh\n```';
    await ask('Continue in the same folder', [], grant: true);
    await settle(tester);
    expect(find.descendant(of: find.byType(EditorAiPanel), matching: find.byType(MarkdownText)), findsWidgets);
    expect(find.text('Details', findRichText: true), findsOneWidget);
    expect(find.text('Read info.txt', findRichText: true), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is SelectableText && w.data == './server_info.sh'), findsOneWidget);
    expect(find.text(ai.message), findsNothing);
    expect(find.byKey(const ValueKey('ai-run')), findsNothing);
    ai.message = '';
    expect(ai.turns.any((m) => m.content == 'Make another chart'), isTrue);
    final otherFile = find.text('Chart.yaml').hitTestable().first;
    await tester.tap(otherFile);
    await wait(() => container.read(editorAiTargetProvider).value?.activePath?.endsWith('Chart.yaml') == true);
    expect(find.text('Continue in the same folder'), findsOneWidget);

    final originalProject = target.project.root;
    pickerPath = destination.path;
    await tester.tap(find.byTooltip(l.editorOpen).first);
    await wait(() => container.read(editorAiTargetProvider).value?.project.root == pickerPath);
    await tester.pump();
    expect(find.text('Continue in the same folder'), findsNothing);
    await tester.tap(find.byTooltip(originalProject).first);
    await wait(() => container.read(editorAiTargetProvider).value?.project.root == originalProject);
    await tester.pump();
    expect(find.text('Continue in the same folder'), findsOneWidget);
    expect(find.byKey(const ValueKey('editor-ai-revoke')), findsNothing);
    await ask('Resume the original project', [], grant: true);
    await tester.tap(find.byKey(const ValueKey('editor-ai-revoke')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('editor-ai-input')), 'Create notes.txt');
    await tester.tap(find.byKey(const ValueKey('editor-ai-send')));
    await wait(() => find.byKey(const ValueKey('editor-ai-allow')).evaluate().isNotEmpty);
    await tester.tap(find.text(l.commonCancel).last);
    expect(File('${destination.path}/notes.txt').existsSync(), false);
  });
}
