import 'dart:async';
import 'dart:collection';

import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/services/app_services.dart';
import 'package:consolecrypt/core/services/host_metrics_service.dart';
import 'package:consolecrypt/core/services/session_agent_service.dart';
import 'package:consolecrypt/core/services/tmux_service.dart';
import 'package:consolecrypt/teams/team_providers.dart';
import 'package:consolecrypt/terminal/terminal_encoding.dart';
import 'package:consolecrypt/terminal/terminal_images.dart';
import 'package:consolecrypt/terminal/terminal_minimal_mode.dart';
import 'package:consolecrypt/terminal/terminal_output.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Axis, Size;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

/// One terminal tab: an xterm [Terminal] bound to a core session.
/// Terminal buffers are local-only UI state (never synced, CLIENT_SPEC §12.3).
final class TerminalTab {
  TerminalTab({required this._sessionId, required this.target, required this.terminal, required this.controller})
    : title = target.label;

  TerminalSessionId _sessionId;
  TerminalSessionId get sessionId => _sessionId;
  late TerminalTabsController _manager;
  final _metrics = TerminalHostMetrics();
  ValueListenable<HostMetricsHistory> get hostMetrics => sshParent?._metrics ?? _metrics;
  final TerminalTarget target;
  Host? get host => target.sshHost;
  bool get isLocal => target is LocalTerminalTarget;
  Terminal terminal;
  TerminalImages? _images;
  final TerminalController controller;
  int renderGeneration = 0;
  TerminalEncoding encoding = TerminalEncoding.utf8;
  bool encodingRejected = false;
  bool findOpen = false;

  SessionConnectionState state = SessionConnectionState.connecting;

  /// Route while connecting, or the reason for a disconnect.
  String? message;

  /// Pending unknown-host-key question, or a changed-key failure.
  HostKeyInfo? hostKey;

  /// Pending connect-time password question (password not stored).
  TerminalPasswordPrompt? passwordPrompt;
  String title;

  TerminalTab? sshParent;
  TerminalTab? get tmuxParent => tmuxSession == null ? null : sshParent;
  TmuxSession? tmuxSession;
  String? agentSession;
  bool agentLargeRequested = false;
  String? agentWire;
  String? _agentBookmark;
  Timer? _agentRetry;
  int _retryStep = 0;
  bool _reattaching = false;
  bool _allowSshRetry = true;
  bool _focusAfterRestore = false;
  AppException? agentError;

  /// Name chosen by the user; wins over remote shell and tmux titles.
  String? customTitle;
  String get displayTitle {
    final session = tmuxSession;
    if (session == null) return customTitle ?? _shellTitle(title);
    final server = target.label.trim().isEmpty ? target.detail : target.label;
    return customTitle ?? 'tmux · ${session.name} · $server';
  }

  // PowerShell's OSC title can be a POSIX-escaped executable path. Keep
  // useful dynamic titles (directories, commands), shortening only a bare
  // Windows shell executable. The process command line is never changed.
  String _shellTitle(String value) {
    if (!isLocal) return value;
    final path = value.trim().replaceAll(r'\ ', ' ').replaceAll('"', '');
    final name = path.split(RegExp(r'[/\\]')).last;
    return const {'pwsh.exe', 'powershell.exe', 'cmd.exe'}.contains(name.toLowerCase()) ? name : value;
  }

  bool exited = false;

  /// Output finished (or the terminal bell rang) while nobody was looking at
  /// this tab. Cleared when the tab is shown.
  bool attention = false;
  DateTime? _connectedAt;
  DateTime? _resizedAt;
  Timer? _quiet;

  /// Input typed/inserted before the session is connected.
  final List<String> _pending = [];
  final Queue<Uint8List> _input = Queue();
  int _inputGeneration = 0;
  bool _sendingInput = false;
  // Cancelled by TerminalTabsController.close / closeAll / dispose.
  // ignore: cancel_subscriptions
  StreamSubscription<TerminalRenderFrame>? _output;
  // ignore: cancel_subscriptions
  StreamSubscription<TerminalEvent>? _events;

  bool get isConnected => state == SessionConnectionState.connected;
  bool get hasCommandHistory => isConnected && !exited && (isLocal || host != null);

  /// Sends clipboard text after the paste confirmation and session check.
  void pasteText(String text) {
    final destination = target;
    if (!terminal.bracketedPasteMode &&
        AppPlatform.isWindows &&
        destination is LocalTerminalTarget &&
        destination.profile.kind == 'powershell') {
      // ConPTY's Win32 key event for Shift+Enter. PSReadLine uses it to add
      // a line and advance the cursor without submitting the current buffer.
      const addLine = '\x1b[13;28;13;1;16;1_';
      text = text.replaceAll(RegExp(r'\r\n|[\r\n]'), addLine);
    }
    terminal.paste(text);
  }

  /// Split sessions in this tab. Each pane has this tab as its [owner];
  /// only owners are in the tab strip.
  final List<TerminalTab> panes = [];
  TerminalPaneLayout? paneLayout;

  /// The pane that takes input: 0 is this tab, then [panes].
  int focusedPane = 0;

  /// The strip tab this pane is shown in; null for a strip tab.
  TerminalTab? owner;

  /// This tab and its panes, in order.
  List<TerminalTab> get allPanes => [this, ...panes];

  /// The pane the user works in.
  TerminalTab get focused => focusedPane <= 0 || focusedPane > panes.length ? this : panes[focusedPane - 1];

  /// Unseen activity in this tab or one of its panes.
  bool get anyAttention => attention || panes.any((pane) => pane.attention);

  /// Currently selected terminal text (allowed AI context, §14).
  String? get rawSelectedText {
    final selection = controller.selection;
    if (selection == null) return null;
    return terminal.buffer.getText(selection);
  }

  /// Nonblank selection for the existing live AI-context opt-in.
  String? get selectedText {
    final text = rawSelectedText?.trim();
    if (text == null) return null;
    return text.isEmpty ? null : text;
  }
}

