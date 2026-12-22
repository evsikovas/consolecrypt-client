import 'dart:async';

import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/session_agent_service.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum WorkspaceTool {
  snippets,
  notes,
  ai,
  forwards,
  cliAccess,
  server,
  systemd,
  scheduler,
  docker,
  tmux,
  agent,
  history,
}

final activeSshTerminalProvider = Provider<TerminalTab?>(
  (ref) => ref.watch(
    terminalTabsProvider.select((state) {
      final tab = state.active;
      return tab != null && tab.host != null && tab.isConnected && !tab.exited ? tab : null;
    }),
  ),
);

final sessionAgentSupportedProvider = Provider<bool>((ref) {
  final tab = ref.watch(activeSshTerminalProvider);
  return tab?.host?.backend == SshBackend.native && ref.watch(terminalServiceProvider) is SessionAgentService;
});

final sessionHasDockerProvider = StreamProvider.autoDispose.family<bool, TerminalTab>((ref, tab) {
  final controller = StreamController<bool>();
  void emit() => controller.add(tab.hostMetrics.value.error == null && tab.hostMetrics.value.latest?.docker == true);
  tab.hostMetrics.addListener(emit);
  emit();
  ref.onDispose(() {
    tab.hostMetrics.removeListener(emit);
    unawaited(controller.close());
  });
  return controller.stream.distinct();
});

final class WorkspaceToolsState {
  const WorkspaceToolsState({this.selected, this.toolWidth = 420, this.chatWidth = 520});
  final WorkspaceTool? selected;
  final double toolWidth, chatWidth;
  double get width => selected == WorkspaceTool.ai ? chatWidth : toolWidth;
}

final workspaceToolsProvider = NotifierProvider<WorkspaceToolsController, WorkspaceToolsState>(
  WorkspaceToolsController.new,
);

/// Session-only workspace state. Never synced or shared between profiles.
class WorkspaceToolsController extends Notifier<WorkspaceToolsState> {
  @override
  WorkspaceToolsState build() {
    WorkspaceToolsState initial() {
      final layout = ref.read(localSettingsProvider).value?.workspaceLayouts.current;
      return WorkspaceToolsState(toolWidth: layout?.toolWidth ?? 420, chatWidth: layout?.chatWidth ?? 520);
    }

    ref.listen(
      localSettingsProvider.select((s) {
        final layout = s.value?.workspaceLayouts.current;
        return (layout?.toolWidth, layout?.chatWidth);
      }),
      (_, next) {
        state = WorkspaceToolsState(selected: state.selected, toolWidth: next.$1 ?? 420, chatWidth: next.$2 ?? 520);
      },
    );
    ref.listen(activeProfileProvider.select((p) => p?.id), (previous, next) {
      if (previous != next) state = initial();
    });
    ref.listen(vaultStatusProvider.select((s) => s.value?.isUnlocked ?? false), (_, unlocked) {
      if (!unlocked) state = initial();
    });
    return initial();
  }

  void open(WorkspaceTool tool) =>
      state = WorkspaceToolsState(selected: tool, toolWidth: state.toolWidth, chatWidth: state.chatWidth);
  void close() => state = WorkspaceToolsState(toolWidth: state.toolWidth, chatWidth: state.chatWidth);
  void toggle(WorkspaceTool tool) => state.selected == tool ? close() : open(tool);
  Future<void> saveWidth() {
    final service = ref.read(settingsServiceProvider);
    return service.updateLocal(
      service.currentLocal.changeLayout({'chatWidth': state.chatWidth, 'toolWidth': state.toolWidth}),
    );
  }

  void resize(double width) {
    final chat = state.selected == WorkspaceTool.ai;
    state = WorkspaceToolsState(
      selected: state.selected,
      toolWidth: chat ? state.toolWidth : width.clamp(360, 560),
      chatWidth: chat ? width.clamp(360, 720) : state.chatWidth,
    );
  }
}
