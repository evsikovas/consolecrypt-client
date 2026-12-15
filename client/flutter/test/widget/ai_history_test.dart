import 'dart:convert';
import 'dart:io' as io;

import 'package:consolecrypt/ai/ai_chat_controller.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/sftp_service.dart';
import 'package:crypto/crypto.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(Navigator).first));

class _Files extends FileSelectorPlatform {
  List<XFile> next = <XFile>[];
  @override
  Future<List<XFile>> openFiles({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async => next;
}

class _Sftp extends Fake implements SftpService {
  final uploads = <({String path, String directory, int size, String sha256})>[];
  final jobs = <TransferJob>[];
  int connects = 0, disconnects = 0;

  @override
  Future<SftpSessionId> connect(ObjectId hostId) async {
    connects++;
    return SftpSessionId.generate();
  }

  @override
  Future<void> disconnect(SftpSessionId id) async {
    disconnects++;
  }

  @override
  Future<TransferId> upload(SftpSessionId id, {required String localPath, required String remoteDirectory}) async {
    final bytes = io.File(localPath).readAsBytesSync(), transfer = TransferId.generate();
    uploads.add((
      path: localPath,
      directory: remoteDirectory,
      size: bytes.length,
      sha256: sha256.convert(bytes).toString(),
    ));
    jobs.add(
      TransferJob(
        id: transfer,
        direction: TransferDirection.upload,
        sourcePath: localPath,
        destinationPath: '$remoteDirectory/archive.tgz',
        totalBytes: bytes.length,
        transferredBytes: bytes.length,
        state: TransferState.completed,
      ),
    );
    return transfer;
  }

  @override
  Stream<List<TransferJob>> watchTransfers() async* {
    yield List.unmodifiable(jobs);
  }
}

void main() {
  testWidgets('a skill completion inserts at the caret without sending the message', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    await tapKey(tester, 'nav-ai');
    final field = find.byKey(const ValueKey('ai-input'));
    final option = find.byKey(const ValueKey('ai-skill-cc-cli'));
    final fieldBounds = tester.getRect(field);
    final send = find.byKey(const ValueKey('ai-send'));
    final sendBounds = tester.getRect(send);
    await enterKey(tester, 'ai-input', r'using $c show hosts');
    final controller = tester.widget<TextField>(field).controller!;
    controller.selection = const TextSelection.collapsed(offset: 8);
    await tester.pump();
    expect(option, findsOneWidget);
    expect(tester.getRect(option).bottom, lessThan(fieldBounds.top));
    expect(tester.getRect(field), fieldBounds);
    expect(tester.getRect(send), sendBounds);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(controller.text, r'using $cc-cli show hosts');
    expect(controller.selection.extentOffset, 14);
    expect(option, findsNothing);
    await enterKey(tester, 'ai-input', r'$cc');
    await tester.tap(option);
    await tester.pump();
    expect(controller.text, r'$cc-cli ');
    expect(option, findsNothing);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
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

  testWidgets('arrow keys recall sent prompts and restore the current draft', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    await tapKey(tester, 'nav-ai');
    final container = _container(tester), now = DateTime.now();
    container
        .read(aiChatControllerProvider.notifier)
        .resume(
          AiConversation(
            id: ObjectId.generate(),
            providerId: ObjectId.generate(),
            title: 'Recall',
            messages: [
              ChatMessage.now(ChatRole.user, 'first prompt'),
              ChatMessage.now(ChatRole.assistant, 'first answer'),
              ChatMessage.now(ChatRole.user, 'second prompt'),
              ChatMessage.now(ChatRole.assistant, 'second answer'),
            ],
            createdAt: now,
            updatedAt: now,
          ),
        );
    await settle(tester);
    await enterKey(tester, 'ai-input', 'unsent draft');
    final field = tester.widget<TextField>(find.byKey(const ValueKey('ai-input')));
    field.focusNode!.requestFocus();
    field.controller!.selection = const TextSelection.collapsed(offset: 0);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    expect(field.controller!.text, 'second prompt');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    expect(field.controller!.text, 'first prompt');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    expect(field.controller!.text, 'second prompt');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    expect(field.controller!.text, 'unsent draft');
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('a local script attachment stays out of the visible prompt and can be removed', (tester) async {
    final original = FileSelectorPlatform.instance, files = _Files();
    FileSelectorPlatform.instance = files;
    addTearDown(() => FileSelectorPlatform.instance = original);
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    await tapKey(tester, 'nav-ai');
    FileSelectorPlatform.instance = files;
    final bytes = utf8.encode('#!/bin/sh\necho attached\n');
    files.next = [XFile.fromData(Uint8List.fromList(bytes), path: 'attached.sh', name: 'attached.sh')];
    await tapKey(tester, 'ai-attach-files');
    await settle(tester);
    expect(find.byKey(const ValueKey('ai-local-file-attached.sh')), findsOneWidget);
    await enterKey(tester, 'ai-input', r'$cc-cli upload and run the attached script on all servers');
    await tapKey(tester, 'ai-send');
    await settle(tester);
    final messages = _container(tester).read(aiChatControllerProvider).messages;
    expect(messages.first.content, contains('[attached.sh]'));
    expect(messages.first.content, isNot(contains(base64Encode(bytes))));
    expect(find.byKey(const ValueKey('ai-local-file-attached.sh')), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('a 2 MiB binary attachment opens a reviewed SFTP plan without starting transfer', (tester) async {
    final temporary = io.Directory.systemTemp.createTempSync('cc-ai-sftp-test-');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final bytes = Uint8List(2 * 1024 * 1024);
    bytes[0] = 0xff;
    bytes[100] = 0x80;
    final source = io.File('${temporary.path}${io.Platform.pathSeparator}archive.tgz');
    source.writeAsBytesSync(bytes);
    final digest = sha256.convert(bytes).toString();
    final original = FileSelectorPlatform.instance, files = _Files(), sftp = _Sftp();
    FileSelectorPlatform.instance = files;
    addTearDown(() => FileSelectorPlatform.instance = original);
    files.next = [XFile.fromData(bytes, path: source.path, name: 'archive.tgz')];
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend, overrides: [sftpServiceProvider.overrideWithValue(sftp)]);
    await tapKey(tester, 'nav-ai');
    FileSelectorPlatform.instance = files;
    await tapKey(tester, 'ai-attach-files');
    expect(find.byKey(const ValueKey('ai-local-file-archive.tgz')), findsOneWidget);
    await enterKey(tester, 'ai-input', r'$cc-cli upload the attached archive to all servers');
    await tapKey(tester, 'ai-send');
    final container = _container(tester), now = DateTime.now();
    const hostId = '00000000-0000-4000-8000-000000000001';
    final receipt = jsonEncode({
      'name': 'archive.tgz',
      'size': bytes.length,
      'sha256': digest,
      'directory': '/tmp',
      'hosts': [
        {'id': hostId, 'name': 'Server one'},
      ],
    });
    container
        .read(aiChatControllerProvider.notifier)
        .resume(
          AiConversation(
            id: ObjectId.generate(),
            providerId: ObjectId.generate(),
            title: 'SFTP',
            messages: [
              ChatMessage.now(ChatRole.user, r'$cc-cli upload the attached archive'),
              ChatMessage.now(ChatRole.assistant, 'CLI · sftp_upload · $receipt'),
            ],
            createdAt: now,
            updatedAt: now,
          ),
        );
    await settle(tester);
    expect(find.byKey(ValueKey('ai-sftp-upload-$digest')), findsOneWidget);
    expect(sftp.uploads, isEmpty);
    await tapKey(tester, 'ai-sftp-upload-$digest');
    expect(find.text('Upload this file through SFTP?'), findsOneWidget);
    expect(find.textContaining(source.path), findsWidgets);
    expect(find.textContaining('/tmp'), findsWidgets);
    await tapKey(tester, 'confirm-cancel');
    expect(sftp.uploads, isEmpty);
    expect(sftp.connects, 0);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('a CLI file receipt renders a verified save card and hides malformed bytes', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    await tapKey(tester, 'nav-ai');
    final container = _container(tester);
    final bytes = utf8.encode('#!/bin/sh\necho fixture\n');
    final digest = sha256.convert(bytes).toString();
    final receipt = jsonEncode({
      'host': 'pg-main',
      'name': 'server_info.sh',
      'size': bytes.length,
      'sha256': digest,
      'data': base64Encode(bytes),
      'mode': 448,
    });
    final now = DateTime.now();
    AiConversation conversation(String answer) => AiConversation(
      id: ObjectId.generate(),
      providerId: ObjectId.generate(),
      title: 'File',
      messages: [
        ChatMessage.now(ChatRole.user, r'$cc-cli read /root/server_info.sh'),
        ChatMessage.now(ChatRole.assistant, answer),
      ],
      createdAt: now,
      updatedAt: now,
    );
    container.read(aiChatControllerProvider.notifier).resume(conversation('CLI · file · $receipt'));
    await settle(tester);
    expect(find.text('server_info.sh'), findsOneWidget);
    expect(find.text(digest), findsOneWidget);
    expect(find.byKey(ValueKey('cli-file-save-$digest')), findsOneWidget);
    expect(find.textContaining(base64Encode(bytes)), findsNothing);

    final malformed = jsonDecode(receipt) as Map<String, dynamic>;
    malformed['data'] = base64Encode(utf8.encode('tampered'));
    container.read(aiChatControllerProvider.notifier).resume(conversation('CLI · file · ${jsonEncode(malformed)}'));
    await settle(tester);
    expect(find.byKey(ValueKey('cli-file-save-$digest')), findsNothing);
    expect(find.textContaining('unsupported action'), findsOneWidget);
    expect(find.textContaining(base64Encode(utf8.encode('tampered'))), findsNothing);

    container.read(aiChatControllerProvider.notifier).resume(conversation('CLI · copy_noop'));
    await settle(tester);
    expect(find.text('All destination files already exist. Nothing was copied.'), findsOneWidget);
    expect(tester.takeException(), isNull);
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
