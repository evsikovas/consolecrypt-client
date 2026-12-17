import 'dart:async';
import 'dart:convert';

import 'package:consolecrypt/ai/ai_chat_controller.dart';
import 'package:consolecrypt/ai/ai_chat_screen.dart';
import 'package:consolecrypt/ai/code_blocks.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/ai_service.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/editor/editor_ai.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/editor/project_move_dialog.dart';
import 'package:consolecrypt/editor/ssh_project.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

class EditorAiPanel extends ConsumerStatefulWidget {
  const EditorAiPanel({super.key});

  @override
  ConsumerState<EditorAiPanel> createState() => _EditorAiPanelState();
}

class _EditorAiPanelState extends ConsumerState<EditorAiPanel> {
  bool general = false;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<EditorAiTarget?>(
    valueListenable: ref.watch(editorAiTargetProvider),
    builder: (context, target, _) {
      final l = context.l10n;
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GlassSegmented<bool>(
              inChrome: false,
              expand: true,
              semanticLabel: l.navAiChat,
              segments: [
                GlassSegment(value: false, label: l.editorTitle),
                GlassSegment(value: true, label: l.kubeAiGeneralChat),
              ],
              selected: general,
              onChanged: (v) => setState(() => general = v),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: general
                  ? const AiChatScreen(embedded: true)
                  : target == null
                  ? Center(child: Text(l.editorAiOpenFolder, textAlign: TextAlign.center))
                  : _EditorChat(key: ObjectKey(target.project), target: target),
            ),
          ],
        ),
      );
    },
  );
}

class _EditorChat extends ConsumerStatefulWidget {
  const _EditorChat({super.key, required this.target});
  final EditorAiTarget target;

  @override
  ConsumerState<_EditorChat> createState() => _EditorChatState();
}

class _EditorChatState extends ConsumerState<_EditorChat> {
  final input = TextEditingController();
  final scroll = ScrollController();
  String _providerKey(AiProviderConfig provider) =>
      jsonEncode([provider.id.value, provider.baseUrl, provider.chatModel]);
  StreamIterator<AiStreamEvent>? running;
  String? directory;
  bool choosing = false;
  int generation = 0;
  ({ObjectId id, String endpoint, String model})? grantee;
  ({String? path, ObjectId provider, bool include})? attachment;

  bool _includeFile(AiProviderConfig model) {
    final path = widget.target.activePath;
    if (path == null || (directory != null && !widget.target.project.paths.isWithin(directory!, path))) return false;
    final choice = attachment;
    if (choice != null && choice.path == path && choice.provider == model.id) return choice.include;
    return model.id == deviceLocalAiProviderId;
  }

  @override
  void initState() {
    super.initState();
    scrollToEnd();
  }

