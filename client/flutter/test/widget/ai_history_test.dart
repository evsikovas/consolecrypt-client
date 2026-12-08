import 'package:consolecrypt/ai/ai_chat_controller.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(Navigator).first));

void main() {
  testWidgets('a skill completion inserts at the caret without sending the message', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    await tapKey(tester, 'nav-ai');
    final field = find.byKey(const ValueKey('ai-input'));
    final option = find.byKey(const ValueKey('ai-skill-cc-cli'));
    await enterKey(tester, 'ai-input', r'using $c show hosts');
    final controller = tester.widget<TextField>(field).controller!;
    controller.selection = const TextSelection.collapsed(offset: 8);
    await tester.pump();
    expect(option, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(controller.text, r'using $cc-cli show hosts');
    expect(controller.selection.extentOffset, 14);
    expect(option, findsNothing);
    await enterKey(tester, 'ai-input', r'$');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(option, findsNothing);
    expect(_container(tester).read(aiChatControllerProvider).messages, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  testWidgets('a cc-cli plan in the transcript opens its review panel', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    await tapKey(tester, 'nav-ai');
    final container = _container(tester);
    const run = '0123456789abcdef0123456789abcdef';
    final now = DateTime.now();
    container
        .read(aiChatControllerProvider.notifier)
        .resume(
          AiConversation(
            id: ObjectId.generate(),
            providerId: ObjectId.generate(),
            title: 'Review',
            messages: [
              ChatMessage.now(ChatRole.user, r'$cc-cli stop web'),
              ChatMessage.now(ChatRole.assistant, 'CLI · pending · $run'),
            ],
            createdAt: now,
            updatedAt: now,
          ),
        );
    await settle(tester);
    expect(find.text(run), findsOneWidget);
    final open = find.widgetWithText(TextButton, 'CLI access');
    await tester.ensureVisible(open);
    await tester.tap(open);
    await settle(tester);
    expect(container.read(workspaceToolsProvider).selected, WorkspaceTool.cliAccess);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('a conversation from the history comes back and goes on', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    final c = _container(tester);
    await tapKey(tester, 'nav-ai');
    await enterKey(tester, 'ai-input', 'How do I check disk usage?');
    await tapKey(tester, 'ai-send');
    expect(c.read(aiChatControllerProvider).messages, hasLength(2));
    await tapKey(tester, 'ai-new-conversation');
    expect(c.read(aiChatControllerProvider).messages, isEmpty);

    await tapKey(tester, 'ai-history');
    expect(find.byKey(const ValueKey('ai-history-dialog')), findsOneWidget);
    expect(find.text('How do I check disk usage?'), findsOneWidget);
    expect(find.textContaining('2 messages'), findsOneWidget);
    expect(find.textContaining('until the vault locks'), findsOneWidget);
    await tester.tap(find.text('How do I check disk usage?'));
    await settle(tester);
    expect(find.byKey(const ValueKey('ai-history-dialog')), findsNothing);
    final restored = c.read(aiChatControllerProvider).messages;
    expect(restored.map((m) => m.role), [ChatRole.user, ChatRole.assistant]);
    expect(restored.first.content, 'How do I check disk usage?');

    // The next question continues the same conversation.
    await enterKey(tester, 'ai-input', 'And memory?');
    await tapKey(tester, 'ai-send');
    final listed = await backend.ai.listConversations();
    expect(listed, hasLength(1));
    expect(listed.single.messages, hasLength(4));

    // Deleting it from the history.
    await tapKey(tester, 'ai-history');
    await tapKey(tester, 'ai-history-delete-${listed.single.id.value}');
    expect(find.byKey(const ValueKey('ai-history-empty')), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
