import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:consolecrypt/ai/ai_chat_controller.dart';
import 'package:consolecrypt/ai/ai_history_dialog.dart';
import 'package:consolecrypt/ai/code_blocks.dart';
import 'package:consolecrypt/ai/terminal_attachment.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/l10n/labels.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/ai_service.dart';
import 'package:consolecrypt/core/services/sftp_service.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

const _maxLocalAttachments = 8;
const _maxLocalAttachmentBytes = 500 * 1024 * 1024;
const _maxLocalAttachmentTotalBytes = _maxLocalAttachments * _maxLocalAttachmentBytes;

final class _LocalAttachment {
  const _LocalAttachment({
    required this.name,
    required this.path,
    required this.size,
    required this.sha256,
    this.bytes,
    this.text,
  });
  final String name, path, sha256;
  final int size;
  final Uint8List? bytes;
  final String? text;
  bool get agentText => bytes != null && text != null;
}

final class _DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? digest;
  @override
  void add(crypto.Digest value) => digest = value;
  @override
  void close() {}
}

class AiChatScreen extends ConsumerStatefulWidget {
  const AiChatScreen({super.key, this.embedded = false});
  final bool embedded;

  @override
  ConsumerState<AiChatScreen> createState() => _AiChatScreenState();
}

class _AiChatScreenState extends ConsumerState<AiChatScreen> with WidgetsBindingObserver {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  late final _inputFocus = FocusNode(onKeyEvent: _onInputKey);
  TerminalSessionId? _selectionSession;
  TextRange? _skillRange;
  final _localAttachments = <_LocalAttachment>[];
  final _sentSftpFiles = <String, _LocalAttachment>{};

  Future<void> _pickFiles() async {
    try {
      final files = await openFiles();
      final next = <_LocalAttachment>[];
      var total = _localAttachments.fold<int>(0, (sum, file) => sum + file.size);
      for (final file in files) {
        if (_localAttachments.length + next.length >= _maxLocalAttachments) throw const FormatException('limit');
        final name = file.name;
        if (name.isEmpty ||
            name.length > 255 ||
            name.contains('/') ||
            name.contains('\\') ||
            _localAttachments.any((item) => item.name == name) ||
            next.any((item) => item.name == name)) {
          throw const FormatException('invalid');
        }
        final builder = BytesBuilder(copy: false);
        final digest = _DigestSink();
        final hash = crypto.sha256.startChunkedConversion(digest);
        var size = 0, small = true;
        await for (final chunk in file.openRead()) {
          size += chunk.length;
          if (size > _maxLocalAttachmentBytes) throw const FormatException('limit');
          hash.add(chunk);
          if (small) {
            if (builder.length + chunk.length <= 64 * 1024) {
              builder.add(chunk);
            } else {
              small = false;
              builder.clear();
            }
          }
        }
        hash.close();
        total += size;
        if (total > _maxLocalAttachmentTotalBytes) throw const FormatException('limit');
        Uint8List? bytes;
        String? text;
        if (small) {
          final candidate = builder.takeBytes();
          try {
            final decoded = utf8.decode(candidate, allowMalformed: false);
            if (!decoded.contains('\x00')) {
              bytes = candidate;
              text = decoded;
            }
          } on FormatException {
            // Binary files use the SFTP path below.
          }
        }
        if ((bytes == null || text == null) && file.path.isEmpty) throw const FormatException('invalid');
        next.add(
          _LocalAttachment(
            name: name,
            path: file.path,
            size: size,
            sha256: digest.digest!.toString(),
            bytes: bytes,
            text: text,
          ),
        );
      }
      if (mounted) setState(() => _localAttachments.addAll(next));
    } on FormatException catch (error) {
      if (mounted) {
        showSnack(
          context,
          error.message == 'limit' ? context.l10n.aiChatFileLimit : context.l10n.aiChatFileTextOnly,
          error: true,
        );
      }
    } catch (_) {
      if (mounted) showSnack(context, context.l10n.aiChatFileTextOnly, error: true);
    }
  }

  void _updateSkillHint() {
    final value = _input.value;
    TextRange? range;
    if (!AppPlatform.isMobile &&
        value.selection.isValid &&
        value.selection.isCollapsed &&
        value.composing.isCollapsed) {
      final end = value.selection.extentOffset;
      final prefix = value.text.substring(0, end);
      final token = RegExp(r'(?:^|\s)(\$[a-z-]*)$').firstMatch(prefix)?.group(1);
      if (token != null &&
          token != r'$cc-cli' &&
          r'$cc-cli'.startsWith(token) &&
          (end == value.text.length || value.text[end].trim().isEmpty) &&
          _skillContext(prefix.substring(0, end - token.length))) {
        range = TextRange(start: end - token.length, end: end);
      }
    }
    if (_skillRange != range) setState(() => _skillRange = range);
  }

  void _completeSkill() {
    final range = _skillRange;
    if (range == null) return;
    final text = _input.text;
    final suffix = range.end == text.length || text[range.end] != ' ' ? ' ' : '';
    _input.value = TextEditingValue(
      text: text.replaceRange(range.start, range.end, r'$cc-cli' + suffix),
      selection: TextSelection.collapsed(offset: range.start + r'$cc-cli'.length + 1),
    );
    _inputFocus.requestFocus();
  }