final _oscSequence = RegExp(r'\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)');
final _csiSequence = RegExp(r'\x1b\[[0-9;?<>=!]*[ -/]*[@-~]');
final _escSequence = RegExp(r'\x1b(?:[()#%][0-9A-Za-z]|[=>78DEHMNOZc\\])');

/// Terminal output without escape sequences: titles (OSC, which end in BEL),
/// cursor moves and modes. Prompt redraws and title updates are therefore
/// not mistaken for a command's output or a bell.
@visibleForTesting
String visibleTerminalText(String text) =>
    text.replaceAll(_oscSequence, '').replaceAll(_csiSequence, '').replaceAll(_escSequence, '');

sealed class TerminalPaneLayout {
  const TerminalPaneLayout();

  TerminalPaneLayout? replace(TerminalTab pane, TerminalPaneLayout? replacement) {
    switch (this) {
      case TerminalPaneLeaf(:final tab):
        return identical(tab, pane) ? replacement : this;
      case TerminalPanePair(:final axis, :final first, :final second, :final fraction):
        final a = first.replace(pane, replacement);
        final b = second.replace(pane, replacement);
        if (a == null) return b;
        if (b == null) return a;
        return identical(a, first) && identical(b, second) ? this : TerminalPanePair(axis, a, b, fraction: fraction);
    }
  }
}

final class TerminalPaneLeaf extends TerminalPaneLayout {
  const TerminalPaneLeaf(this.tab);
  final TerminalTab tab;
}

final class TerminalPanePair extends TerminalPaneLayout {
  TerminalPanePair(this.axis, this.first, this.second, {this.fraction});
  double? fraction;
  final Axis axis;
  final TerminalPaneLayout first, second;
}

final class TerminalTabsState {
  const TerminalTabsState({this.tabs = const [], this.activeIndex = 0, this.revision = 0});

  final List<TerminalTab> tabs;
  final int activeIndex;

  /// Bumped when a tab mutates in place (status, prompt, title).
  final int revision;

  /// The tab selected in the strip.
  TerminalTab? get activeTab => tabs.isEmpty ? null : tabs[activeIndex.clamp(0, tabs.length - 1)];

  /// The session the user works in: the focused pane of the active tab.
  TerminalTab? get active => activeTab?.focused;

  TerminalTab? attachedTmux(TerminalTab parent, TmuxSession session) => tabs
      .where((tab) => tab.tmuxParent == parent && session.matches(tab.tmuxSession) && tab.isConnected && !tab.exited)
      .firstOrNull;

  /// Tabs with unseen finished activity.
  int get attentionCount => tabs.where((tab) => tab.anyAttention).length;

  TerminalTabsState copyWith({List<TerminalTab>? tabs, int? activeIndex}) =>
      TerminalTabsState(tabs: tabs ?? this.tabs, activeIndex: activeIndex ?? this.activeIndex, revision: revision + 1);
}

class TerminalTabsController extends Notifier<TerminalTabsState> {
  /// Mirror of the open tabs for disposal (Riverpod forbids reading `state`
  /// or `ref` inside `onDispose`).
  final List<TerminalTab> _open = [];
  late TerminalService _service;
  int _generation = 0;
  bool _disposed = false;
  bool _metricsUnlocked = false;
  final _reconnectingParents = <TerminalTab>{};
  final _openingRestore = <String>{};

  @override
  TerminalTabsState build() {
    _service = ref.read(terminalServiceProvider);
    ref.onDispose(_disposeAll);
    if (ref.read(terminalOnlyModeProvider)) return const TerminalTabsState();
    final vault = ref.read(vaultServiceProvider);
    _metricsUnlocked = vault.currentStatus.isUnlocked;
    // Sessions belong to the profile that opened them.
    ref.listen(activeProfileProvider.select((p) => p?.id), (prev, next) {
      if (prev != next) closeAll();
    });
    // A lock (often the idle auto-lock) keeps the open tabs: the core keeps
    // their shells running. Only connections still opening are dropped, as
    // the locked vault refuses them.
    // Follow the service even while Riverpod pauses offscreen UI listeners.
    final vaultChanges = vault.watchStatus().map((s) => s.isUnlocked).distinct().listen((unlocked) {
      if (_disposed || unlocked == _metricsUnlocked) return;
      if (!unlocked) _generation++;
      _metricsUnlocked = unlocked;
      for (final tab in _open) {
        _updateMetrics(tab);
        if (unlocked && tab.state == SessionConnectionState.reconnecting) _scheduleAgent(tab);
      }
    });
    ref.onDispose(() => unawaited(vaultChanges.cancel()));
    return const TerminalTabsState();
  }

  TerminalTargetPlatform get _platform => switch (defaultTargetPlatform) {
    TargetPlatform.macOS => TerminalTargetPlatform.macos,
    TargetPlatform.windows => TerminalTargetPlatform.windows,
    TargetPlatform.linux => TerminalTargetPlatform.linux,
    _ => TerminalTargetPlatform.unknown,
  };

  void _touch() {
    if (!_disposed) state = state.copyWith();
  }

  void _updateMetrics(TerminalTab tab) {
    final host = tab.host;
    final reader = _service;
    if (_metricsUnlocked &&
        tab.sshParent == null &&
        tab.isConnected &&
        !tab.exited &&
        host != null &&
        reader is HostMetricsReader) {
      tab._metrics.start(host, tab.sessionId, reader as HostMetricsReader);
    } else {
      tab._metrics.stop();
    }
  }

  Future<TerminalTab> open(Host host) => openTarget(SshTerminalTarget(host));

  Future<TerminalTab> openTarget(TerminalTarget target) async {
    final generation = _generation;
    final service = ref.read(terminalServiceProvider);
    final handle = await service.openTarget(target: target, size: TerminalSize.initial);
    if (_disposed || generation != _generation) {
      await service.close(handle.id);
      throw const AppException(AppErrorCode.notFound, 'Session closed', reason: AppErrorReason.sessionClosed);
    }
    return openHandle(target: target, handle: handle);
  }

