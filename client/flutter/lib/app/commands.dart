import 'dart:async';

import 'package:consolecrypt/ai/command_palette.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/navigation_customization.dart';
import 'package:consolecrypt/app/navigation_registry.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/app/sidebar_state.dart';
import 'package:consolecrypt/app/theme/glass_metrics.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/settings.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/terminal/terminal_minimal_mode.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:consolecrypt/terminal/terminal_target_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum AppCommandId {
  commandPalette,
  newTerminalTab,
  closeTerminalTab,
  newHost,
  lockVault,
  openSettings,
  snippets,
  toggleSidebar,
  cycleWorkspace,
  splitTerminalRight,
  splitTerminalDown,
  nextTerminalPane,
  previousTerminalTab,
  nextTerminalTab,
  toggleTerminalMinimalMode,
  customizeSidebar,
  editorCommands.editor(),
  editorQuick.editor(),
  editorSearchFiles.editor(),
  editorSave.editor(),
  editorSplit.editor(),
  editorCompare.editor(),
  editorFind.editor(),
  editorReplace.editor(),
  editorLine.editor(),
  editorComplete.editor(),
  editorNextMatch.editor(),
  editorMoveUp.editor(),
  editorMoveDown.editor(),
  editorCopyUp.editor(),
  editorCopyDown.editor(),
  editorToggleFold.editor(),
  editorComment.editor(),
  goTerminal(ShellBranch.terminal),
  goEditor(ShellBranch.editor),
  goQueues(ShellBranch.queues),
  goRemoteFiles(ShellBranch.remoteFiles),
  goPasswords(ShellBranch.passwords),
  goKubernetes(ShellBranch.kubernetes),
  goHosts(ShellBranch.hosts),
  goDocker(ShellBranch.docker),
  goSftp(ShellBranch.sftp),
  goMonitoring(ShellBranch.monitoring),
  goDatabases(ShellBranch.databases),
  goAutomation(ShellBranch.automation),
  goCredentials(ShellBranch.credentials),
  goKnownHosts(ShellBranch.knownHosts),
  goSharing(ShellBranch.sharing),
  goRdp(ShellBranch.rdp),
  goTcpdump(ShellBranch.tcpdump),
  goPortCheck(ShellBranch.portCheck),
  goTunnels(ShellBranch.tunnels),
  goDevices(ShellBranch.devices),
  goSync(ShellBranch.sync),
  goBackups(ShellBranch.backups);

  const AppCommandId([this.section]) : editorOnly = false;
  const AppCommandId.editor() : editorOnly = true, section = null;
  final bool editorOnly;
  final ShellBranch? section;
}

/// A key combination: the platform primary modifier (⌘ on macOS, Ctrl
/// elsewhere) and/or Alt, optionally with Shift.
@immutable
final class ShortcutBinding {
  const ShortcutBinding(this.key, {this.primary = true, this.shift = false, this.alt = false});

  final LogicalKeyboardKey key;
  final bool primary, shift, alt;

  SingleActivator get activator => SingleActivator(
    key,
    meta: primary && AppPlatform.usesMeta,
    control: primary && !AppPlatform.usesMeta,
    shift: shift,
    alt: alt,
  );

  String get label => AppPlatform.shortcutLabel(key, shift: shift, alt: alt, primary: primary);

  /// Settings form: modifier letters, a colon and the logical key id.
  String encode() => '${primary ? 'p' : ''}${shift ? 's' : ''}${alt ? 'a' : ''}:${key.keyId}';

  static ShortcutBinding? decode(String value) {
    final (mods, id) = switch (value.split(':')) {
      [final mods, final id] => (mods, int.tryParse(id)),
      _ => ('', null),
    };
    final key = id == null ? null : LogicalKeyboardKey.findKeyByKeyId(id);
    if (key == null) return null;
    final binding = ShortcutBinding(
      key,
      primary: mods.contains('p'),
      shift: mods.contains('s'),
      alt: mods.contains('a'),
    );
    return binding.valid ? binding : null;
  }

  /// App shortcuts need ⌘/Ctrl or Alt so plain typing always reaches the
  /// terminal, and a real key (not a lone modifier).
  bool get valid => (primary || alt) && !_modifiers.contains(key);

  static final _modifiers = {
    ...LogicalKeyboardKey.expandSynonyms({
      LogicalKeyboardKey.shift,
      LogicalKeyboardKey.control,
      LogicalKeyboardKey.alt,
      LogicalKeyboardKey.meta,
    }),
    LogicalKeyboardKey.shift,
    LogicalKeyboardKey.control,
    LogicalKeyboardKey.alt,
    LogicalKeyboardKey.meta,
    LogicalKeyboardKey.capsLock,
    LogicalKeyboardKey.fn,
  };