  void _focusAttachment() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && ref.read(terminalAttachmentProvider) != null) _inputFocus.requestFocus();
  });

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _input.addListener(_updateSkillHint);
    _focusAttachment();
  }

  @override
  void didChangeMetrics() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _input.removeListener(_updateSkillHint);
    _input.dispose();
    _scroll.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  Future<void> _openHistory(AiConversationHistory history, List<AiProviderConfig> providers) async {
    final conversation = await showAppDialog<AiConversation>(
      context,
      secure: true,
      builder: (_) => AiHistoryDialog(history: history, providers: providers),
    );
    if (conversation == null || !mounted) return;
    ref.read(aiChatControllerProvider.notifier).resume(conversation);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  bool _confirming = false;
  int? _recalled;
  TextEditingValue? _recallDraft;

  List<String> get _sentMessages => [
    for (final message in ref.read(aiChatControllerProvider).messages)
      if (message.role == ChatRole.user) message.content,
  ];

  KeyEventResult _onInputKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.arrowUp &&
        (_recalled != null ||
            _input.text.isEmpty ||
            _input.selection.isCollapsed && _input.selection.extentOffset == 0)) {
      _recallPrevious();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown && _recalled != null) {
      _recallNext();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _recallPrevious() {
    final messages = _sentMessages;
    if (messages.isEmpty || ref.read(aiChatControllerProvider).isStreaming) return;
    final next = (_recalled == null ? messages.length - 1 : _recalled! - 1).clamp(0, messages.length - 1);
    _recallDraft ??= _input.value;
    _recalled = next;
    _input.value = TextEditingValue(
      text: messages[next],
      selection: TextSelection.collapsed(offset: messages[next].length),
    );
    _inputFocus.requestFocus();
  }

  void _recallNext() {
    final messages = _sentMessages, current = _recalled;
    if (current == null) return;
    if (current + 1 < messages.length) {
      _recalled = current + 1;
      _input.value = TextEditingValue(
        text: messages[current + 1],
        selection: TextSelection.collapsed(offset: messages[current + 1].length),
      );
    } else {
      _input.value = _recallDraft ?? TextEditingValue.empty;
      _recalled = null;
      _recallDraft = null;
    }
    _inputFocus.requestFocus();
  }

  void _resetRecall() {
    _recalled = null;
    _recallDraft = null;
  }

  Future<void> _send() async {
    if (_confirming || _input.text.trim().isEmpty || ref.read(aiChatControllerProvider).isStreaming) return;
    final prompt = _input.text;
    final controller = ref.read(aiChatControllerProvider.notifier);
    final continuation = _routesToCli(prompt) ? null : ref.read(aiChatControllerProvider).cliClarificationId;
    if (continuation != null && {'отмена', 'cancel', 'cancelar', '取消'}.contains(prompt.trim().toLowerCase())) {
      controller.dismissCliClarification();
      _input.clear();
      _resetRecall();
      return;
    }
    final hostAtSend = ref.read(terminalTabsProvider).active?.host?.id;
    String? confirmedEndpoint;
    if (_routesToCli(prompt) || continuation != null) {
      AiProviderConfig? selected() {
        final items = ref.read(aiProvidersProvider).value ?? const <AiProviderConfig>[];
        final id = ref.read(aiChatControllerProvider.notifier).effectiveProviderId(items);
        return items.where((p) => p.id == id).firstOrNull;
      }

      final provider = selected();
      if (provider != null && (provider.isRemote || provider.provider == AiProviderKind.deepseek)) {
        final profile = ref.read(activeProfileProvider)?.id;
        final vault = ref.read(vaultStatusProvider).value?.vaultId;
        _confirming = true;
        try {
          final destination = Uri.tryParse(provider.baseUrl)?.host ?? '';
          final ok = await showConfirmDialog(
            context,
            secure: true,
            title: context.l10n.cliChatExternalTitle,
            message: context.l10n.cliChatExternalWarning(provider.name, destination),
            confirmLabel: context.l10n.aiChatSend,
          );
          if (!mounted) return;
          if (!ok) {
            if (continuation != null) controller.dismissCliClarification();
            return;
          }
          if (hostAtSend != ref.read(terminalTabsProvider).active?.host?.id ||
              (continuation != null && continuation != ref.read(aiChatControllerProvider).cliClarificationId) ||
              _input.text != prompt ||
              ref.read(activeProfileProvider)?.id != profile ||
              ref.read(vaultStatusProvider).value?.vaultId != vault) {
            return;
          }
          final current = selected();
          if (current?.id != provider.id ||
              current?.baseUrl != provider.baseUrl ||
              current?.chatModel != provider.chatModel) {
            return;
          }
          confirmedEndpoint = provider.baseUrl;
        } finally {
          _confirming = false;
        }
      }
    }
    final tab = ref.read(terminalTabsProvider).active;
    final attachment = ref.read(terminalAttachmentProvider);
    final selection = attachment?.sessionId == tab?.sessionId && attachment != null
        ? attachment.text
        : _selectionSession == tab?.sessionId
        ? tab?.selectedText
        : null;
    final localFiles = List<_LocalAttachment>.of(_localAttachments);
    final displayPrompt = localFiles.isEmpty
        ? prompt
        : '$prompt\n${localFiles.map((file) => '[${file.name}]').join(' ')}';
    final requestPrompt = StringBuffer(prompt);
    for (final file in localFiles) {
      if (file.agentText) {
        requestPrompt.write('\nCC_LOCAL_ATTACHMENT:');
        requestPrompt.write(
          jsonEncode({'name': file.name, 'size': file.size, 'sha256': file.sha256, 'data': base64Encode(file.bytes!)}),
        );
      } else {
        requestPrompt.write('\nCC_SFTP_ATTACHMENT:');
        requestPrompt.write(jsonEncode({'name': file.name, 'size': file.size, 'sha256': file.sha256}));
        _sentSftpFiles[file.sha256] = file;
        if (_sentSftpFiles.length > 8) _sentSftpFiles.remove(_sentSftpFiles.keys.first);
      }
    }
    final sending = ref
        .read(aiChatControllerProvider.notifier)
        .send(
          requestPrompt.toString(),
          displayText: displayPrompt,
          context: AiContextSelection(
            confirmedCliEndpoint: confirmedEndpoint,
            cliClarificationId: continuation,
            hostId: tab?.host?.id,
            selectedTerminalText: selection,
            shellTarget: tab?.isLocal == true ? tab!.target.shellType : null,
          ),
        );
    _input.clear();
    _resetRecall();
    setState(() => _localAttachments.clear());
    ref.read(terminalAttachmentProvider.notifier).clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
    await sending;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final state = ref.watch(aiChatControllerProvider);
    final controller = ref.read(aiChatControllerProvider.notifier);
    final providers = ref.watch(aiProvidersProvider).value ?? const <AiProviderConfig>[];
    final providerId = controller.effectiveProviderId(providers);
    final provider = providers.where((p) => p.id == providerId).firstOrNull;
    final tokens = GlassTokens.of(context);
    final t = tokens.typography;
    final activeTab = ref.watch(terminalTabsProvider.select((state) => state.active));
    // The mobile Scaffold has already consumed the MediaQuery bottom inset.
    final keyboardOpen = View.of(context).viewInsets.bottom > 0;
    final compactKeyboard = MediaQuery.sizeOf(context).width < 600 && keyboardOpen;
    final attachment = ref.watch(terminalAttachmentProvider);
    ref.listen(terminalAttachmentProvider, (previous, next) {
      if (next != null) {
        _selectionSession = null;
        _focusAttachment();
      }
    });
    ref.listen(terminalTabsProvider.select((state) => state.active?.sessionId), (previous, next) {
      if (previous != next) setState(() => _selectionSession = null);
    });
    ref.listen(terminalTabsProvider.select((state) => state.active?.host?.id), (previous, next) {
      if (previous != next) controller.dismissCliClarification();
    });
    // Streaming answers repaint constantly: all chrome stays static here (§3).
    return GlassBlurSuppressor(
      budget: GlassScope.of(context).budget,
      child: PageScaffold(
        embedded: widget.embedded,
        title: l10n.navAiChat,
        subtitle: null,
        actions: [
          if (ref.watch(aiServiceProvider) case final AiConversationHistory history)
            GlassIconButton(
              key: const ValueKey('ai-history'),
              tooltip: l10n.aiHistoryTitle,
              icon: Icons.history_rounded,
              onPressed: state.isStreaming ? null : () => unawaited(_openHistory(history, providers)),
            ),
          GlassIconButton(
            key: const ValueKey('ai-new-conversation'),
            tooltip: l10n.aiChatNewConversation,
            icon: Icons.refresh_rounded,
            onPressed: () {
              controller.clear();
              _resetRecall();
              setState(() {
                _localAttachments.clear();
                _sentSftpFiles.clear();
              });
              ref.read(terminalAttachmentProvider.notifier).clear();
            },
          ),
        ],
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ContentSurface(
                    padding: const EdgeInsets.symmetric(horizontal: GlassSpacing.s12),
                    child: state.messages.isEmpty && !state.isStreaming
                        ? Center(
                            child: Text(
                              activeTab == null ? l10n.sessionAskGeneral : l10n.sessionAsk,
                              textAlign: TextAlign.center,
                              style: t.bodyEmph.copyWith(color: tokens.secondaryLabel),
                            ),
                          )
                        : RepaintBoundary(
                            child: ScrollEdgeEffect(
                              bottom: true,
                              extent: 12,
                              child: ListView(
                                controller: _scroll,
                                padding: const EdgeInsets.symmetric(vertical: GlassSpacing.s8),
                                children: [
                                  for (final (i, m) in state.messages.indexed)
                                    _Bubble(
                                      message: m,
                                      stopped: state.stopped.contains(i),
                                      skillTurn:
                                          i > 0 &&
                                          (_isCliRequest(state.messages[i - 1]) || state.cliFollowups.contains(i - 1)),
                                      sftpFiles: _sentSftpFiles,
                                    ),
                                  if (state.isStreaming)
                                    _Bubble(
                                      message: ChatMessage.now(
                                        ChatRole.assistant,
                                        state.streaming!.isEmpty ? '…' : state.streaming!,
                                      ),
                                      streaming: true,
                                    ),
                                ],
                              ),
                            ),
                          ),
                  ),
                  if (_skillRange != null)
                    PositionedDirectional(
                      start: GlassSpacing.s8,
                      bottom: 0,
                      child: TextFieldTapRegion(
                        child: ActionChip(
                          key: const ValueKey('ai-skill-cc-cli'),
                          avatar: const Icon(Icons.terminal_rounded, size: 15),
                          label: const Text(r'$cc-cli'),
                          backgroundColor: tokens.surfaces.contentSolid,
                          side: BorderSide(color: tokens.surfaces.separator),
                          visualDensity: VisualDensity.compact,
                          onPressed: _completeSkill,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (state.error case final error?)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: GlassSpacing.s6),
                child: _errorBanner(l10n, error, state.errorDetail),
              ),
            if (state.lastReport?.remote == true && !state.isStreaming)
              Padding(
                padding: const EdgeInsets.only(top: GlassSpacing.s6),
                child: Tooltip(
                  message: describeSanitization(l10n, state.lastReport!),
                  child: Text(
                    '${l10n.sessionHidden} · ${state.lastReport!.redactions}',
                    style: t.caption.copyWith(color: tokens.secondaryLabel),
                  ),
                ),
              ),
            const SizedBox(height: GlassSpacing.s8),
            ContentSurface(
              kind: ContentSurfaceKind.inset,
              padding: const EdgeInsets.all(8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_localAttachments.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final file in _localAttachments)
                            InputChip(
                              key: ValueKey('ai-local-file-${file.name}'),
                              avatar: const Icon(Icons.description_outlined, size: 16),
                              label: Text('${file.name} · ${file.size} B'),
                              onDeleted: state.isStreaming
                                  ? null
                                  : () => setState(() => _localAttachments.remove(file)),
                            ),
                        ],
                      ),
                    ),
                  CallbackShortcuts(
                    bindings: {
                      const SingleActivator(LogicalKeyboardKey.enter): _skillRange == null ? _send : _completeSkill,
                      if (_skillRange != null) ...{
                        const SingleActivator(LogicalKeyboardKey.tab): _completeSkill,
                        const SingleActivator(LogicalKeyboardKey.escape): () => setState(() => _skillRange = null),
                      },
                    },
                    child: TextField(
                      key: const ValueKey('ai-input'),
                      controller: _input,
                      focusNode: _inputFocus,
                      minLines: compactKeyboard
                          ? 1
                          : MediaQuery.sizeOf(context).height < 600
                          ? 2
                          : 4,
                      maxLines: compactKeyboard
                          ? 2
                          : MediaQuery.sizeOf(context).height < 600
                          ? 4
                          : 8,
                      keyboardType: TextInputType.multiline,
                      decoration: InputDecoration.collapsed(
                        hintText: state.cliClarificationId != null
                            ? l10n.cliChatClarificationHint
                            : !AppPlatform.isMobile && provider != null
                            ? l10n.cliChatHint
                            : l10n.mobileMessageHint,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      GlassIconButton(
                        key: const ValueKey('ai-attach-files'),
                        tooltip: l10n.aiChatAttachFiles,
                        icon: Icons.attach_file_rounded,
                        size: 32,
                        iconSize: 18,
                        style: GlassIconButtonStyle.plain,
                        onPressed: state.isStreaming ? null : () => unawaited(_pickFiles()),
                      ),
                      const SizedBox(width: 2),
                      Tooltip(
                        message: provider == null
                            ? l10n.sessionNoProvider
                            : (provider.isRemote
                                  ? l10n.aiChatRemoteProviderNotice(
                                      provider.privacyProfile.localized(l10n),
                                      provider.privacyProfile.localizedDescription(l10n),
                                    )
                                  : l10n.aiChatLocalModelNotice),
                        child: Icon(
                          provider?.isRemote == true ? Icons.public_rounded : Icons.computer_rounded,
                          size: 16,
                          color: provider == null
                              ? tokens.palette.warning
                              : state.isStreaming
                              ? tokens.palette.success
                              : tokens.secondaryLabel,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: provider != null && providerId != null
                            ? GlassSelect<ObjectId>(
                                key: const ValueKey('ai-provider'),
                                value: providerId,
                                semanticLabel: l10n.aiChatProviderLabel,
                                items: [
                                  for (final p in providers)
                                    GlassSelectItem(
                                      value: p.id,
                                      label:
                                          '${p.id == deviceLocalAiProviderId ? l10n.localAiTitle : p.name} · ${p.chatModel}',
                                    ),
                                ],
                                onChanged: controller.selectProvider,
                              )
                            : TextButton(
                                onPressed: () => context.go(AppRoutes.settings),
                                child: Text(l10n.sessionNoProvider),
                              ),
                      ),
                      if (state.cliClarificationId != null)
                        GlassIconButton(
                          key: const ValueKey('ai-dismiss-clarification'),
                          tooltip: l10n.commonCancel,
                          icon: Icons.close_rounded,
                          size: 32,
                          iconSize: 18,
                          style: GlassIconButtonStyle.plain,
                          onPressed: controller.dismissCliClarification,
                        ),
                      GlassIconButton(
                        key: ValueKey(state.isStreaming ? 'ai-stop' : 'ai-send'),
                        tooltip: state.isStreaming ? l10n.aiChatStop : l10n.aiChatSend,
                        icon: state.isStreaming ? Icons.stop_rounded : Icons.arrow_upward_rounded,
                        size: 32,
                        iconSize: 18,
                        style: GlassIconButtonStyle.plain,
                        onPressed: state.isStreaming
                            ? controller.stop
                            : provider == null
                            ? null
                            : _send,
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (attachment != null)
              Padding(
                padding: const EdgeInsets.only(top: GlassSpacing.s8),
                child: ContentSurface(
                  key: const ValueKey('ai-terminal-attachment'),
                  padding: EdgeInsets.symmetric(
                    horizontal: GlassSpacing.s8,
                    vertical: compactKeyboard ? 0 : GlassSpacing.s8,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.terminal_rounded, size: 16),
                          const SizedBox(width: GlassSpacing.s6),
                          Expanded(
                            child: Text(
                              l10n.aiTerminalAttachment(attachment.hostLabel),
                              style: t.callout,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          GlassIconButton(
                            key: const ValueKey('ai-terminal-attachment-remove'),
                            icon: Icons.close_rounded,
                            tooltip: l10n.aiRemoveAttachment,
                            size: 28,
                            onPressed: () => ref.read(terminalAttachmentProvider.notifier).clear(),
                          ),
                        ],
                      ),
                      if (!compactKeyboard)
                        Text(
                          attachment.text,
                          key: const ValueKey('ai-terminal-attachment-text'),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: t.mono.copyWith(fontSize: 11),
                        ),
                    ],
                  ),
                ),
              )
            else if (activeTab != null)
              ListenableBuilder(
                // xterm selection changes do not update terminalTabsProvider.
                // Rebuild only this control, including while the shell is idle.
                listenable: activeTab.controller,
                builder: (context, _) => _selectionControl(activeTab),
              )
            else
              _selectionControl(null),
          ],
        ),
      ),
    );
  }

  Widget _selectionControl(TerminalTab? tab) {
    final hasSelection = tab?.selectedText != null;
    final tokens = GlassTokens.of(context);
    return CheckboxListTile(
      key: const ValueKey('ai-attach-selection'),
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      dense: true,
      value: hasSelection && _selectionSession == tab?.sessionId,
      onChanged: hasSelection
          ? (value) => setState(() => _selectionSession = value == true ? tab!.sessionId : null)
          : null,
      title: Text(
        hasSelection ? context.l10n.aiChatIncludeSelection : context.l10n.aiChatSelectToInclude,
        style: tokens.typography.callout.copyWith(color: tokens.secondaryLabel),
      ),
    );
  }
}