  Future<TerminalTab> openRuntime(String runtimeId) async {
    final generation = _generation;
    final service = ref.read(terminalServiceProvider);
    final attachment = await service.attachRuntime(runtimeId);
    if (_disposed || generation != _generation) {
      await service.close(attachment.handle.id);
      throw const AppException(AppErrorCode.notFound, 'Session closed', reason: AppErrorReason.sessionClosed);
    }
    return openHandle(target: attachment.target, handle: attachment.handle);
  }

  Future<void> attachTmux(TerminalTab from, TmuxSession session) async {
    final parent = from.sshParent ?? from;
    if (!_open.contains(parent) || !parent.isConnected || parent.exited || state.active != from) return;
    final existing = state.attachedTmux(parent, session);
    if (existing != null) {
      activate(state.tabs.indexOf(existing));
      focusPane(existing);
      return;
    }
    final generation = _generation;
    final service = _service as TmuxService;
    final handle = await service.attachTmux(parent.sessionId, session);
    if (_disposed ||
        generation != _generation ||
        state.active != from ||
        !_open.contains(parent) ||
        !parent.isConnected ||
        parent.exited ||
        state.attachedTmux(parent, session) != null) {
      await _service.close(handle.id);
      return;
    }
    final tab = _adopt(parent.target, handle)
      ..sshParent = parent
      ..tmuxSession = session
      ..state = SessionConnectionState.connected;
    final tabs = [...state.tabs, tab];
    state = state.copyWith(tabs: tabs, activeIndex: tabs.length - 1);
  }

  Future<void> attachAgent(TerminalTab from, String id, {required String label, required bool large}) async {
    final parent = from.sshParent ?? from;
    final generation = _generation;
    bool current() =>
        !_disposed &&
        _metricsUnlocked &&
        generation == _generation &&
        state.active == from &&
        _open.contains(parent) &&
        parent.isConnected &&
        !parent.exited;
    if (!current()) return;
    final existing = _open.where((t) => t.sshParent == parent && t.agentSession == id && !t.exited).firstOrNull;
    if (existing != null) {
      activate(state.tabs.indexOf(existing));
      focusPane(existing);
      if (!existing.isConnected) await reconnect(existing);
      return;
    }
    final attached = await (_service as SessionAgentService).attachAgentSession(parent.sessionId, id, large: large);
    if (!current()) {
      await _service.close(attached.handle.id);
      return;
    }
    final tab = _adopt(parent.target, attached.handle)
      ..sshParent = parent
      ..agentSession = id
      ..agentLargeRequested = large
      ..agentWire = attached.wire
      ..customTitle = label
      ..state = SessionConnectionState.connected;
    final tabs = [...state.tabs, tab];
    state = state.copyWith(tabs: tabs, activeIndex: tabs.length - 1);
    final scope = _bookmarkScope;
    if (scope != null && parent.host != null) {
      tab._agentBookmark = '$scope/${parent.host!.id.value}/$id';
      await _saveAgentBookmark(tab, remember: true);
    }
  }

  String? get _bookmarkScope {
    final profile = ref.read(profileServiceProvider).currentProfiles.active?.id.value;
    final vault = ref.read(vaultServiceProvider).currentStatus;
    return vault.isUnlocked && profile != null && vault.vaultId != null ? '$profile/${vault.vaultId!.value}' : null;
  }

  Future<void> _saveAgentBookmark(TerminalTab tab, {required bool remember}) async {
    final key = tab._agentBookmark;
    if (key == null) return;
    if (!remember && _open.any((other) => other != tab && other._agentBookmark == key && !other.exited)) return;
    final settings = ref.read(settingsServiceProvider);
    final local = settings.currentLocal;
    final saved = {...local.agentTabs};
    if (remember) {
      if (saved[key] == tab.agentLargeRequested) return;
      saved[key] = tab.agentLargeRequested;
    } else if (saved.remove(key) == null) {
      return;
    }
    await settings.updateLocal(local.copyWith(agentTabs: saved));
  }

  bool hasAgentBookmark(String key) => _openingRestore.contains(key) || _open.any((t) => t._agentBookmark == key);

  Future<void> restoreAgent(String key, Host host) async {
    final scope = _bookmarkScope;
    final prefix = '$scope/${host.id.value}/';
    final large = ref.read(settingsServiceProvider).currentLocal.agentTabs[key];
    if (scope == null || !key.startsWith(prefix) || large == null || hasAgentBookmark(key)) return;
    final id = key.substring(prefix.length);
    if (!RegExp(r'^[A-Za-z0-9_-]{1,48}$').hasMatch(id)) return;
    _openingRestore.add(key);
    final generation = _generation;
    try {
      final parent =
          _open
              .where(
                (t) =>
                    t.sshParent == null &&
                    t.host?.id == host.id &&
                    !t.exited &&
                    t.state != SessionConnectionState.disconnected,
              )
              .firstOrNull ??
          await open(host);
      if (_disposed || generation != _generation || scope != _bookmarkScope || !_open.contains(parent)) return;
      final tab = _newTab(parent.target, TerminalSessionId.generate())
        ..sshParent = parent
        ..agentSession = id
        .._agentBookmark = key
        ..agentLargeRequested = large
        .._focusAfterRestore = true
        ..state = SessionConnectionState.reconnecting;
      _open.add(tab);
      final prompting =
          parent.state == SessionConnectionState.awaitingHostKey ||
          parent.state == SessionConnectionState.awaitingPassword;
      state = state.copyWith(
        tabs: [...state.tabs, tab],
        activeIndex: prompting ? state.tabs.indexOf(parent.owner ?? parent) : state.tabs.length,
      );
      if (prompting) focusPane(parent);
      _scheduleAgent(tab, now: true);
    } finally {
      _openingRestore.remove(key);
      _touch();
    }
  }