  /// The combination currently held with [key] (from a key-down event).
  static ShortcutBinding fromKey(LogicalKeyboardKey key) {
    final keyboard = HardwareKeyboard.instance;
    return ShortcutBinding(
      key,
      primary: AppPlatform.usesMeta ? keyboard.isMetaPressed : keyboard.isControlPressed,
      shift: keyboard.isShiftPressed,
      alt: keyboard.isAltPressed,
    );
  }

  /// Terminal-only shortcuts remain available in the editor.
  bool reservedFor(AppCommandId id) {
    String k(LogicalKeyboardKey key, {bool shift = false}) => ShortcutBinding(key, shift: shift).encode();
    final taken = AppPlatform.usesMeta
        ? {
            for (final key in [
              LogicalKeyboardKey.keyQ,
              LogicalKeyboardKey.keyH,
              LogicalKeyboardKey.keyM,
              LogicalKeyboardKey.keyC,
              LogicalKeyboardKey.keyV,
              LogicalKeyboardKey.keyX,
              LogicalKeyboardKey.keyA,
              LogicalKeyboardKey.keyZ,
              LogicalKeyboardKey.space,
              LogicalKeyboardKey.tab,
            ])
              k(key),
            k(LogicalKeyboardKey.keyZ, shift: true),
          }
        : {
            for (final key in [
              LogicalKeyboardKey.keyC,
              LogicalKeyboardKey.keyV,
              LogicalKeyboardKey.keyZ,
              LogicalKeyboardKey.keyA,
              if (id.editorOnly) ...[
                LogicalKeyboardKey.keyX,
                LogicalKeyboardKey.keyY,
              ] else ...[
                LogicalKeyboardKey.keyD,
                LogicalKeyboardKey.keyR,
                LogicalKeyboardKey.keyE,
                LogicalKeyboardKey.keyU,
              ],
            ])
              k(key),
            if (!id.editorOnly) ...[k(LogicalKeyboardKey.keyC, shift: true), k(LogicalKeyboardKey.keyV, shift: true)],
            const ShortcutBinding(LogicalKeyboardKey.f4, primary: false, alt: true).encode(),
          };
    return taken.contains(encode());
  }

  @override
  bool operator ==(Object other) =>
      other is ShortcutBinding &&
      other.key == key &&
      other.primary == primary &&
      other.shift == shift &&
      other.alt == alt;

  @override
  int get hashCode => Object.hash(key, primary, shift, alt);
}

/// Keep punctuation shortcuts on the same physical keys in non-Latin layouts.
class _PhysicalCommandActivator extends ShortcutActivator {
  const _PhysicalCommandActivator(this.binding, this.physical);
  final ShortcutBinding binding;
  final PhysicalKeyboardKey physical;

  @override
  String debugDescribeKeys() => binding.activator.debugDescribeKeys();

  @override
  bool accepts(KeyEvent event, HardwareKeyboard state) =>
      binding.activator.accepts(event, state) ||
      (event is KeyDownEvent &&
          event.physicalKey == physical &&
          state.isMetaPressed == binding.activator.meta &&
          state.isControlPressed == binding.activator.control &&
          state.isAltPressed == binding.alt &&
          state.isShiftPressed == binding.shift);
}

/// A configurable command. Editor commands are registered only in the editor.
final class AppCommand {
  const AppCommand(this.id, this._binding, {this.macBinding});

  final AppCommandId id;
  final ShortcutBinding? _binding;
  final ShortcutBinding? macBinding;
  ShortcutBinding? get binding => macBinding != null && AppPlatform.usesMeta ? macBinding : _binding;

  SingleActivator? get activator => binding?.activator;

  ShortcutActivator? get keyboardActivator {
    final shortcut = binding;
    if (shortcut == null) return null;
    final physical = switch (shortcut.key) {
      LogicalKeyboardKey.comma => PhysicalKeyboardKey.comma,
      LogicalKeyboardKey.slash => PhysicalKeyboardKey.slash,
      LogicalKeyboardKey.backslash => PhysicalKeyboardKey.backslash,
      LogicalKeyboardKey.bracketLeft => PhysicalKeyboardKey.bracketLeft,
      LogicalKeyboardKey.bracketRight => PhysicalKeyboardKey.bracketRight,
      _ => null,
    };
    return physical == null ? shortcut.activator : _PhysicalCommandActivator(shortcut, physical);
  }