String _cliReceiptText(AppLocalizations l10n, String content) => content
    .split('\n')
    .map((line) {
      final reason = line.startsWith('CLI · error · ') ? line.substring('CLI · error · '.length) : '';
      return switch (line) {
        'CLI · copy_noop' => l10n.cliChatCopyNoop,
        _ => switch (reason) {
          'agent_not_installed_for_user' => l10n.cliAccessAgentMissing,
          'agent_offline_for_user' => l10n.cliAccessAgentOffline,
          'profile_host_unavailable' || 'profile_agent_unavailable' => l10n.cliAccessHostOffline,
          'profile_host_changed' => l10n.cliProfileChanged,
          'python_required' => l10n.sessionAgentPython,
          'not_permitted' => l10n.cliChatDenied,
          _ => line,
        },
      };
    })
    .join('\n');

final class _CliFile {
  const _CliFile({required this.host, required this.name, required this.sha256, required this.bytes});
  final String host, name, sha256;
  final Uint8List bytes;
}

_CliFile? _cliFile(String line) {
  if (!line.startsWith('CLI · file · ')) return null;
  try {
    final value = jsonDecode(line.substring('CLI · file · '.length)) as Map<String, dynamic>;
    const fields = {'host', 'name', 'size', 'sha256', 'data', 'mode'};
    if (!value.keys.every(fields.contains) || !{'host', 'name', 'size', 'sha256', 'data'}.every(value.containsKey)) {
      return null;
    }
    final bytes = base64Decode(value['data'] as String);
    final size = value['size'] as int;
    final name = value['name'] as String;
    final digest = value['sha256'] as String;
    final mode = value['mode'];
    if (bytes.length != size ||
        size > 64 * 1024 ||
        name.isEmpty ||
        name.length > 255 ||
        name.contains('/') ||
        name.contains('\\') ||
        name.contains('\x00') ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        crypto.sha256.convert(bytes).toString() != digest ||
        (mode != null && mode != 384 && mode != 448)) {
      return null;
    }
    return _CliFile(host: value['host'] as String, name: name, sha256: digest, bytes: bytes);
  } catch (_) {
    return null;
  }
}