  void _scheduleAgent(TerminalTab tab, {bool now = false}) {
    if (tab.agentSession == null ||
        tab.exited ||
        !_metricsUnlocked ||
        tab._reattaching ||
        tab.state != SessionConnectionState.reconnecting ||
        !_open.contains(tab)) {
      return;
    }
    if (tab._agentRetry?.isActive == true && !now) return;
    tab._agentRetry?.cancel();
    final delay = now ? Duration.zero : Duration(seconds: (1 << tab._retryStep.clamp(0, 5)).clamp(1, 30));
    tab._agentRetry = Timer(delay, () => unawaited(_recoverAgent(tab)));
  }

  Future<void> _recoverAgent(TerminalTab tab) async {
    final parent = tab.sshParent!;
    final generation = _generation;
    final scope = _bookmarkScope;
    bool current() =>
        !_disposed &&
        _metricsUnlocked &&
        generation == _generation &&
        _open.contains(tab) &&
        _open.contains(parent) &&
        scope == _bookmarkScope &&
        (tab._agentBookmark == null || scope != null && tab._agentBookmark!.startsWith('$scope/')) &&
        tab.state == SessionConnectionState.reconnecting;
    if (!current() || tab._reattaching) return;
    tab._reattaching = true;
    tab._retryStep++;
    try {
      if (!parent.isConnected || parent.exited) {
        if (parent.state == SessionConnectionState.disconnected && !parent._allowSshRetry) {
          tab.state = SessionConnectionState.disconnected;
          tab.message = parent.message;
        } else if (parent.state == SessionConnectionState.disconnected && _reconnectingParents.add(parent)) {
          try {
            await reconnect(parent);
          } finally {
            _reconnectingParents.remove(parent);
          }
        }
        if (!current() || !parent.isConnected || parent.exited) return;
      }
      final service = _service as SessionAgentService;
      final id = tab.agentSession!;
      final host = await service.sessionAgentAction(parent.sessionId, 'probe');
      if (!current() || !parent.isConnected) return;
      if (host['installed'] == true && host['active'] == true && host['ready'] != true) return;
      if (host['ready'] != true) throw const AppException(AppErrorCode.unsupported, 'Session agent unavailable');
      final sessions = (host['sessions'] as List).whereType<Map<String, dynamic>>();
      if (!sessions.any((s) => s['session'] == id && s['running'] == true)) {
        tab.exited = true;
        tab.agentError = null;
        tab.state = SessionConnectionState.disconnected;
        await _saveAgentBookmark(tab, remember: false);
        return;
      }
      if (tab._events != null) {
        // Close this device’s stale channel before opening its replacement.
        unawaited(tab._events?.cancel());
        unawaited(tab._output?.cancel());
        tab._events = null;
        tab._output = null;
        await _service.close(tab.sessionId);
        if (!current() || !parent.isConnected) return;
      }
      final attached = await service.attachAgentSession(parent.sessionId, id, large: tab.agentLargeRequested);
      if (!current() || !parent.isConnected) {
        await _service.close(attached.handle.id);
        return;
      }
      tab
        .._sessionId = attached.handle.id
        ..agentWire = attached.wire
        ..customTitle ??= (host['labels'] as Map?)?[id] as String?
        ..state = SessionConnectionState.connected
        ..agentError = null
        ..message = null
        .._retryStep = 0;
      _render(tab, const TerminalRenderFrame('', reset: true));
      _listen(tab, attached.handle);
      await _service.resize(tab.sessionId, TerminalSize(tab.terminal.viewWidth, tab.terminal.viewHeight));
      if (!_disposed && _open.contains(tab) && tab._focusAfterRestore && state.active == parent) {
        activate(state.tabs.indexOf(tab.owner ?? tab));
      }
      tab._focusAfterRestore = false;
    } on AppException catch (error) {
      if (current() && parent.isConnected) {
        final offline = {
          AppErrorCode.offline,
          AppErrorCode.serverUnreachable,
          AppErrorCode.cancelled,
        }.contains(error.code);
        final waitingForViewerSlot =
            error.args['field'] == 'session_agent' &&
            const {'another viewer is attached', 'session viewer limit reached'} // l10n-ignore: native validation rules
                .contains(error.args['rule']);
        tab.agentError = offline ? null : error;
        if (!offline && !waitingForViewerSlot) tab.state = SessionConnectionState.disconnected;
      }
    } finally {
      tab._reattaching = false;
      if (!_disposed && _open.contains(tab)) {
        _scheduleAgent(tab);
        _touch();
      }
    }
  }

  void updateTmuxNames(TerminalTab parent, List<TmuxSession> sessions) {
    var changed = false;
    for (final tab in state.tabs.where((tab) => tab.tmuxParent == parent)) {
      final latest = sessions.where((session) => session.matches(tab.tmuxSession)).firstOrNull;
      if (latest != null && tab.tmuxSession?.name != latest.name) {
        tab.tmuxSession = latest;
        changed = true;
      }
    }
    if (changed) _touch();
  }

  Future<void> detachChildSession(TerminalTab tab) async {
    final parent = tab.sshParent;
    if (parent == null || !_open.contains(tab)) return;
    if (state.active == tab && _open.contains(parent)) {
      activate(state.tabs.indexOf(parent.owner ?? parent));
      focusPane(parent);
    }
    await close(tab);
  }

  /// Adopt an already opened, profile-owned native handle without reconnecting
  /// or spawning another process. Used by approved CLI and runtime operations.
  TerminalTab openHandle({required TerminalTarget target, required TerminalSessionHandle handle}) {
    if (_disposed) {
      unawaited(_service.close(handle.id));
      throw const AppException(AppErrorCode.notFound, 'Session closed', reason: AppErrorReason.sessionClosed);
    }
    final existing = _open.where((tab) => tab.sessionId == handle.id).firstOrNull;
    if (existing != null) {
      activate(state.tabs.indexOf(existing.owner ?? existing));
      return existing;
    }
    final tab = _adopt(target, handle);
    final tabs = [...state.tabs, tab];
    state = state.copyWith(tabs: tabs, activeIndex: tabs.length - 1);
    return tab;
  }

