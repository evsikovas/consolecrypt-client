import 'dart:async';

import 'package:consolecrypt/ai/command_palette.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/ai_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Why the last chat request failed; the screen turns it into localized text.
enum AiChatError {
  /// No AI provider is configured.
  noProvider,

  /// The request or the provider failed ([AiChatState.errorDetail] may hold
  /// the provider's raw diagnostic).
  requestFailed,
}

final class AiChatState {
  const AiChatState({
    this.providerId,
    this.messages = const [],
    this.streaming,
    this.error,
    this.errorDetail,
    this.stopped = const {},
    this.cliClarificationId,
    this.cliFollowups = const {},
    this.lastReport,
  });

  final ObjectId? providerId;
  final List<ChatMessage> messages;

  /// Partial assistant answer while streaming.
  final String? streaming;
  final AiChatError? error;

  /// Raw (English/provider) diagnostic shown as secondary detail; never
  /// localized.
  final String? errorDetail;

  /// Indices in [messages] of assistant answers cut short by [AiChatController.stop].
  final Set<int> stopped;
  final String? cliClarificationId;
  final Set<int> cliFollowups;
  final SanitizationReport? lastReport;

  bool get isStreaming => streaming != null;

  AiChatState copyWith({
    ObjectId? providerId,
    List<ChatMessage>? messages,
    String? streaming,
    bool clearStreaming = false,
    AiChatError? error,
    String? errorDetail,
    bool clearError = false,
    Set<int>? stopped,
    String? cliClarificationId,
    bool clearClarification = false,
    Set<int>? cliFollowups,
    SanitizationReport? lastReport,
  }) => AiChatState(
    providerId: providerId ?? this.providerId,
    messages: messages ?? this.messages,
    streaming: clearStreaming ? null : (streaming ?? this.streaming),
    error: clearError ? null : (error ?? this.error),
    errorDetail: clearError ? null : (error != null ? errorDetail : this.errorDetail),
    stopped: stopped ?? this.stopped,
    cliClarificationId: clearClarification ? null : cliClarificationId ?? this.cliClarificationId,
    cliFollowups: cliFollowups ?? this.cliFollowups,
    lastReport: lastReport ?? this.lastReport,
  );
}

/// Streaming chat. The core keeps each conversation for this unlock and, with
/// "Keep AI conversations in the vault", as an `AiConversation` vault object;
/// [resume] continues one from the history.
class AiChatController extends Notifier<AiChatState> {
  StreamSubscription<AiStreamEvent>? _sub;
  int _generation = 0;
  Future<void> Function()? _dismiss;

  void dismissCliClarification() {
    unawaited(_dismiss?.call());
    _dismiss = null;
    if (state.cliClarificationId != null) state = state.copyWith(clearClarification: true);
  }

  @override
  AiChatState build() {
    ref.onDispose(() {
      _generation++;
      unawaited(_dismiss?.call());
      unawaited(_sub?.cancel());
      _sub = null;
    });
    ref.listen(activeProfileProvider.select((p) => p?.id), (prev, next) {
      if (prev != next) clear(resetProvider: true);
    });
    ref.listen(vaultStatusProvider.select((s) => s.value?.isUnlocked ?? false), (_, unlocked) {
      if (!unlocked) clear();
    });
    ref.listen(aiProvidersProvider, (previous, next) {
      if (state.cliClarificationId == null || previous?.value == null || next.value == null) return;
      final before = previous!.value!.where((p) => p.id == state.providerId).firstOrNull;
      final after = next.value!.where((p) => p.id == state.providerId).firstOrNull;
      if (before?.chatModel != after?.chatModel ||
          before?.baseUrl != after?.baseUrl ||
          before?.provider != after?.provider) {
        dismissCliClarification();
      }
    });
    return const AiChatState();
  }

  /// Selected provider, falling back to the default one.
  ObjectId? effectiveProviderId(List<AiProviderConfig> providers) {
    final selected = state.providerId;
    if (selected != null && providers.any((p) => p.id == selected)) return selected;
    return defaultProvider(providers)?.id;
  }

  void selectProvider(ObjectId id) {
    if (state.providerId != id) {
      dismissCliClarification();
      if (state.isStreaming) unawaited(stop());
      state = state.copyWith(providerId: id);
    }
  }