final class _SftpPlan {
  const _SftpPlan({
    required this.name,
    required this.size,
    required this.sha256,
    required this.directory,
    required this.hosts,
  });
  final String name, sha256, directory;
  final int size;
  final List<({ObjectId id, String name})> hosts;
}

_SftpPlan? _sftpPlan(String line) {
  const prefix = 'CLI · sftp_upload · ';
  if (!line.startsWith(prefix)) return null;
  try {
    final value = jsonDecode(line.substring(prefix.length)) as Map<String, dynamic>;
    if (value.length != 5 || !{'name', 'size', 'sha256', 'directory', 'hosts'}.every(value.containsKey)) return null;
    final name = value['name'], size = value['size'], sha256 = value['sha256'], directory = value['directory'];
    final rows = value['hosts'];
    if (name is! String ||
        name.isEmpty ||
        name.length > 255 ||
        name.contains('/') ||
        name.contains('\\') ||
        size is! int ||
        size < 0 ||
        size > _maxLocalAttachmentBytes ||
        sha256 is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256) ||
        directory is! String ||
        !directory.startsWith('/') ||
        directory.length > 4096 ||
        directory.runes.any((r) => r < 32 || r == 127) ||
        rows is! List ||
        rows.isEmpty ||
        rows.length > 16) {
      return null;
    }
    final hosts = <({ObjectId id, String name})>[];
    for (final row in rows) {
      if (row is! Map<String, dynamic> || row.length != 2 || row['id'] is! String || row['name'] is! String) {
        return null;
      }
      final id = row['id'] as String, label = row['name'] as String;
      if (!RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$').hasMatch(id) ||
          label.isEmpty ||
          label.length > 1024 ||
          label.runes.any((r) => r < 32 || r == 127) ||
          hosts.any((host) => host.id.value == id)) {
        return null;
      }
      hosts.add((id: ObjectId(id), name: label));
    }
    return _SftpPlan(name: name, size: size, sha256: sha256, directory: directory, hosts: hosts);
  } catch (_) {
    return null;
  }
}