  /// A tab for an opened [handle]: terminal, output and events bound.
  TerminalTab _adopt(TerminalTarget target, TerminalSessionHandle handle) {
    final tab = _newTab(target, handle.id);
    _open.add(tab);
    _listen(tab, handle);
    return tab;
  }

  TerminalTab _newTab(TerminalTarget target, TerminalSessionId id) {
    final scrollback = ref.read(settingsServiceProvider).currentLocal.terminalScrollback;
    final terminal = Terminal(maxLines: scrollback, platform: _platform);
    final tab = TerminalTab(sessionId: id, target: target, terminal: terminal, controller: TerminalController())
      .._manager = this;
    if (tab.isLocal && (AppPlatform.isMacOS || AppPlatform.isLinux || AppPlatform.isWindows)) {
      tab._images = TerminalImages(terminal);
    }
    _bindTerminal(tab, _service);
    return tab;
  }

  void _listen(TerminalTab tab, TerminalSessionHandle handle) {
    // Reset markers share the byte queue: old buffered data drains first,
    // then the parser and view reset before the new snapshot is replayed.
    tab
      .._output =
          yieldingTerminalFrames(
            handle.framedOutput ?? handle.output.map(TerminalOutputFrame.new),
            encoding: () => tab.encoding,
            inlineImages: tab._images != null,
          ).listen((frame) {
            if (tab.sessionId == handle.id) tab._manager._render(tab, frame);
          })
      .._events = handle.events.listen((event) {
        if (tab.sessionId == handle.id) tab._manager._onEvent(tab, event);
      });
  }

  void _render(TerminalTab tab, TerminalRenderFrame frame) {
    if (!_open.contains(tab)) return;
    if (frame.reset) {
      final previous = tab.terminal;
      previous.onOutput = null;
      previous.onResize = null;
      previous.onTitleChange = null;
      tab.controller.clearSelection();
      tab.terminal = Terminal(maxLines: previous.maxLines, platform: _platform)
        ..resize(previous.viewWidth, previous.viewHeight);
      final images = tab._images;
      if (images != null) {
        tab._images = TerminalImages(tab.terminal)..cell = images.cell;
        images.dispose();
      }
      tab.renderGeneration++;
      _bindTerminal(tab, _service);
      _touch();
    } else if (frame.graphic) {
      final decode = tab._images?.accept(frame.text, replay: frame.replay);
      if (decode != null) tab._output?.pause(decode);
    } else {
      final terminal = tab.terminal;
      final output = terminal.onOutput;
      // The session agent owns terminal query replies for all attached viewers.
      if (tab.agentSession != null || (frame.replay && tab._images != null)) terminal.onOutput = null;
      try {
        terminal.write(frame.text);
      } finally {
        terminal.onOutput = output;
      }
      final visible = visibleTerminalText(frame.text);
      _noteActivity(tab, bell: visible.contains('\x07'), text: visible.trim().isNotEmpty);
    }
  }

  /// Hand off the live editor PTY, including its subscriptions and scrollback.
  bool moveEditorTabTo(TerminalTab tab, TerminalTabsController workspace) {
    if (identical(this, workspace) ||
        workspace._disposed ||
        !identical(_service, workspace._service) ||
        !state.tabs.contains(tab) ||
        tab.panes.isNotEmpty ||
        tab.sshParent != null) {
      return false;
    }
    final remaining = [...state.tabs]..remove(tab);
    final active = remaining.indexOf(state.activeTab ?? tab);
    _open.remove(tab);
    _seen(tab);
    tab._manager = workspace;
    workspace._open.add(tab);
    workspace._bindTerminal(tab, workspace._service);
    state = state.copyWith(
      tabs: remaining,
      activeIndex: active >= 0 ? active : state.activeIndex.clamp(0, remaining.isEmpty ? 0 : remaining.length - 1),
    );
    final tabs = [...workspace.state.tabs, tab];
    workspace.state = workspace.state.copyWith(tabs: tabs, activeIndex: tabs.length - 1);
    return true;
  }

  /// Most panes in one tab.
  static const maxPanes = 9;

  /// Opens another session beside the focused pane. The standalone terminal
  /// splits just that pane; the workspace arranges its panes along one axis.
  /// Returns null when the tab is full or went away meanwhile.
  Future<TerminalTab?> split(TerminalTab tab, Axis axis) async {
    final host = tab.owner ?? tab;
    if (host.allPanes.length >= maxPanes) return null;
    final generation = _generation;
    final service = ref.read(terminalServiceProvider);
    final source = host.focused;
    final target = _current(source.target);
    final handle = await service.openTarget(target: target, size: TerminalSize.initial);
    if (_disposed ||
        generation != _generation ||
        !state.tabs.contains(host) ||
        !_open.contains(source) ||
        host.allPanes.length >= maxPanes) {
      await service.close(handle.id);
      return null;
    }
    final pane = _adopt(target, handle)..owner = host;
    final layout = host.paneLayout ?? TerminalPaneLeaf(host);
    host.paneLayout = layout.replace(source, TerminalPanePair(axis, TerminalPaneLeaf(source), TerminalPaneLeaf(pane)));

    host.panes.add(pane);
    if (identical(host.focused, source)) host.focusedPane = host.panes.length;
    _touch();
    return pane;
  }