  String get shortcutLabel => binding?.label ?? '';

  /// Menu / palette title in the UI language.
  String label(AppLocalizations l) => switch (id) {
    AppCommandId.commandPalette => l.commandPalette,
    AppCommandId.newTerminalTab => l.commandNewTerminalTab,
    AppCommandId.closeTerminalTab => l.glassCloseTab,
    AppCommandId.newHost => l.commandNewHost,
    AppCommandId.lockVault => l.commandLockVault,
    AppCommandId.openSettings => l.commandOpenSettings,
    AppCommandId.snippets => l.navSnippets,
    AppCommandId.cycleWorkspace => l.layoutCycle,
    AppCommandId.toggleSidebar => l.commandToggleSidebar,
    AppCommandId.customizeSidebar => l.navigationCustomize,
    AppCommandId.splitTerminalRight => l.terminalSplitRight,
    AppCommandId.splitTerminalDown => l.terminalSplitDown,
    AppCommandId.nextTerminalPane => l.terminalNextPane,
    AppCommandId.previousTerminalTab => l.terminalPreviousTab,
    AppCommandId.nextTerminalTab => l.terminalNextTab,
    AppCommandId.toggleTerminalMinimalMode => l.terminalMinimalMode,
    AppCommandId.editorCommands => l.editorCommands,
    AppCommandId.editorQuick => l.editorQuick,
    AppCommandId.editorSearchFiles => l.editorSearchFiles,
    AppCommandId.editorSave => l.commonSave,
    AppCommandId.editorSplit => l.terminalSplitRight,
    AppCommandId.editorCompare => l.editorCompare,
    AppCommandId.editorFind => l.editorFind,
    AppCommandId.editorReplace => l.dbFindReplace,
    AppCommandId.editorLine => l.editorLine,
    AppCommandId.editorComplete => l.editorComplete,
    AppCommandId.editorNextMatch => l.editorNextMatch,
    AppCommandId.editorMoveUp => l.editorMoveUp,
    AppCommandId.editorMoveDown => l.editorMoveDown,
    AppCommandId.editorCopyUp => l.editorCopyUp,
    AppCommandId.editorCopyDown => l.editorCopyDown,
    AppCommandId.editorToggleFold => l.editorToggleFold,
    AppCommandId.editorComment => l.dbComment,
    _ => shellBranchLabel(id.section!, l),
  };
}