class _CliAnswer extends StatelessWidget {
  const _CliAnswer(this.content, {this.sftpFiles = const {}});
  final String content;
  final Map<String, _LocalAttachment> sftpFiles;

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    final text = <String>[];
    void flush() {
      if (text.isEmpty) return;
      children.add(SelectableText(_cliReceiptText(context.l10n, text.join('\n'))));
      text.clear();
    }

    for (final line in content.split('\n')) {
      final file = _cliFile(line), sftp = _sftpPlan(line);
      final local = sftp == null ? null : sftpFiles[sftp.sha256];
      if ((line.startsWith('CLI · file · ') && file == null) ||
          (line.startsWith('CLI · sftp_upload · ') &&
              (sftp == null || local == null || local.name != sftp.name || local.size != sftp.size))) {
        text.add(context.l10n.cliChatInvalid);
      } else if (sftp != null && local != null) {
        flush();
        children.add(Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: _SftpUploadCard(sftp, local)));
      } else if (file == null) {
        text.add(line);
      } else {
        flush();
        children.add(Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: _CliFileCard(file)));
      }
    }
    flush();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
  }
}

class _SftpUploadCard extends ConsumerStatefulWidget {
  const _SftpUploadCard(this.plan, this.file);
  final _SftpPlan plan;
  final _LocalAttachment file;
  @override
  ConsumerState<_SftpUploadCard> createState() => _SftpUploadCardState();
}