  Future<void> send(String text, {String? displayText, AiContextSelection context = AiContextSelection.none}) async {
    final prompt = text.trim();
    final profile = ref.read(activeProfileProvider)?.id;
    final vault = ref.read(vaultStatusProvider).value;
    if (prompt.isEmpty || state.isStreaming || profile == null || vault?.isUnlocked != true) return;
    final providers = ref.read(aiProvidersProvider).value ?? const <AiProviderConfig>[];
    final providerId = effectiveProviderId(providers);
    if (providerId == null) {
      state = state.copyWith(error: AiChatError.noProvider);
      return;
    }
    final generation = ++_generation;
    final followup = context.cliClarificationId != null && context.cliClarificationId == state.cliClarificationId;
    if (!followup) dismissCliClarification();
    _dismiss = null;
    bool current() =>
        ref.mounted &&
        generation == _generation &&
        ref.read(activeProfileProvider)?.id == profile &&
        ref.read(vaultStatusProvider).value?.isUnlocked == true &&
        ref.read(vaultStatusProvider).value?.vaultId == vault?.vaultId;
    final history = [...state.messages, ChatMessage.now(ChatRole.user, displayText ?? prompt)];
    final requestHistory = [...state.messages, ChatMessage.now(ChatRole.user, prompt)];
    state = state.copyWith(
      messages: history,
      streaming: '',
      clearError: true,
      providerId: providerId,
      clearClarification: true,
      cliFollowups: followup ? {...state.cliFollowups, history.length - 1} : null,
    );
    final previous = _sub;
    _sub = null;
    await previous?.cancel();
    if (!current()) return;
    _sub = ref
        .read(aiServiceProvider)
        .chat(providerId: providerId, history: requestHistory, context: context)
        .listen(
          (event) {
            if (!current()) return;
            switch (event) {
              case AiDelta(:final text):
                state = state.copyWith(streaming: (state.streaming ?? '') + text);
              case AiCompleted(:final fullText, :final report):
                _dismiss = event.dismissCliClarification;
                state = state.copyWith(
                  cliClarificationId: event.cliClarificationId,
                  messages: [...state.messages, ChatMessage.now(ChatRole.assistant, fullText)],
                  clearStreaming: true,
                  lastReport: report,
                );
              case AiFailed(:final message):
                state = state.copyWith(error: AiChatError.requestFailed, errorDetail: message, clearStreaming: true);
            }
          },
          onError: (Object e) {
            if (current()) state = state.copyWith(error: AiChatError.requestFailed, clearStreaming: true);
          },
        );
  }

  /// Stops streaming; keeps what arrived so far.
  Future<void> stop() async {
    dismissCliClarification();
    final generation = ++_generation;
    final previous = _sub;
    _sub = null;
    await previous?.cancel();
    if (!ref.mounted || generation != _generation) return;
    final partial = state.streaming;
    if (partial == null || partial.isEmpty) {
      state = state.copyWith(clearStreaming: true);
      return;
    }
    // The screen appends a localized "…(stopped)" marker to this answer.
    state = state.copyWith(
      messages: [...state.messages, ChatMessage.now(ChatRole.assistant, partial)],
      stopped: {...state.stopped, state.messages.length},
      clearStreaming: true,
    );
  }

  /// Continues [conversation]: its messages come back, and the next question
  /// goes on in the same conversation, with the model given its turns again.
  void resume(AiConversation conversation) {
    final providerId = conversation.providerId;
    final service = ref.read(aiServiceProvider);
    if (providerId == null || service is! AiConversationHistory) return;
    dismissCliClarification();
    _generation++;
    unawaited(_sub?.cancel());
    _sub = null;
    (service as AiConversationHistory).continueConversation(providerId, conversation.id);
    state = AiChatState(
      providerId: providerId,
      messages: [
        for (final m in conversation.messages)
          if (m.role != ChatRole.system) m,
      ],
    );
  }

  void clear({bool resetProvider = false}) {
    dismissCliClarification();
    _generation++;
    unawaited(_sub?.cancel());
    _sub = null;
    state = AiChatState(providerId: resetProvider ? null : state.providerId);
  }
}

final aiChatControllerProvider = NotifierProvider<AiChatController, AiChatState>(AiChatController.new);