  /// The saved host an SSH target stands for now. Moving a host into or out
  /// of a team gives it a new id: follow this device's move, else (moved on
  /// another device) take the one host with the same name, address, port and
  /// user. Anything else keeps the target as it is.
  TerminalTarget _current(TerminalTarget target) {
    if (target is! SshTerminalTarget) return target;
    final hosts = ref.read(hostsProvider).value ?? const <Host>[];
    final old = target.host;
    if (hosts.any((h) => h.id == old.id)) return target;
    final movedTo = ref.read(movedObjectsProvider)[old.id.value];
    final replacement =
        hosts.where((h) => h.id.value == movedTo).firstOrNull ??
        switch (hosts
            .where(
              (h) => h.name == old.name && h.address == old.address && h.port == old.port && h.username == old.username,
            )
            .toList()) {
          [final only] => only,
          _ => null,
        };
    return replacement == null ? target : SshTerminalTarget(replacement);
  }

  /// Gives input to [pane] of its tab.
  void focusPane(TerminalTab pane) {
    final host = pane.owner ?? pane;
    final index = host.allPanes.indexOf(pane);
    if (index < 0 || index == host.focusedPane) return;
    host.focusedPane = index;
    if (_viewing && identical(state.activeTab, host)) _seen(pane);
    _touch();
  }

  /// Moves input to the next (or previous) pane of the active tab.
  void focusNextPane({bool backwards = false}) {
    final host = state.activeTab;
    if (host == null || host.panes.isEmpty) return;
    final count = host.allPanes.length;
    focusPane(host.allPanes[(host.focusedPane + (backwards ? count - 1 : 1)) % count]);
  }

  void resizeSplit(TerminalPanePair split, double fraction) {
    split.fraction = fraction.clamp(0.0, 1.0);
    _touch();
  }

  void _bindTerminal(TerminalTab tab, TerminalService service) {
    final terminal = tab.terminal;
    terminal.onOutput = (data) => _write(tab, data);
    tab.controller.paintImages = tab._images?.paint;
    terminal.onResize = (w, h, cw, ch) {
      // The shell redraws its prompt after a resize; that is not activity.
      tab._resizedAt = DateTime.now();
      final images = tab._images;
      if (images != null && cw > 0 && ch > 0) {
        images.cell = Size(cw.toDouble(), ch.toDouble());
      }
      unawaited(
        service.resize(
          tab.sessionId,
          TerminalSize(
            w,
            h,
            pixelWidth: images == null ? 0 : w * images.cell.width.round(),
            pixelHeight: images == null ? 0 : h * images.cell.height.round(),
          ),
        ),
      );
    };
    terminal.onTitleChange = (title) {
      tab.title = title;
      _touch();
    };
  }

  void _onEvent(TerminalTab tab, TerminalEvent event) {
    if (!_open.contains(tab)) return;
    switch (event) {
      case TerminalStateChanged(:final state, :final message, :final retryable):
        if (!tab.isConnected || state != SessionConnectionState.connected) _invalidateInput(tab);
        tab
          ..state = state
          ..message = message;
        if (tab.agentSession != null && state == SessionConnectionState.disconnected && !tab.exited) {
          _waitForAgent(tab);
        }
        if (tab.sshParent == null) {
          if (state == SessionConnectionState.connected) tab._allowSshRetry = true;
          if (state == SessionConnectionState.disconnected && !retryable) tab._allowSshRetry = false;
          for (final child in _open.where((t) => t.sshParent == tab && t.agentSession != null && !t.exited)) {
            if (state == SessionConnectionState.disconnected) {
              _waitForAgent(child);
              if (!retryable) {
                child.state = SessionConnectionState.disconnected;
                child.message = message;
              }
            } else if (state == SessionConnectionState.connected && !child.isConnected) {
              _waitForAgent(child, now: true);
            } else if ((state == SessionConnectionState.awaitingHostKey ||
                    state == SessionConnectionState.awaitingPassword) &&
                this.state.active == child) {
              child._focusAfterRestore = true;
              activate(this.state.tabs.indexOf(tab.owner ?? tab));
              focusPane(tab);
            }
          }
        }
        if (state != SessionConnectionState.awaitingPassword) tab.passwordPrompt = null;
        if (state == SessionConnectionState.connected) {
          tab._connectedAt ??= DateTime.now();
          tab.exited = false;
          if (tab.hostKey?.changed != true) tab.hostKey = null;
          final pending = List.of(tab._pending);
          tab._pending.clear();
          for (final p in pending) {
            _send(tab, p);
          }
        }
      case TerminalHostKeyPrompt(:final info):
        tab.hostKey = info;
      case TerminalPasswordPrompt():
        tab.passwordPrompt = event;
      case TerminalTitleChanged(:final title):
        tab.title = title;
      case TerminalExited(:final exitCode):
        if (tab.agentSession != null) {
          // A closed channel alone says nothing about the remote process.
          // Probe the same session ID after the SSH transport is available.
          if (!tab.exited) _waitForAgent(tab);
          break;
        }
        if (tab.sshParent != null && exitCode == 0) {
          unawaited(detachChildSession(tab));
          return;
        }
        if (tab.sshParent == null && exitCode != null) tab._allowSshRetry = false;
        tab.exited = true;
        if (!_watched(tab)) tab.attention = true;
    }
    _updateMetrics(tab);
    _touch();
  }

  void _waitForAgent(TerminalTab tab, {bool now = false}) {
    _invalidateInput(tab);
    tab._pending.clear();
    tab.state = SessionConnectionState.reconnecting;
    tab.agentError = null;
    if (tab.sshParent?._allowSshRetry == false) {
      tab.state = SessionConnectionState.disconnected;
      return;
    }
    _scheduleAgent(tab, now: now);
  }

  void showFind(TerminalTab tab, bool open) {
    if (!_open.contains(tab)) return;
    tab.findOpen = open;
    _touch();
  }

  void setEncoding(TerminalTab tab, TerminalEncoding encoding) {
    if (!_open.contains(tab)) return;
    tab.encoding = encoding;
    tab.encodingRejected = false;
    _touch();
  }