class _SftpUploadCardState extends ConsumerState<_SftpUploadCard> {
  bool busy = false, done = false;
  int completedHosts = 0;
  double? progress;

  Future<({io.Directory directory, io.File file})> snapshot() async {
    final directory = await io.Directory.systemTemp.createTemp('consolecrypt-ai-upload-');
    final output = io.File('${directory.path}${io.Platform.pathSeparator}${widget.file.name}');
    try {
      final digest = _DigestSink();
      final hash = crypto.sha256.startChunkedConversion(digest);
      final writer = output.openWrite();
      var size = 0;
      try {
        await for (final chunk in io.File(widget.file.path).openRead()) {
          size += chunk.length;
          if (size > _maxLocalAttachmentBytes) throw const FormatException('source_changed');
          hash.add(chunk);
          writer.add(chunk);
        }
        await writer.flush();
        hash.close();
      } finally {
        await writer.close();
      }
      if (size != widget.file.size || digest.digest!.toString() != widget.file.sha256) {
        throw const FormatException('source_changed');
      }
      return (directory: directory, file: output);
    } catch (_) {
      await directory.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> waitTransfer(SftpService service, TransferId id) async {
    await for (final jobs in service.watchTransfers()) {
      final selected = jobs.where((job) => job.id == id).firstOrNull;
      if (selected == null) continue;
      if (mounted) setState(() => progress = selected.fraction);
      if (selected.state == TransferState.completed) return;
      if (selected.state == TransferState.failed || selected.state == TransferState.cancelled) {
        throw const FormatException('sftp_failed');
      }
    }
    throw const FormatException('sftp_failed');
  }

  Future<void> upload() async {
    if (busy || done) return;
    final l = context.l10n, plan = widget.plan;
    final confirmed = await showConfirmDialog(
      context,
      secure: true,
      title: l.aiChatSftpReview,
      message:
          '${l.aiChatSftpReviewBody}\n\n${widget.file.path}\n→ ${plan.directory}\n'
          '${plan.hosts.map((host) => host.name).join(', ')}\n\nSHA-256 ${plan.sha256}',
      confirmLabel: l.aiChatSftpStart,
    );
    if (!mounted || !confirmed) return;
    setState(() {
      busy = true;
      completedHosts = 0;
      progress = null;
    });
    io.Directory? temporary;
    try {
      final saved = await snapshot();
      temporary = saved.directory;
      final service = ref.read(sftpServiceProvider);
      for (final host in plan.hosts) {
        final session = await service.connect(host.id);
        try {
          final transfer = await service.upload(session, localPath: saved.file.path, remoteDirectory: plan.directory);
          await waitTransfer(service, transfer);
        } finally {
          await service.disconnect(session);
        }
        if (mounted) setState(() => completedHosts++);
      }
      if (mounted) setState(() => done = true);
    } catch (error) {
      if (mounted) {
        final message = error is FormatException && error.message == 'source_changed'
            ? l.aiChatSftpSourceChanged
            : error is FormatException && error.message == 'sftp_failed'
            ? l.aiChatSftpFailed
            : errorMessage(l, error);
        showSnack(context, '$message · $completedHosts/${plan.hosts.length}', error: true);
      }
    } finally {
      if (temporary != null) {
        try {
          await temporary.delete(recursive: true);
        } on io.FileSystemException {
          // The upload has already finished; a private temporary remnant is not a remote failure.
        }
      }
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, plan = widget.plan;
    return ContentSurface(
      kind: ContentSurfaceKind.inset,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.aiChatSftpPlan, style: Theme.of(context).textTheme.titleSmall),
          SelectableText('${widget.file.name} · ${widget.file.size} B'),
          SelectableText('${widget.file.path}\n→ ${plan.directory}'),
          Text(plan.hosts.map((host) => host.name).join(', ')),
          SelectableText(
            'SHA-256 ${plan.sha256}',
            style: Theme.of(context).textTheme.bodySmall,
          ), // l10n-ignore: cryptographic digest label
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: GlassButton(
              key: ValueKey('ai-sftp-upload-${plan.sha256}'),
              icon: done ? Icons.check_rounded : Icons.upload_rounded,
              label: done ? l.aiChatSftpDone : l.aiChatSftpStart,
              onPressed: busy || done ? null : upload,
            ),
          ),
          if (busy) ...[LinearProgressIndicator(value: progress), Text('$completedHosts/${plan.hosts.length}')],
        ],
      ),
    );
  }
}