/// Factory shortcuts.
const appCommands = [
  AppCommand(AppCommandId.commandPalette, ShortcutBinding(LogicalKeyboardKey.keyK)),
  AppCommand(AppCommandId.newTerminalTab, ShortcutBinding(LogicalKeyboardKey.keyT)),
  AppCommand(AppCommandId.closeTerminalTab, ShortcutBinding(LogicalKeyboardKey.keyW)),
  AppCommand(AppCommandId.newHost, ShortcutBinding(LogicalKeyboardKey.keyN)),
  AppCommand(AppCommandId.lockVault, ShortcutBinding(LogicalKeyboardKey.keyL)),
  AppCommand(AppCommandId.openSettings, ShortcutBinding(LogicalKeyboardKey.comma)),
  AppCommand(AppCommandId.snippets, ShortcutBinding(LogicalKeyboardKey.period)),
  AppCommand(AppCommandId.cycleWorkspace, ShortcutBinding(LogicalKeyboardKey.keyJ, shift: true)),
  AppCommand(AppCommandId.toggleSidebar, ShortcutBinding(LogicalKeyboardKey.keyS, shift: true)),
  AppCommand(AppCommandId.customizeSidebar, ShortcutBinding(LogicalKeyboardKey.keyB, shift: true)),
  AppCommand(AppCommandId.splitTerminalRight, ShortcutBinding(LogicalKeyboardKey.bracketLeft)),
  AppCommand(AppCommandId.splitTerminalDown, ShortcutBinding(LogicalKeyboardKey.bracketRight)),
  AppCommand(AppCommandId.nextTerminalPane, ShortcutBinding(LogicalKeyboardKey.bracketRight, shift: true)),
  AppCommand(AppCommandId.previousTerminalTab, ShortcutBinding(LogicalKeyboardKey.arrowLeft)),
  AppCommand(AppCommandId.nextTerminalTab, ShortcutBinding(LogicalKeyboardKey.arrowRight)),
  AppCommand(AppCommandId.toggleTerminalMinimalMode, ShortcutBinding(LogicalKeyboardKey.keyM, shift: true)),
  AppCommand(AppCommandId.editorCommands, ShortcutBinding(LogicalKeyboardKey.keyP, shift: true)),
  AppCommand(AppCommandId.editorQuick, ShortcutBinding(LogicalKeyboardKey.keyP)),
  AppCommand(AppCommandId.editorSearchFiles, ShortcutBinding(LogicalKeyboardKey.keyF, shift: true)),
  AppCommand(AppCommandId.editorSave, ShortcutBinding(LogicalKeyboardKey.keyS)),
  AppCommand(AppCommandId.editorSplit, ShortcutBinding(LogicalKeyboardKey.backslash)),
  AppCommand(AppCommandId.editorCompare, null),
  AppCommand(AppCommandId.editorFind, ShortcutBinding(LogicalKeyboardKey.keyF)),
  AppCommand(
    AppCommandId.editorReplace,
    ShortcutBinding(LogicalKeyboardKey.keyH),
    macBinding: ShortcutBinding(LogicalKeyboardKey.keyF, alt: true),
  ),
  AppCommand(AppCommandId.editorLine, ShortcutBinding(LogicalKeyboardKey.keyG)),
  AppCommand(AppCommandId.editorComplete, ShortcutBinding(LogicalKeyboardKey.space)),
  AppCommand(AppCommandId.editorNextMatch, ShortcutBinding(LogicalKeyboardKey.keyD)),
  AppCommand(AppCommandId.editorMoveUp, ShortcutBinding(LogicalKeyboardKey.arrowUp, primary: false, alt: true)),
  AppCommand(AppCommandId.editorMoveDown, ShortcutBinding(LogicalKeyboardKey.arrowDown, primary: false, alt: true)),
  AppCommand(
    AppCommandId.editorCopyUp,
    ShortcutBinding(LogicalKeyboardKey.arrowUp, primary: false, alt: true, shift: true),
  ),
  AppCommand(
    AppCommandId.editorCopyDown,
    ShortcutBinding(LogicalKeyboardKey.arrowDown, primary: false, alt: true, shift: true),
  ),
  AppCommand(AppCommandId.editorComment, ShortcutBinding(LogicalKeyboardKey.slash)),
  AppCommand(AppCommandId.editorToggleFold, ShortcutBinding(LogicalKeyboardKey.bracketLeft, shift: true)),
  AppCommand(AppCommandId.goTerminal, ShortcutBinding(LogicalKeyboardKey.digit1)),
  AppCommand(AppCommandId.goEditor, ShortcutBinding(LogicalKeyboardKey.digit2)),
  AppCommand(AppCommandId.goPasswords, ShortcutBinding(LogicalKeyboardKey.digit3)),
  AppCommand(AppCommandId.goKubernetes, ShortcutBinding(LogicalKeyboardKey.digit4)),
  AppCommand(AppCommandId.goHosts, ShortcutBinding(LogicalKeyboardKey.digit5)),
  AppCommand(AppCommandId.goDocker, ShortcutBinding(LogicalKeyboardKey.digit6)),
  AppCommand(AppCommandId.goSftp, ShortcutBinding(LogicalKeyboardKey.digit7)),
  AppCommand(AppCommandId.goMonitoring, ShortcutBinding(LogicalKeyboardKey.digit8)),
  AppCommand(AppCommandId.goDatabases, ShortcutBinding(LogicalKeyboardKey.digit9)),
  AppCommand(AppCommandId.goAutomation, null),
  AppCommand(AppCommandId.goQueues, null),
  AppCommand(AppCommandId.goRemoteFiles, null),
  AppCommand(AppCommandId.goCredentials, null),
  AppCommand(AppCommandId.goKnownHosts, null),
  AppCommand(AppCommandId.goSharing, null),
  AppCommand(AppCommandId.goRdp, null),
  AppCommand(AppCommandId.goTcpdump, null),
  AppCommand(AppCommandId.goPortCheck, null),
  AppCommand(AppCommandId.goTunnels, null),
  AppCommand(AppCommandId.goDevices, null),
  AppCommand(AppCommandId.goSync, null),
  AppCommand(AppCommandId.goBackups, null),
];