  /// Keyboard input from the xterm widget.
  void _write(TerminalTab tab, String data) {
    if (tab.isConnected) _send(tab, data);
  }

  void _send(TerminalTab tab, String data) {
    if (!_open.contains(tab) || !tab.isConnected || data.isEmpty) return;
    final bytes = tab.encoding.encode(data);
    if (bytes == null) {
      tab.encodingRejected = true;
      _touch();
      return;
    }
    if (tab.encodingRejected) {
      tab.encodingRejected = false;
      _touch();
    }
    if (data == '\x0c') tab._images?.dismissVisiblePreviews();
    tab._input.add(bytes);
    if (tab._sendingInput) return;
    tab._sendingInput = true;
    unawaited(_drainInput(tab, tab._inputGeneration));
  }

  // Await the native write before dispatching the next input event. Otherwise
  // async bridge calls can deliver a later key (including Enter) first.
  Future<void> _drainInput(TerminalTab tab, int generation) async {
    while (tab._manager._open.contains(tab) &&
        tab.isConnected &&
        generation == tab._inputGeneration &&
        tab._input.isNotEmpty) {
      final bytes = tab._input.removeFirst();
      try {
        await _service.write(tab.sessionId, bytes);
      } catch (_) {
        if (tab._manager._open.contains(tab) && generation == tab._inputGeneration) {
          _invalidateInput(tab);
          tab
            ..state = SessionConnectionState.disconnected
            ..message = null;
          if (tab.agentSession != null) _waitForAgent(tab);
          tab._manager._updateMetrics(tab);
          tab._manager._touch();
        }
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
    }
    if (generation == tab._inputGeneration) tab._sendingInput = false;
  }

  // Queued input belongs to one connection. An already-dispatched native
  // write cannot be recalled, but its completion must not affect a new one.
  void _invalidateInput(TerminalTab tab) {
    tab._inputGeneration++;
    for (final bytes in tab._input) {
      bytes.fillRange(0, bytes.length, 0);
    }
    tab._input.clear();
    tab._sendingInput = false;
  }

  void _sendOrQueue(TerminalTab tab, String data) {
    if (tab.isConnected) {
      _send(tab, data);
    } else if (tab.agentSession == null) {
      tab._pending.add(data);
    }
  }

  void activate(int index) {
    if (index < 0 || index >= state.tabs.length) return;
    if (_viewing) state.tabs[index].allPanes.forEach(_seen);
    state = state.copyWith(activeIndex: index);
  }

  /// Whether the terminal workspace is on screen (reported by the screen).
  bool _viewing = false;

  /// Output right after connecting (banner, prompt) is ignored for this long.
  @visibleForTesting
  static Duration activityGrace = const Duration(seconds: 3);

  /// Delay between the first unseen output and marking the tab.
  @visibleForTesting
  static Duration activityQuiet = const Duration(milliseconds: 1500);

  void setViewing(bool viewing) {
    if (_viewing == viewing) return;
    _viewing = viewing;
    final active = state.activeTab;
    if (viewing && active != null && active.anyAttention) {
      active.allPanes.forEach(_seen);
      _touch();
    }
  }

  void _seen(TerminalTab tab) {
    tab._quiet?.cancel();
    tab.attention = false;
  }

  bool _watched(TerminalTab tab) => _viewing && identical(state.activeTab, tab.owner ?? tab);

  /// Output in an unwatched tab marks it shortly after it starts, whether the
  /// command finished or keeps streaming (ping, tail -f); a bell marks it at
  /// once. The first seconds after connecting (banner, prompt) never count.
  void _noteActivity(TerminalTab tab, {required bool bell, required bool text}) {
    final connected = tab._connectedAt, resized = tab._resizedAt, now = DateTime.now();
    if (_watched(tab) ||
        tab.attention ||
        (!bell && !text) ||
        connected == null ||
        now.difference(connected) < activityGrace ||
        (resized != null && now.difference(resized) < activityGrace)) {
      return;
    }
    if (bell) {
      tab._quiet?.cancel();
      if (!tab.attention) {
        tab.attention = true;
        _touch();
      }
      return;
    }
    if (tab._quiet?.isActive ?? false) return;
    tab._quiet = Timer(activityQuiet, () {
      if (!_open.contains(tab) || _watched(tab) || tab.attention) return;
      tab.attention = true;
      _touch();
    });
  }

  Future<void> answerHostKey(TerminalTab tab, HostKeyDecision decision) async {
    tab.hostKey = null;
    _touch();
    await ref.read(terminalServiceProvider).answerHostKey(tab.sessionId, decision);
  }

  /// Answers the connect-time password prompt (`null` cancels). The secret
  /// is handed to the core and wiped; it is never stored.
  Future<void> answerPassword(TerminalTab tab, SecretText? password) async {
    tab.passwordPrompt = null;
    _touch();
    await ref.read(terminalServiceProvider).answerPassword(tab.sessionId, password);
  }

  Future<void> reconnect(TerminalTab tab) async {
    if (!_open.contains(tab)) return;
    if (tab.agentSession != null) {
      if (tab.exited) return;
      tab.sshParent!._allowSshRetry = true;
      tab._retryStep = 0;
      _waitForAgent(tab, now: true);
      _touch();
      return;
    }
    _invalidateInput(tab);
    tab._allowSshRetry = true;
    tab.state = SessionConnectionState.reconnecting;
    _updateMetrics(tab);
    _touch();
    await _service.reconnect(tab.sessionId);
  }

  /// Closes one session: a pane leaves its tab; a split tab hands its
  /// place to its first pane; any other tab leaves the strip.
  Future<void> close(TerminalTab tab) async {
    if (!_open.remove(tab)) return;
    tab._agentRetry?.cancel();
    final forgotten = _saveAgentBookmark(tab, remember: false);
    tab._quiet?.cancel();
    _invalidateInput(tab);
    // Remove the pane synchronously before any listeners can see disposed metrics.
    // An idle or paused output producer can finish cancellation only after the PTY closes.
    unawaited(tab._output?.cancel());
    unawaited(tab._events?.cancel());
    final owner = tab.owner;
    if (owner != null) {
      final index = owner.allPanes.indexOf(tab);
      owner.panes.remove(tab);
      owner.paneLayout = owner.panes.isEmpty ? null : owner.paneLayout?.replace(tab, null);
      tab.owner = null;
      if (owner.focusedPane >= index && owner.focusedPane > 0) owner.focusedPane--;
      _touch();
    } else if (tab.panes.isNotEmpty && state.tabs.contains(tab)) {
      final focused = tab.focused;
      final heir = tab.panes.removeAt(0)..owner = null;
      heir.panes.addAll(tab.panes);
      for (final pane in heir.panes) {
        pane.owner = heir;
      }
      heir
        ..paneLayout = heir.panes.isEmpty ? null : tab.paneLayout?.replace(tab, null)
        ..focusedPane = tab.paneLayout != null && !identical(focused, tab) ? heir.allPanes.indexOf(focused) : 0
        ..customTitle ??= tab.customTitle;
      tab.panes.clear();
      tab.paneLayout = null;
      final tabs = [...state.tabs];
      tabs[tabs.indexOf(tab)] = heir;
      state = state.copyWith(tabs: tabs);
    } else {
      final tabs = [...state.tabs]..remove(tab);
      final active = state.activeTab;
      final next = active != null && tabs.contains(active)
          ? tabs.indexOf(active)
          : state.activeIndex.clamp(0, tabs.isEmpty ? 0 : tabs.length - 1);
      state = state.copyWith(tabs: tabs, activeIndex: next);
    }
    for (final child in _open.where((child) => child.sshParent == tab).toList()) {
      await close(child);
    }
    tab._images?.dispose();
    tab._metrics.dispose();
    if (tab._events != null) await _service.close(tab.sessionId);
    await forgotten;
  }

  /// Closes a strip tab with all its panes.
  Future<void> closeTab(TerminalTab tab) async {
    for (final pane in [...tab.panes]) {
      await close(pane);
    }
    await close(tab);
  }

  /// Moves the tab at [from] to [to] (drag in the tab strip or column); the
  /// active tab stays active.
  void moveTab(int from, int to) {
    final tabs = [...state.tabs];
    if (from == to || from < 0 || to < 0 || from >= tabs.length || to >= tabs.length) return;
    final active = tabs[state.activeIndex.clamp(0, tabs.length - 1)];
    tabs.insert(to, tabs.removeAt(from));
    state = state.copyWith(tabs: tabs, activeIndex: tabs.indexOf(active));
  }

  void rename(TerminalTab tab, String? name) {
    final trimmed = name?.trim();
    tab.customTitle = trimmed == null || trimmed.isEmpty ? null : trimmed;
    _touch();
  }

  Future<TerminalTab> duplicate(TerminalTab tab) => openTarget(tab.target);

  Future<void> closeOthers(TerminalTab keep) async {
    final source = keep.sshParent;
    for (final tab in [...state.tabs]) {
      if (tab != keep && tab != (source?.owner ?? source)) await closeTab(tab);
    }
    final index = state.tabs.indexOf(keep);
    if (index >= 0) activate(index);
  }

  Future<void> closeToRight(TerminalTab tab) async {
    final index = state.tabs.indexOf(tab);
    if (index < 0) return;
    for (final other in state.tabs.sublist(index + 1).toList()) {
      await closeTab(other);
    }
  }

  Future<void> closeActive() async {
    final tab = state.active;
    if (tab != null) await close(tab);
  }

  void closeAll() {
    _closeSessions();
    if (state.tabs.isNotEmpty) state = const TerminalTabsState();
  }

  void _closeSessions() {
    _generation++;
    for (final tab in List.of(_open)) {
      tab._agentRetry?.cancel();
      tab._images?.dispose();
      tab._metrics.dispose();
      _invalidateInput(tab);
      unawaited(tab._output?.cancel());
      unawaited(tab._events?.cancel());
      if (tab._events != null) unawaited(_service.close(tab.sessionId));
    }
    _open.clear();
  }

  /// "Insert": types [text] at the prompt of the active tab without
  /// pressing Enter. Returns false if there is no tab.
  bool insertIntoActive(String text) {
    final tab = state.active;
    if (tab == null || (tab.agentSession != null && !tab.isConnected)) return false;
    if (text.contains('\x1b') ||
        (RegExp(r'[\r\n]').hasMatch(text) && (!tab.isConnected || !tab.terminal.bracketedPasteMode))) {
      return false;
    }
    if (tab.isConnected) {
      tab.terminal.paste(text);
      return !tab.encodingRejected;
    } else {
      _sendOrQueue(tab, text);
    }
    return true;
  }

  /// "Run": callers must have shown the run confirmation first (§16).
  void runInTab(TerminalTab tab, String command) {
    // Local generated/snippet execution needs its own native approval target.
    // Typing and explicit Insert remain ordinary terminal input.
    if (tab.isLocal || !_open.contains(tab)) return;
    if (tab.isConnected && command.contains('\n') && tab.terminal.bracketedPasteMode && !command.contains('\x1b')) {
      // One bracketed paste, then Enter: an interactive client (psql, mysql,
      // clickhouse-client, a shell) receives the multi-line statement as a
      // whole instead of executing it line by line. Line breaks are sent as
      // CR, like a paste from a real terminal.
      tab.terminal.paste(command.replaceAll('\r\n', '\n').replaceAll('\n', '\r'));
      if (!tab.encodingRejected) _send(tab, '\r');
    } else {
      _sendOrQueue(tab, '$command\r');
    }
  }

  void _disposeAll() {
    _disposed = true;
    _closeSessions();
  }
}

final terminalTabsProvider = NotifierProvider<TerminalTabsController, TerminalTabsState>(TerminalTabsController.new);