class _CliFileCard extends StatefulWidget {
  const _CliFileCard(this.file);
  final _CliFile file;
  @override
  State<_CliFileCard> createState() => _CliFileCardState();
}

class _CliFileCardState extends State<_CliFileCard> {
  bool busy = false, saved = false;

  Future<void> save() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final location = await getSaveLocation(suggestedName: widget.file.name);
      if (!mounted || location == null) return;
      await XFile.fromData(
        widget.file.bytes,
        name: widget.file.name,
        mimeType: 'application/octet-stream',
      ).saveTo(location.path);
      if (mounted) setState(() => saved = true);
    } catch (error) {
      if (mounted) showSnack(context, errorMessage(context.l10n, error), error: true);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ContentSurface(
    kind: ContentSurfaceKind.inset,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(widget.file.name, style: Theme.of(context).textTheme.titleSmall),
        if (widget.file.host.isNotEmpty) Text(widget.file.host),
        Text('${widget.file.bytes.length} B · SHA-256'), // l10n-ignore: byte count and cryptographic digest label
        SelectableText(widget.file.sha256, style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 8),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: GlassButton(
            key: ValueKey('cli-file-save-${widget.file.sha256}'),
            icon: saved ? Icons.check_rounded : Icons.save_alt_rounded,
            label: context.l10n.commonSave,
            onPressed: busy || saved ? null : save,
          ),
        ),
        if (busy) const LinearProgressIndicator(),
      ],
    ),
  );
}

bool _isCliRequest(ChatMessage message) => message.role == ChatRole.user && _routesToCli(message.content);

bool _skillContext(String prefix) => '`'.allMatches(prefix).length.isEven && prefix.trim() != 'echo';

bool _invokesSkill(String text) =>
    RegExp(r'(?:^|\s)\$cc-cli(?=\s|$)').allMatches(text).any((match) => _skillContext(text.substring(0, match.start)));

bool _automaticCliRequest(String text) {
  final question = text.toLowerCase();
  if ([
    'только объясни', // l10n-ignore: user-command language detection
    'просто объясни', // l10n-ignore: user-command language detection
    'только расскажи', // l10n-ignore: user-command language detection
    'just explain', // l10n-ignore: user-command language detection
    'explain only', // l10n-ignore: user-command language detection
    'не запускай', // l10n-ignore: user-command language detection
    'не выполняй', // l10n-ignore: user-command language detection
    'do not run', // l10n-ignore: user-command language detection
    "don't run", // l10n-ignore: user-command language detection
  ].any(question.contains)) {
    return false;
  }
  final server = [
    'сервер',
    'хост',
    'ssh',
    'docker',
    'докер',
    'контейнер',
    'systemd',
    '/root',
    '/etc',
    '/var',
    '/tmp',
    'server',
    'host',
    'container',
  ].any(question.contains);
  final action = [
    'посмотр',
    'провер',
    'покаж',
    'вывед',
    'список',
    'перечисл',
    'сколько',
    'свобод',
    'запущ',
    'статус',
    'лог',
    'пришл',
    'прочит',
    'скач',
    'созда',
    'сделай',
    'запуст',
    'перезапуст',
    'останов',
    'удал',
    'разверн',
    'установ',
    'обнов',
    'добав',
    'напиш',
    'найди',
    'какие',
    'возьми',
    'положи',
    'скопир',
    'show',
    'list',
    'check',
    'how many', // l10n-ignore: user-command language detection
    'disk',
    'cpu',
    'memory',
    'uptime',
    'status',
    'logs',
    'file',
    'directory',
    'create',
    'run',
    'restart',
    'stop',
    'remove',
    'deploy',
    'install',
    'update',
    'read',
    'download',
    'send',
    'copy',
  ].any(question.contains);
  return server && action;
}