/// Commands with the user's overrides (`id → encoded binding`, empty =
/// turned off); unknown or invalid values fall back to the factory one.
List<AppCommand> resolveAppCommands(Map<String, String> overrides) {
  // Existing user bindings take priority over defaults introduced in an update.
  final custom = {
    for (final command in appCommands)
      if (ShortcutBinding.decode(overrides[command.id.name] ?? '') case final ShortcutBinding binding)
        command.id: binding,
  };
  final assigned = custom.values.toSet();
  return [
    for (final command in appCommands)
      switch (overrides[command.id.name]) {
        '' => AppCommand(command.id, null),
        _ when custom.containsKey(command.id) => AppCommand(command.id, custom[command.id]),
        _ => assigned.contains(command.binding) ? AppCommand(command.id, null) : command,
      },
  ];
}

// Resolve conflicts across both scopes without registering editor keys globally.
final appCommandsProvider = Provider<List<AppCommand>>(
  (ref) => ref.watch(shortcutCommandsProvider).where((c) => !c.id.editorOnly).toList(),
);

final editorCommandsProvider = Provider<Map<AppCommandId, AppCommand>>(
  (ref) => {
    for (final command in ref.watch(shortcutCommandsProvider))
      if (command.id.editorOnly) command.id: command,
  },
);

final shortcutCommandsProvider = Provider<List<AppCommand>>((ref) {
  final overrides = ref.watch(localSettingsProvider.select((s) => s.value?.shortcutOverrides)) ?? const {};
  final synced = ref.watch(activeProfileProvider.select((p) => p?.isSynced ?? false));
  final available = {
    for (final item in ref.watch(availableNavigationSectionsProvider))
      if (!item.syncedOnly || synced) item.branch,
  };
  return resolveAppCommands(overrides)
      .where((c) => c.id != AppCommandId.cycleWorkspace || !AppPlatform.isMobile)
      .where(
        (c) => c.id.editorOnly
            ? available.contains(ShellBranch.editor)
            : c.id.section == null || available.contains(c.id.section),
      )
      .toList();
});

/// True while the settings capture a new shortcut: app shortcuts and the
/// macOS menu key equivalents step aside so the combination can be read.
final shortcutCaptureProvider = NotifierProvider<ShortcutCapture, bool>(ShortcutCapture.new);

final class ShortcutCapture extends Notifier<bool> {
  @override
  bool build() => false;

  set active(bool value) => state = value;
}

AppCommand commandFor(AppCommandId id, [List<AppCommand> commands = appCommands]) =>
    commands.firstWhere((c) => c.id == id);

// A terminal action may precede the first editor mount or workspace restore.
enum EditorTool { palette, quick, search }

final editorToolRequestProvider = NotifierProvider<EditorToolRequest, EditorTool?>(EditorToolRequest.new);

class EditorToolRequest extends Notifier<EditorTool?> {
  @override
  EditorTool? build() {
    ref.watch(activeProfileProvider.select((p) => p?.id));
    ref.watch(appStageProvider);
    return null;
  }

  void open(EditorTool tool) => state = tool;
  void clear() => state = null;
}

// Each workspace owns its document. Keyboard and native menu
// dispatch use the same request and keep the existing user shortcut binding.
final editorCloseTabRequestsProvider = NotifierProvider<EditorCloseTabRequests, int>(EditorCloseTabRequests.new);

final automationCloseTabRequestsProvider = NotifierProvider<EditorCloseTabRequests, int>(EditorCloseTabRequests.new);

class EditorCloseTabRequests extends Notifier<int> {
  @override
  int build() => 0;

  void request() => state++;
}

class AppCommandIntent extends Intent {
  const AppCommandIntent(this.id);

  final AppCommandId id;
}

/// Executes [AppCommand]s. Invocations of the same command within 250 ms
/// are collapsed: on macOS both the native menu item and the in-app
/// shortcut may observe one key press.
final class AppCommandDispatcher {
  AppCommandDispatcher(this._ref);

  final Ref _ref;
  final Map<AppCommandId, DateTime> _last = {};

  bool get enabled => _ref.read(appStageProvider) == AppStage.unlocked;

