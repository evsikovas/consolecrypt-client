import 'dart:async';

import 'package:consolecrypt/ai/ai_chat_controller.dart';
import 'package:consolecrypt/ai/ai_history_dialog.dart';
import 'package:consolecrypt/ai/code_blocks.dart';
import 'package:consolecrypt/ai/terminal_attachment.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/l10n/labels.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/ai_service.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

class AiChatScreen extends ConsumerStatefulWidget {
  const AiChatScreen({super.key, this.embedded = false});
  final bool embedded;

  @override
  ConsumerState<AiChatScreen> createState() => _AiChatScreenState();
}

class _AiChatScreenState extends ConsumerState<AiChatScreen> with WidgetsBindingObserver {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _inputFocus = FocusNode();
  TerminalSessionId? _selectionSession;
  TextRange? _skillRange;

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

  Future<void> _send() async {
    if (_confirming || _input.text.trim().isEmpty || ref.read(aiChatControllerProvider).isStreaming) return;
    final prompt = _input.text;
    final controller = ref.read(aiChatControllerProvider.notifier);
    final continuation = _invokesSkill(prompt) ? null : ref.read(aiChatControllerProvider).cliClarificationId;
    if (continuation != null && {'отмена', 'cancel', 'cancelar', '取消'}.contains(prompt.trim().toLowerCase())) {
      controller.dismissCliClarification();
      _input.clear();
      return;
    }
    final hostAtSend = ref.read(terminalTabsProvider).active?.host?.id;
    String? confirmedEndpoint;
    if (_invokesSkill(prompt) || continuation != null) {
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
    final sending = ref
        .read(aiChatControllerProvider.notifier)
        .send(
          prompt,
          context: AiContextSelection(
            confirmedCliEndpoint: confirmedEndpoint,
            cliClarificationId: continuation,
            hostId: tab?.host?.id,
            selectedTerminalText: selection,
            shellTarget: tab?.isLocal == true ? tab!.target.shellType : null,
          ),
        );
    _input.clear();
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
              ref.read(terminalAttachmentProvider.notifier).clear();
            },
          ),
        ],
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ContentSurface(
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
                  if (_skillRange != null)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton.icon(
                        key: const ValueKey('ai-skill-cc-cli'),
                        icon: const Icon(Icons.terminal_rounded, size: 16),
                        label: const Text(r'$cc-cli'),
                        onPressed: _completeSkill,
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

bool _isCliRequest(ChatMessage message) => message.role == ChatRole.user && _invokesSkill(message.content);

bool _skillContext(String prefix) => '`'.allMatches(prefix).length.isEven && prefix.trim() != 'echo';

bool _invokesSkill(String text) =>
    RegExp(r'(?:^|\s)\$cc-cli(?=\s|$)').allMatches(text).any((match) => _skillContext(text.substring(0, match.start)));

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
      'invalid session_agent: not_permitted' || 'invalid cc_cli_chat: not_permitted' => l10n.cliChatDenied,
      _ => detail,
    },
    action: !AppPlatform.isMobile && detail.endsWith('cli_chat_profile_required') ? const _OpenCliAccess() : null,
  ),
  AiChatError.requestFailed => InfoBanner(tone: BannerTone.danger, message: l10n.aiChatErrorRequestFailed),
};

class _Bubble extends StatelessWidget {
  const _Bubble({required this.message, this.streaming = false, this.stopped = false, this.skillTurn = false});

  final ChatMessage message;
  final bool streaming;
  final bool skillTurn;

  /// The answer was cut short by Stop; a localized marker is appended.
  final bool stopped;

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    final user = message.role == ChatRole.user;
    final pending = skillTurn && !user ? RegExp(r'^CLI · pending · ([0-9a-f]{32})$').firstMatch(message.content) : null;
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
                            '${context.l10n.cliChatHost}\n${message.content.substring('CLI · select_host\n'.length)}',
                          )
                        else if (skillTurn)
                          SelectableText(message.content)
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