bool _routesToCli(String text) => _invokesSkill(text) || _automaticCliRequest(text);

class _OpenCliAccess extends ConsumerWidget {
  const _OpenCliAccess();

  @override
  Widget build(BuildContext context, WidgetRef ref) => TextButton(
    onPressed: () => ref.read(workspaceToolsProvider.notifier).open(WorkspaceTool.cliAccess),
    child: Text(context.l10n.cliAccessTitle),
  );
}

Widget _errorBanner(AppLocalizations l10n, AiChatError error, String? detail) => switch (error) {
  AiChatError.noProvider => InfoBanner(tone: BannerTone.danger, message: l10n.aiChatErrorNoProvider),
  AiChatError.requestFailed when detail != null && detail.isNotEmpty => InfoBanner(
    tone: BannerTone.danger,
    title: l10n.aiChatErrorRequestFailed,
    message: switch (detail) {
      'invalid cc_cli_chat: cli_chat_empty' => l10n.cliChatHint,
      'invalid cc_cli_chat: cli_chat_consent_required' => l10n.cliChatConsentRequired,
      'invalid cc_cli_chat: cli_chat_local_required' => l10n.cliChatLocal,
      'invalid cc_cli_chat: cli_chat_invalid_response' => l10n.cliChatInvalid,
      'invalid cc_cli_chat: cli_chat_unknown_host' => l10n.cliChatHost,
      'invalid cc_cli_chat: cli_chat_image_required' => l10n.cliChatImage,
      'invalid cc_cli_chat: cli_chat_clarification_expired' => l10n.cliChatClarificationExpired,
      'invalid session_agent: cli_chat_profile_required' ||
      'invalid cc_cli_chat: cli_chat_profile_required' => l10n.cliChatGrant,
      'invalid session_agent: profile_expired' ||
      'invalid session_agent: profile_unavailable' => l10n.cliProfileUnavailable,
      'invalid session_agent: profile_host_changed' => l10n.cliProfileChanged,
      'invalid session_agent: profile_host_unavailable' ||
      'invalid session_agent: profile_agent_unavailable' => l10n.cliAccessHostOffline,
      'invalid session_agent: agent_not_installed_for_user' => l10n.cliAccessAgentMissing,
      'invalid session_agent: agent_offline_for_user' => l10n.cliAccessAgentOffline,
      'invalid session_agent: python_required' => l10n.sessionAgentPython,
      'invalid session_agent: not_permitted' || 'invalid cc_cli_chat: not_permitted' => l10n.cliChatDenied,
      _ => detail,
    },
    action: !AppPlatform.isMobile && detail.endsWith('cli_chat_profile_required') ? const _OpenCliAccess() : null,
  ),
  AiChatError.requestFailed => InfoBanner(tone: BannerTone.danger, message: l10n.aiChatErrorRequestFailed),
};

class _Bubble extends StatelessWidget {
  const _Bubble({
    required this.message,
    this.streaming = false,
    this.stopped = false,
    this.skillTurn = false,
    this.sftpFiles = const {},
  });

  final ChatMessage message;
  final bool streaming;
  final bool skillTurn;
  final Map<String, _LocalAttachment> sftpFiles;

  /// The answer was cut short by Stop; a localized marker is appended.
  final bool stopped;

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    final user = message.role == ChatRole.user;
    final pending = skillTurn && !user
        ? RegExp(r'^CLI · (?:pending|batch_pending) · ([0-9a-f]{32})$').firstMatch(message.content)
        : null;
    final shape = GlassRadii.shape(tokens.radii.card);
    return Align(
      alignment: user ? AlignmentDirectional.centerEnd : AlignmentDirectional.centerStart,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: GlassSpacing.s6),
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: user ? tokens.rowSelection : tokens.surfaces.contentSolid,
              shape: user ? shape : shape.copyWith(side: BorderSide(color: tokens.surfaces.hairlineCard)),
            ),
            child: Padding(
              padding: const EdgeInsets.all(GlassSpacing.s12),
              child: user
                  ? SelectableText(message.content)
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (pending != null) ...[
                          Text(context.l10n.cliChatPending),
                          SelectableText(pending.group(1)!, style: tokens.typography.mono),
                          if (!AppPlatform.isMobile)
                            const Align(alignment: AlignmentDirectional.centerStart, child: _OpenCliAccess()),
                        ] else if (skillTurn && message.content == 'CLI · select_demo_image')
                          SelectableText(context.l10n.cliChatDemoImage)
                        else if (skillTurn && message.content == 'CLI · select_bind')
                          SelectableText(context.l10n.cliChatBindAddress)
                        else if (skillTurn && message.content == 'CLI · select_image')
                          SelectableText(context.l10n.cliChatImage)
                        else if (skillTurn && message.content.startsWith('CLI · select_host\n'))
                          SelectableText(
                            // l10n-ignore: fixed internal CLI message prefix
                            '${context.l10n.cliChatHost}\n${message.content.substring('CLI · select_host\n'.length)}',
                          )
                        else if (skillTurn)
                          _CliAnswer(message.content, sftpFiles: sftpFiles)
                        else
                          AnswerView(
                            text: stopped ? '${message.content} ${context.l10n.aiChatStoppedSuffix}' : message.content,
                          ),
                        if (streaming) const LinearProgressIndicator(minHeight: 2),
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