  @override
  void didUpdateWidget(_EditorChat oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.target.activePath != widget.target.activePath) attachment = null;
  }

  @override
  void dispose() {
    unawaited(running?.cancel());
    input.dispose();
    scroll.dispose();
    super.dispose();
  }

  void scrollToEnd() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && scroll.hasClients) scroll.jumpTo(scroll.position.maxScrollExtent);
  });

  Future<void> send(AiProviderConfig provider) async {
    final question = input.text.trim();
    if (choosing || running != null || question.isEmpty || ref.read(appStageProvider) != AppStage.unlocked) return;
    final target = widget.target;
    final identity = (id: provider.id, endpoint: provider.baseUrl, model: provider.chatModel);
    if (directory == null || grantee != identity) {
      setState(() => choosing = true);
      String? picked;
      try {
        picked = await showAppDialog<String>(
          context,
          secure: true,
          builder: (_) => ProjectMoveDialog.editorAccess(project: target.project),
        );
      } finally {
        if (mounted) setState(() => choosing = false);
      }
      if (!mounted ||
          picked == null ||
          ref.read(appStageProvider) != AppStage.unlocked ||
          !identical(ref.read(editorAiTargetProvider).value?.project, target.project)) {
        return;
      }
      setState(() {
        directory = picked;
        grantee = identity;
      });
    }
    final request = ++generation;
    final messages = target.history.open(_providerKey(provider), directory!);
    final host = target.project is SshProject ? (target.project as SshProject).host.id : null;
    final l = context.l10n;
    StreamIterator<AiStreamEvent>? stream;
    bool current() =>
        mounted &&
        generation == request &&
        identical(running, stream) &&
        ref.read(appStageProvider) == AppStage.unlocked &&
        identical(ref.read(editorAiTargetProvider).value?.project, target.project);
    try {
      final turn = target.capture(_includeFile(provider), directory!);
      if (turn.text != null && utf8.encode(turn.text!).length > 64 * 1024) throw EditorIssue.unsupported;
      final recent = messages.reversed
          .take(6)
          .toList()
          .reversed
          .map(
            (m) => ChatMessage.now(
              m.user ? ChatRole.user : ChatRole.assistant,
              String.fromCharCodes([m.text, ?m.notice].join('\n').runes.take(1000)),
            ),
          );
      stream = StreamIterator(
        ref
            .read(aiServiceProvider)
            .chat(
              providerId: provider.id,
              history: [...recent, ChatMessage.now(ChatRole.user, turn.prompt(question))],
              context: AiContextSelection(editor: true, hostId: host, selectedTerminalText: turn.text),
            ),
      );
      setState(() {
        running = stream;
        if (messages.length >= 100) messages.removeRange(0, messages.length - 98);
        messages.add((user: true, text: question, notice: null));
        input.clear();
      });
      scrollToEnd();
      while (await stream.moveNext()) {
        if (!current()) return;
        switch (stream.current) {
          case AiCompleted(:final fullText):
            final reply = parseEditorReply(fullText);
            if (reply.files.isNotEmpty) await turn.stage(reply.files, current);
            if (!current()) return;
            final notice = [
              if (reply.files.any((file) => file.path != turn.path)) l.editorAiCreated,
              for (final file in reply.files.where((f) => f.path != turn.path)) file.path,
              if (reply.files.any((file) => file.path == turn.path)) l.editorAiDrafts,
              for (final file in reply.files.where((f) => f.path == turn.path)) file.path,
            ].join('\n');
            setState(() => messages.add((user: false, text: reply.message, notice: notice.isEmpty ? null : notice)));
            return;
          case AiFailed(:final message):
            throw StateError(message);
          case AiDelta():
            break;
        }
      }
      if (current()) throw const FormatException();
    } catch (e) {
      if (!current()) return;
      final text = switch (e) {
        EditorIssue.changed => l.editorAiConflict,
        EditorIssue.invalidName || EditorIssue.outside => l.editorInvalidName,
        EditorIssue.unsupported => l.editorAiLimit,
        FormatException() => l.editorAiInvalidReply,
        _ => l.aiChatErrorRequestFailed,
      };
      setState(() => messages.add((user: false, text: '', notice: text)));
    } finally {
      if (mounted && identical(stream, running)) setState(() => running = null);
      await stream?.cancel();
      if (mounted) scrollToEnd();
    }
  }

  void _revoke() {
    final previous = running;
    setState(() {
      generation++;
      directory = null;
      grantee = null;
      attachment = null;
      running = null;
    });
    unawaited(previous?.cancel());
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final providers = ref.watch(aiProvidersProvider).value ?? const <AiProviderConfig>[];
    ref.watch(aiChatControllerProvider.select((s) => s.providerId));
    final chooser = ref.read(aiChatControllerProvider.notifier);
    final id = chooser.effectiveProviderId(providers);
    final model = providers.where((p) => p.id == id).firstOrNull;
    final messages = model == null ? const <EditorChatMessage>[] : widget.target.history.visible(_providerKey(model));
    final project = widget.target.project;
    final path = widget.target.activePath;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Icon(Icons.folder_outlined, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                directory == null || directory == project.root
                    ? project.paths.basename(project.root)
                    : project.paths.relative(directory!, from: project.root),
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            if (directory != null)
              GlassIconButton(
                key: const ValueKey('editor-ai-revoke'),
                icon: Icons.lock_open_outlined,
                tooltip: l.editorAiRevoke,
                onPressed: _revoke,
              ),
          ],
        ),
        Expanded(
          child: messages.isEmpty
              ? Center(child: Text(l.editorAiHint, textAlign: TextAlign.center))
              : ListView.separated(
                  controller: scroll,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  itemCount: messages.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 12),
                  itemBuilder: (_, i) => messages[i].user
                      ? Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: ContentSurface(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            child: SelectableText(messages[i].text),
                          ),
                        )
                      : _EditorAnswer(messages[i]),
                ),
        ),
        if (running != null) LinearProgressIndicator(minHeight: 2, semanticsLabel: l.navAiChat),
        if (path != null && model != null && (directory == null || project.paths.isWithin(directory!, path)))
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: FilterChip(
              avatar: const Icon(Icons.attach_file, size: 15),
              label: Text(l.editorAiAttach(project.paths.basename(path)), overflow: TextOverflow.ellipsis),
              selected: _includeFile(model),
              onSelected: running != null
                  ? null
                  : (on) => setState(() => attachment = (path: path, provider: model.id, include: on)),
            ),
          ),
        ContentSurface(
          kind: ContentSurfaceKind.inset,
          padding: const EdgeInsets.all(8),
          child: Column(
            children: [
              CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.enter): () {
                    if (model != null) unawaited(send(model));
                  },
                },
                child: TextField(
                  key: const ValueKey('editor-ai-input'),
                  controller: input,
                  minLines: 2,
                  maxLines: 5,
                  decoration: InputDecoration.collapsed(hintText: l.mobileMessageHint),
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: model == null
                        ? TextButton(onPressed: () => context.go(AppRoutes.settings), child: Text(l.sessionNoProvider))
                        : GlassSelect<ObjectId>(
                            value: model.id,
                            semanticLabel: l.aiChatProviderLabel,
                            items: [for (final p in providers) GlassSelectItem(value: p.id, label: p.chatModel)],
                            onChanged: (value) {
                              _revoke();
                              chooser.selectProvider(value);
                            },
                          ),
                  ),
                  GlassIconButton(
                    key: const ValueKey('editor-ai-send'),
                    icon: running == null ? Icons.arrow_upward_rounded : Icons.stop_rounded,
                    tooltip: running == null ? l.aiChatSend : l.aiChatStop,
                    onPressed: running != null
                        ? () {
                            final previous = running;
                            setState(() => running = null);
                            unawaited(previous?.cancel());
                          }
                        : model == null || choosing
                        ? null
                        : () => unawaited(send(model)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Keep file paths literal, even when the model leaves a code fence open.
class _EditorAnswer extends ConsumerWidget {
  const _EditorAnswer(this.message);
  final EditorChatMessage message;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = GlassTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (message.text.isNotEmpty)
          AnswerView(
            text: message.text,
            codeBuilder: (block) => ContentSurface(
              kind: ContentSurfaceKind.inset,
              padding: const EdgeInsets.all(8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          block.language ?? '',
                          overflow: TextOverflow.ellipsis,
                          style: tokens.typography.caption,
                        ),
                      ),
                      GlassIconButton(
                        size: 28,
                        iconSize: 16,
                        style: GlassIconButtonStyle.plain,
                        onPressed: () => copyPrivateWithNotice(context, ref, block.code),
                        icon: Icons.copy_rounded,
                        tooltip: context.l10n.commonCopy,
                      ),
                    ],
                  ),
                  SelectableText(block.code, style: tokens.typography.mono.copyWith(color: tokens.palette.label)),
                ],
              ),
            ),
          ),
        if (message.notice case final notice?) SelectableText(notice),
      ],
    );
  }
}