  /// Handles app shortcuts before an embedded widget (the terminal)
  /// consumes them. Returns true if [event] triggered a command.
  bool handleKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent || !enabled || _ref.read(shortcutCaptureProvider)) return false;
    for (final command in _ref.read(appCommandsProvider)) {
      if (command.keyboardActivator?.accepts(event, HardwareKeyboard.instance) ?? false) {
        invoke(command.id);
        return true;
      }
    }
    return false;
  }

  void invoke(AppCommandId id) {
    if (!enabled || _ref.read(shortcutCaptureProvider)) return;
    final now = DateTime.now();
    final last = _last[id];
    if (last != null && now.difference(last) < const Duration(milliseconds: 250)) return;
    _last[id] = now;

    final router = _ref.read(routerProvider);
    final context = rootNavigatorKey.currentContext;
    switch (id) {
      case AppCommandId.customizeSidebar:
        if (context != null) unawaited(showNavigationCustomization(context));
      case AppCommandId.toggleTerminalMinimalMode:
        if (router.state.matchedLocation.startsWith(AppRoutes.terminal)) {
          _ref.read(terminalMinimalModeProvider.notifier).toggle();
        }
      case AppCommandId.commandPalette:
        if (context != null) unawaited(showCommandPalette(context));
      case AppCommandId.newTerminalTab:
        if (context != null) unawaited(_newTab(context));
      case AppCommandId.closeTerminalTab:
        final location = router.state.matchedLocation;
        if (location == AppRoutes.editor || location == AppRoutes.automation) {
          if (rootNavigatorKey.currentState?.canPop() == false) {
            final target = location == AppRoutes.editor
                ? editorCloseTabRequestsProvider
                : automationCloseTabRequestsProvider;
            _ref.read(target.notifier).request();
          }
        } else if (location.startsWith(AppRoutes.terminal)) {
          unawaited(_ref.read(terminalTabsProvider.notifier).closeActive());
        }
      case AppCommandId.newHost:
        router.go(AppRoutes.newHost);
      case AppCommandId.lockVault:
        unawaited(_ref.read(vaultServiceProvider).lock());
      case AppCommandId.openSettings:
        router.go(AppRoutes.settings);
      case AppCommandId.snippets:
        _ref.read(workspaceToolsProvider.notifier).toggle(WorkspaceTool.snippets);
      case AppCommandId.cycleWorkspace:
        if (context != null && !AppPlatform.isMobile) {
          final settings = _ref.read(settingsServiceProvider);
          final local = settings.currentLocal;
          unawaited(
            runWithFeedback(context, () => settings.updateLocal(local.switchLayout(local.workspaceLayouts.next))),
          );
        }
      case AppCommandId.toggleSidebar:
        // Phones have no sidebar; narrow windows keep it compact (no toggle).
        final narrow = context != null && MediaQuery.sizeOf(context).width < GlassSizes.compactBreakpoint;
        if (context != null && !AppWindowLayout.isPhone(context) && !narrow) {
          _ref.read(sidebarCollapsedProvider.notifier).toggle();
        }
      case AppCommandId.splitTerminalRight || AppCommandId.splitTerminalDown:
        final tab = _ref.read(terminalTabsProvider).active;
        if (tab != null && router.state.matchedLocation.startsWith(AppRoutes.terminal)) {
          final axis = id == AppCommandId.splitTerminalRight ? Axis.horizontal : Axis.vertical;
          unawaited(_ref.read(terminalTabsProvider.notifier).split(tab, axis).then((_) {}, onError: (_) {}));
        }
      case AppCommandId.nextTerminalPane:
        if (router.state.matchedLocation.startsWith(AppRoutes.terminal)) {
          _ref.read(terminalTabsProvider.notifier).focusNextPane();
        }
      case AppCommandId.previousTerminalTab || AppCommandId.nextTerminalTab:
        if (router.state.matchedLocation.startsWith(AppRoutes.terminal)) {
          final tabs = _ref.read(terminalTabsProvider);
          if (tabs.tabs.isNotEmpty) {
            final step = id == AppCommandId.nextTerminalTab ? 1 : -1;
            _ref.read(terminalTabsProvider.notifier).activate((tabs.activeIndex + step) % tabs.tabs.length);
          }
        }
      default:
        final section = id.section;
        if (section == null || rootNavigatorKey.currentState?.canPop() == true) return;
        if (_ref.read(appCommandsProvider).any((command) => command.id == id)) {
          router.go(navigationBranchRoute(section));
        }
    }
  }

  Future<void> _newTab(BuildContext context) async {
    final profile = _ref.read(activeProfileProvider)?.id;
    final target = await showTerminalTargetPicker(context);
    if (target == null || !context.mounted || !enabled || profile != _ref.read(activeProfileProvider)?.id) return;
    final tab = await runWithFeedback(context, () => _ref.read(terminalTabsProvider.notifier).openTarget(target));
    if (tab != null && enabled) _ref.read(routerProvider).go(AppRoutes.terminal);
  }
}

final appCommandDispatcherProvider = Provider<AppCommandDispatcher>(AppCommandDispatcher.new);
