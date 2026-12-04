import 'dart:async';

import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/theme.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/settings_service.dart';
import 'package:consolecrypt/core/services/terminal_service.dart';
import 'package:consolecrypt/core/widgets/common.dart' show LabeledValue;
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/settings/appearance_controls.dart';
import 'package:consolecrypt/settings/clipboard_settings.dart';
import 'package:consolecrypt/terminal/terminal_find.dart';
import 'package:consolecrypt/terminal/terminal_minimal_mode.dart';
import 'package:consolecrypt/terminal/terminal_only_panes.dart';
import 'package:consolecrypt/terminal/terminal_pane.dart' show toggleTerminalFullscreen;
import 'package:consolecrypt/terminal/terminal_status_bar.dart';
import 'package:consolecrypt/terminal/terminal_tab_subtitle.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

class TerminalOnlyApp extends StatelessWidget {
  const TerminalOnlyApp({
    super.key,
    required this.service,
    required this.settings,
    required this.initialShell,
    this.openWindow = openTerminalOnlyWindow,
  });

  final TerminalService service;
  final SettingsService settings;
  final LocalShellProfile? initialShell;
  final Future<void> Function() openWindow;

  @override
  Widget build(BuildContext context) => ProviderScope(
    overrides: [
      terminalOnlyModeProvider.overrideWithValue(true),
      terminalServiceProvider.overrideWithValue(service),
      settingsServiceProvider.overrideWithValue(settings),
    ],
    child: Consumer(
      builder: (context, ref, _) {
        final local = ref.watch(localSettingsProvider).value ?? settings.currentLocal;
        final contrast = ref.watch(osIncreaseContrastProvider);
        return MaterialApp(
          title: 'ConsoleCrypt',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light(preferences: local, highContrast: contrast),
          darkTheme: AppTheme.dark(preferences: local, highContrast: contrast),
          highContrastTheme: AppTheme.light(preferences: local, highContrast: true),
          highContrastDarkTheme: AppTheme.dark(preferences: local, highContrast: true),
          themeMode: AppTheme.mode(local.themeMode),
          supportedLocales: AppLocalizations.supportedLocales,
          // material_ui widgets look up their own Material and Cupertino delegates.
          localizationsDelegates: const [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
          localeListResolutionCallback: resolveSystemLocale,
          builder: (_, child) => GlassAppScope(unifiedTitlebar: AppPlatform.isMacOS, child: child!),
          home: _TerminalOnlyScreen(initialShell: initialShell, openWindow: openWindow),
        );
      },
    ),
  );
}

enum _TerminalOption { top, left, settings }

class _TerminalOnlyScreen extends ConsumerStatefulWidget {
  const _TerminalOnlyScreen({required this.initialShell, required this.openWindow});

  final LocalShellProfile? initialShell;
  final Future<void> Function() openWindow;

  @override
  ConsumerState<_TerminalOnlyScreen> createState() => _TerminalOnlyScreenState();
}

class _TerminalOnlyScreenState extends ConsumerState<_TerminalOnlyScreen> {
  bool _opening = false;
  bool _paletteOpen = false;
  String? _error;
  final _encodingAnchor = GlobalKey();
  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_shortcut);
    ref.listenManual(
      localSettingsProvider.select(
        (s) =>
            s.value?.terminalWindowTransparency ??
            ref.read(settingsServiceProvider).currentLocal.terminalWindowTransparency,
      ),
      (previous, next) {
        if (next != (previous ?? 0)) {
          unawaited(_applyTransparency(next));
        }
      },
      fireImmediately: true,
    );
    if (widget.initialShell case final profile?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_openShell(profile));
      });
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_shortcut);
    super.dispose();
  }

  Future<void> _applyTransparency(int percent) async {
    try {
      await const MethodChannel('consolecrypt/window').invokeMethod<void>('setTerminalWindowTransparency', percent);
    } on PlatformException {
      if (mounted) showSnack(context, context.l10n.terminalWindowTransparencyError, error: true);
    }
  }

  Future<void> _openShell(LocalShellProfile profile) => _open(() async {
    await ref.read(terminalTabsProvider.notifier).openTarget(LocalTerminalTarget(profile));
  });

  Future<void> _open(Future<void> Function() action) async {
    if (_opening) return;
    setState(() {
      _opening = true;
      _error = null;
    });
    try {
      await action();
    } on Object {
      if (mounted) setState(() => _error = context.l10n.terminalOnlyShellError);
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _palette() async {
    if (_paletteOpen) return;
    _paletteOpen = true;
    final l = context.l10n;
    final tabs = ref.read(terminalTabsProvider);
    final active = tabs.active;
    final canSplit = active != null && !_opening && tabs.activeTab!.allPanes.length < TerminalTabsController.maxPanes;
    final route = DialogRoute<VoidCallback>(
      context: context,
      builder: (_) => _ShellPalette(
        loadProfiles: ref.read(terminalServiceProvider).localProfiles,
        openShell: _openShell,
        commands: [
          _PaletteEntry('new-window', l.terminalOnlyNewWindow, Icons.open_in_new_rounded, _newWindow),
          if (canSplit) ...[
            _PaletteEntry(
              'split-right',
              l.terminalSplitRight,
              Icons.vertical_split_outlined,
              () => _split(Axis.horizontal),
              shortcut: AppPlatform.shortcutLabel(LogicalKeyboardKey.bracketLeft),
            ),
            _PaletteEntry(
              'split-left',
              l.terminalSplitLeft,
              Icons.vertical_split_outlined,
              () => _split(Axis.horizontal, before: true),
              shortcut: AppPlatform.shortcutLabel(LogicalKeyboardKey.bracketRight),
            ),
            _PaletteEntry(
              'split-down',
              l.terminalSplitDown,
              Icons.horizontal_split_outlined,
              () => _split(Axis.vertical),
            ),
          ],
          if (active != null) ...[
            _PaletteEntry(
              'find',
              l.terminalFindText,
              Icons.search_rounded,
              () => ref.read(terminalTabsProvider.notifier).showFind(active, true),
            ),
            _PaletteEntry('encoding', l.dbCsvEncoding, Icons.translate_rounded, () {
              final anchor = _encodingAnchor.currentContext;
              if (anchor != null) unawaited(showTerminalEncodingMenu(anchor, ref, active));
            }),
          ],
          _PaletteEntry('settings', l.navSettings, Icons.settings_outlined, _settings),
        ],
      ),
    );
    try {
      final action = await Navigator.of(context).push(route);
      await route.completed;
      if (mounted) action?.call();
    } finally {
      _paletteOpen = false;
    }
  }

  Future<void> _split(Axis axis, {bool before = false}) async {
    final active = ref.read(terminalTabsProvider).active;
    if (active == null) return;
    await _open(() async {
      await ref.read(terminalTabsProvider.notifier).split(active, axis, before: before);
    });
  }

  Future<void> _newWindow() async {
    try {
      await widget.openWindow();
    } on Object {
      if (mounted) showSnack(context, context.l10n.terminalOnlyWindowError, error: true);
    }
  }

  KeyEventResult _shortcut(KeyEvent event) {
    final keys = HardwareKeyboard.instance;
    final primary = AppPlatform.usesMeta
        ? keys.isMetaPressed && !keys.isControlPressed
        : keys.isControlPressed && !keys.isMetaPressed;
    if (ModalRoute.of(context)?.isCurrent != true || event is KeyUpEvent || !primary || keys.isAltPressed) {
      return KeyEventResult.ignored;
    }

    final physical = event.physicalKey;
    final logical = event.logicalKey;
    if (!keys.isShiftPressed && (logical == LogicalKeyboardKey.enter || logical == LogicalKeyboardKey.numpadEnter)) {
      if (event is KeyDownEvent) unawaited(toggleTerminalFullscreen());
      return KeyEventResult.handled;
    }
    if (!keys.isShiftPressed) {
      final splitRight = logical == LogicalKeyboardKey.bracketLeft || physical == PhysicalKeyboardKey.bracketLeft;
      final splitLeft = logical == LogicalKeyboardKey.bracketRight || physical == PhysicalKeyboardKey.bracketRight;
      if (splitRight || splitLeft) {
        if (event is KeyDownEvent) unawaited(_split(Axis.horizontal, before: splitLeft));
        return KeyEventResult.handled;
      }
      if (logical == LogicalKeyboardKey.keyW || physical == PhysicalKeyboardKey.keyW) {
        final tabs = ref.read(terminalTabsProvider);
        if (tabs.activeTab?.panes.isNotEmpty == true || tabs.tabs.length > 1) {
          if (event is KeyDownEvent) unawaited(ref.read(terminalTabsProvider.notifier).close(tabs.active!));
          return KeyEventResult.handled;
        }
        // In a lone Windows/Linux shell Ctrl+W retains its word-erase binding.
        return AppPlatform.usesMeta ? KeyEventResult.handled : KeyEventResult.ignored;
      }
    }
    final newWindow =
        keys.isShiftPressed && (physical == PhysicalKeyboardKey.keyN || logical == LogicalKeyboardKey.keyN);
    final palette =
        !keys.isShiftPressed &&
        (const [PhysicalKeyboardKey.keyK, PhysicalKeyboardKey.keyT, PhysicalKeyboardKey.keyN].contains(physical) ||
            const [LogicalKeyboardKey.keyK, LogicalKeyboardKey.keyT, LogicalKeyboardKey.keyN].contains(logical));
    if (newWindow || palette) {
      if (event is KeyDownEvent) unawaited(newWindow ? _newWindow() : _palette());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _settings() => showAppDialog<void>(
    context,
    builder: (context) {
      final l = context.l10n;
      return GlassDialog(
        width: 840,
        title: l.navSettings,
        content: DefaultTabController(
          length: 3,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TabBar(
                tabs: [
                  Tab(text: l.settingsAppearanceTitle),
                  Tab(text: l.settingsSecurityTitle),
                  Tab(text: l.settingsTerminalTitle),
                ],
              ),
              const SizedBox(height: GlassSpacing.s12),
              const Flexible(
                child: TabBarView(
                  children: [
                    SingleChildScrollView(
                      child: Column(
                        children: [
                          ThemeAndGlassControls(),
                          InterfaceAppearanceControls(showProfilePreference: false),
                          _WindowTransparencyControl(),
                        ],
                      ),
                    ),
                    SingleChildScrollView(child: MultilinePasteSetting()),
                    SingleChildScrollView(child: TerminalDeviceControls(showServerMetrics: false)),
                  ],
                ),
              ),
            ],
          ),
        ),
        primaryAction: GlassButton(label: l.commonDone, onPressed: () => closeDialog<void>(context)),
      );
    },
  );

  Widget _toolbar(TerminalTabPlacement placement, TerminalTab? active) {
    final l = context.l10n;
    final host = active?.owner ?? active;
    final full = host != null && host.allPanes.length >= TerminalTabsController.maxPanes;
    Widget splitButton(Axis axis, String label) => IconButton(
      key: ValueKey('terminal-only-split-${axis.name}'),
      constraints: const BoxConstraints.tightFor(width: GlassSizes.tab, height: GlassSizes.tab),
      padding: EdgeInsets.zero,
      icon: Builder(
        builder: (context) {
          final ink = IconTheme.of(context).color ?? Theme.of(context).colorScheme.onSurface;
          return Container(
            width: 16,
            height: 12,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              border: Border.all(color: ink, width: 1.4),
              borderRadius: BorderRadius.circular(2),
            ),
            child: SizedBox(
              width: axis == Axis.horizontal ? 1.4 : double.infinity,
              height: axis == Axis.vertical ? 1.4 : double.infinity,
              child: ColoredBox(color: ink),
            ),
          );
        },
      ),
      tooltip: full ? '$label · ${l.terminalSplitFull(TerminalTabsController.maxPanes)}' : label,
      onPressed: active == null || full || _opening ? null : () => _split(axis),
    );
    return GlassToolbarGroup(
      key: const ValueKey('terminal-only-toolbar'),
      children: [
        if (active != null) ...[
          TerminalFindButton(tab: active),
          TerminalEncodingButton(key: _encodingAnchor, tab: active),
        ],
        splitButton(Axis.horizontal, l.terminalSplitRight),
        splitButton(Axis.vertical, l.terminalSplitDown),
        GlassIconButton(
          key: const ValueKey('glass-tab-add'),
          icon: Icons.add_rounded,
          tooltip: GlassStrings.of(context).newTab,
          size: GlassSizes.tab,
          iconSize: GlassSizes.iconRow,
          onPressed: () => unawaited(_palette()),
        ),
        GlassMenuButton<_TerminalOption>(
          entries: [
            GlassMenuItem(
              key: const ValueKey('terminal-only-tabs-top'),
              value: _TerminalOption.top,
              checked: placement == TerminalTabPlacement.top,
              label: l.terminalMinimalTabsTop,
            ),
            GlassMenuItem(
              key: const ValueKey('terminal-only-tabs-left'),
              value: _TerminalOption.left,
              checked: placement == TerminalTabPlacement.left,
              label: l.terminalMinimalTabsLeft,
            ),
            const GlassMenuDivider(),
            GlassMenuItem(
              key: const ValueKey('terminal-only-settings'),
              value: _TerminalOption.settings,
              label: l.navSettings,
              icon: Icons.settings_outlined,
            ),
          ],
          onSelected: (value) {
            if (!mounted) return;
            if (value == _TerminalOption.settings) {
              unawaited(_settings());
              return;
            }
            final settings = ref.read(settingsServiceProvider);
            unawaited(
              settings.updateLocal(
                settings.currentLocal.copyWith(
                  terminalTabPlacement: value == _TerminalOption.top
                      ? TerminalTabPlacement.top
                      : TerminalTabPlacement.left,
                ),
              ),
            );
          },
          builder: (_, open) => GlassIconButton(
            key: const ValueKey('terminal-only-tab-placement'),
            icon: Icons.tune_rounded,
            tooltip: l.terminalMinimalOptions,
            style: GlassIconButtonStyle.plain,
            size: GlassSizes.tab,
            iconSize: GlassSizes.iconRow,
            onPressed: open,
          ),
        ),
        GlassIconButton(
          key: const ValueKey('terminal-only-palette'),
          icon: Icons.keyboard_command_key_rounded,
          tooltip: '${l.terminalOnlyPalette} (${AppPlatform.shortcutLabel(LogicalKeyboardKey.keyK)})',
          style: GlassIconButtonStyle.plain,
          size: GlassSizes.tab,
          iconSize: GlassSizes.iconRow,
          onPressed: () => unawaited(_palette()),
        ),
      ],
    );
  }

  Future<void> _tabMenu(TerminalTab tab, Offset anchor, TerminalTabsController controller) async {
    final close = await showGlassMenu<bool>(
      context: context,
      anchor: anchor & Size.zero,
      entries: [GlassMenuItem(value: true, label: GlassStrings.of(context).closeTab, icon: Icons.close_rounded)],
    );
    if (mounted && close == true) await controller.closeTab(tab);
  }

  @override
  Widget build(BuildContext context) {
    final tabs = ref.watch(terminalTabsProvider);
    final controller = ref.read(terminalTabsProvider.notifier);
    final active = tabs.active;
    final l = context.l10n;
    final settings = ref.watch(settingsServiceProvider);
    final local = ref.watch(localSettingsProvider).value ?? settings.currentLocal;
    final left = local.terminalTabPlacement == TerminalTabPlacement.left;
    final toolbar = _toolbar(local.terminalTabPlacement, active);
    final chrome = GlassScope.of(context);
    final terminalColors = AppTheme.terminalTheme(
      Theme.of(context).brightness,
      scheme: local.terminalColorScheme,
      custom: local.customTerminalColors,
      backgroundTint: local.uiBackgroundColor,
    );
    final background = terminalColors.background;
    final items = [
      for (final tab in tabs.tabs)
        GlassTab(
          key: ValueKey(tab.sessionId),
          title: tab.displayTitle,
          subtitle: terminalTabSubtitle(context, tab, local.terminalTabSubtitle),
          state: switch (tab.state) {
            SessionConnectionState.connected => GlassTabState.connected,
            SessionConnectionState.disconnected => GlassTabState.disconnected,
            _ => GlassTabState.reconnecting,
          },
        ),
    ];
    final selected = items.isEmpty ? null : tabs.activeIndex.clamp(0, items.length - 1);
    void newTab() => unawaited(_palette());
    void closeTab(int i) => unawaited(controller.closeTab(tabs.tabs[i]));
    void menu(int i, Offset anchor) => unawaited(_tabMenu(tabs.tabs[i], anchor, controller));
    final headerContent = left
        ? Align(
            alignment: AlignmentDirectional.centerStart,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: GlassSpacing.s8),
              child: Text(
                active?.displayTitle ?? '',
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: terminalColors.foreground),
              ),
            ),
          )
        : GlassTabStrip(
            key: const ValueKey('terminal-only-tab-strip'),
            tabs: items,
            activeIndex: selected,
            onSelect: controller.activate,
            onClose: items.length > 1 ? closeTab : null,
            onContextMenu: menu,
            onReorder: controller.moveTab,
          );
    final screen = Scaffold(
      backgroundColor: background,
      body: GlassBlurSuppressor(
        budget: chrome.budget,
        child: FocusScope(
          autofocus: true,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(GlassSpacing.s4, 0, GlassSpacing.s4, GlassSpacing.s4),
            child: LayoutBuilder(
              builder: (context, bounds) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (chrome.unifiedTitlebar)
                    GlassToolbar(
                      leadingInset: chrome.trafficLightsLeading,
                      leadingMaxWidth: 0,
                      center: headerContent,
                      trailing: [toolbar],
                    )
                  else
                    SizedBox(
                      height: GlassSizes.tabTrack,
                      child: Row(
                        children: [
                          Expanded(child: headerContent),
                          const SizedBox(width: GlassSpacing.s6),
                          toolbar,
                        ],
                      ),
                    ),
                  const SizedBox(height: GlassSpacing.s4),
                  Expanded(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (left)
                          GlassTabColumn(
                            key: const ValueKey('terminal-only-tab-column'),
                            tabs: items,
                            groups: local.terminalTabGrouped
                                ? [for (final _ in items) (id: 'local', label: l.terminalLocalComputer)]
                                : null,
                            activeIndex: selected,
                            width: local.terminalTabColumnWidth,
                            maxWidth: (bounds.maxWidth - 360 - GlassTabColumn.handleWidth).clamp(
                              0.0,
                              GlassTabColumn.defaultMaxWidth,
                            ),
                            collapsed: local.terminalTabColumnCollapsed,
                            onSelect: controller.activate,
                            onClose: items.length > 1 ? closeTab : null,
                            onContextMenu: menu,
                            onReorder: controller.moveTab,
                            onResize: (width) =>
                                settings.updateLocal(settings.currentLocal.copyWith(terminalTabColumnWidth: width)),
                            onCollapsedChanged: (value) =>
                                settings.updateLocal(settings.currentLocal.copyWith(terminalTabColumnCollapsed: value)),
                          ),
                        Expanded(
                          key: const ValueKey('terminal-only-viewport'),
                          child: Padding(
                            padding: const EdgeInsets.all(GlassSpacing.s4),
                            child: ContentSurface(
                              kind: ContentSurfaceKind.solid,
                              color: background,
                              padding: const EdgeInsets.all(GlassSpacing.s8),
                              child: Column(
                                children: [
                                  if (_opening) const LinearProgressIndicator(),
                                  if (_error != null) Padding(padding: const EdgeInsets.all(8), child: Text(_error!)),
                                  Expanded(
                                    child: active == null
                                        ? Center(
                                            child: GlassButton(label: l.paletteNewLocalTerminal, onPressed: newTab),
                                          )
                                        : TerminalOnlyPanes(
                                            host: tabs.activeTab!,
                                            controller: controller,
                                            foreground: terminalColors.foreground,
                                          ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (!AppPlatform.isMacOS) return screen;
    return PlatformMenuBar(
      menus: [
        const PlatformMenu(
          label: 'ConsoleCrypt',
          menus: [
            PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hide),
            PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.quit),
          ],
        ),
        PlatformMenu(
          label: l.menuFile,
          menus: [
            PlatformMenuItem(
              label: l.terminalOnlyNewWindow,
              shortcut: AppPlatform.primary(LogicalKeyboardKey.keyN, shift: true),
              onSelected: () => unawaited(_newWindow()),
            ),
            PlatformMenuItem(
              label: l.commandNewTabPickerTitle,
              shortcut: AppPlatform.primary(LogicalKeyboardKey.keyT),
              onSelected: () => unawaited(_palette()),
            ),
          ],
        ),
        PlatformMenu(
          label: l.menuView,
          menus: [
            PlatformMenuItem(
              label: l.terminalOnlyPalette,
              shortcut: AppPlatform.primary(LogicalKeyboardKey.keyK),
              onSelected: () => unawaited(_palette()),
            ),
          ],
        ),
      ],
      child: screen,
    );
  }
}

class _WindowTransparencyControl extends ConsumerWidget {
  const _WindowTransparencyControl();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsServiceProvider);
    final percent = (ref.watch(localSettingsProvider).value ?? settings.currentLocal).terminalWindowTransparency;
    return LabeledValue(
      label: context.l10n.terminalWindowTransparency,
      value: Row(
        children: [
          Expanded(
            child: Slider(
              key: const ValueKey('terminal-window-transparency'),
              value: percent.toDouble(),
              max: LocalSettings.maxTerminalWindowTransparency.toDouble(),
              divisions: LocalSettings.maxTerminalWindowTransparency,
              label: '$percent%',
              onChanged: (value) => runWithFeedback(
                context,
                () => settings.updateLocal(settings.currentLocal.copyWith(terminalWindowTransparency: value.round())),
              ),
            ),
          ),
          SizedBox(width: 48, child: Text('$percent%', textAlign: TextAlign.end)),
        ],
      ),
    );
  }
}

class _PaletteEntry {
  const _PaletteEntry(this.id, this.label, this.icon, this.run, {this.shortcut, this.keywords = ''});
  final String id, label, keywords;
  final IconData icon;
  final String? shortcut;
  final VoidCallback run;
}

class _ShellPalette extends StatefulWidget {
  const _ShellPalette({required this.loadProfiles, required this.openShell, required this.commands});

  final Future<LocalShellProfiles> Function() loadProfiles;
  final ValueChanged<LocalShellProfile> openShell;
  final List<_PaletteEntry> commands;

  @override
  State<_ShellPalette> createState() => _ShellPaletteState();
}

class _ShellPaletteState extends State<_ShellPalette> {
  late final Future<LocalShellProfiles> _profiles = widget.loadProfiles();
  final _scroll = ScrollController();
  final _search = TextEditingController();
  String _query = '';
  int _selected = 0;
  List<_PaletteEntry> _entries = const [];
  List<_PaletteEntry> _matches = const [];
  void _filter() {
    _matches = _entries.where((entry) => '${entry.label} ${entry.keywords}'.toLowerCase().contains(_query)).toList();
  }

  double _rowHeight = 36;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_navigate);
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_navigate);
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _choose(int index) {
    if (index >= 0 && index < _matches.length && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context, _matches[index].run);
    }
  }

  KeyEventResult _navigate(KeyEvent event) {
    if (event is KeyUpEvent ||
        ModalRoute.of(context)?.isCurrent != true ||
        !_search.value.composing.isCollapsed ||
        _matches.isEmpty) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      if (event is KeyDownEvent) _choose(_selected);
      return KeyEventResult.handled;
    }
    if (key != LogicalKeyboardKey.arrowDown && key != LogicalKeyboardKey.arrowUp) return KeyEventResult.ignored;
    setState(() => _selected = (_selected + (key == LogicalKeyboardKey.arrowDown ? 1 : -1)) % _matches.length);
    if (_scroll.hasClients) {
      final start = _selected * _rowHeight;
      final end = start + _rowHeight - _scroll.position.viewportDimension;
      if (start < _scroll.offset) {
        _scroll.jumpTo(start);
      } else if (end > _scroll.offset) {
        _scroll.jumpTo(end.clamp(0, _scroll.position.maxScrollExtent));
      }
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    _rowHeight = 20 + MediaQuery.textScalerOf(context).scale(16);
    return Dialog(
      backgroundColor: Theme.of(context).colorScheme.surface,
      child: SizedBox(
        width: 440,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .72),
          child: FutureBuilder<LocalShellProfiles>(
            future: _profiles,
            builder: (context, snapshot) {
              _entries = [
                for (final p in snapshot.data?.profiles ?? const <LocalShellProfile>[])
                  _PaletteEntry(
                    'shell-${p.id}',
                    p.label,
                    Icons.terminal_rounded,
                    () => widget.openShell(p),
                    keywords: '${p.id} ${p.shell}',
                  ),
                ...widget.commands,
              ];
              _filter();
              return Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(l.terminalOnlyPalette, style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 12),
                    TextField(
                      key: const ValueKey('terminal-only-search'),
                      controller: _search,
                      autofocus: true,
                      decoration: InputDecoration(
                        prefixIcon: const Icon(Icons.search_rounded),
                        hintText: l.commonSearch,
                      ),
                      onChanged: (value) {
                        setState(() {
                          _query = value.trim().toLowerCase();
                          _selected = 0;
                          _filter();
                        });
                        if (_scroll.hasClients) _scroll.jumpTo(0);
                      },
                      onSubmitted: (_) => _choose(_selected),
                    ),
                    const SizedBox(height: 6),
                    if (snapshot.connectionState == ConnectionState.waiting) const LinearProgressIndicator(),
                    if (snapshot.hasError) Text(l.terminalOnlyShellError),
                    if (_matches.isEmpty) Text(l.terminalLocalShellNoMatch),
                    Flexible(
                      child: ListView.builder(
                        controller: _scroll,
                        shrinkWrap: true,
                        itemExtent: _rowHeight,
                        itemCount: _matches.length,
                        itemBuilder: (_, i) {
                          final entry = _matches[i];
                          return ListTile(
                            key: ValueKey('terminal-only-${entry.id}'),
                            dense: true,
                            selected: i == _selected,
                            selectedTileColor: GlassTokens.of(context).surfaces.fillHover,
                            leading: Icon(entry.icon, size: 18),
                            title: Text(entry.label, maxLines: 1, overflow: TextOverflow.ellipsis),
                            trailing: entry.shortcut == null ? null : Text(entry.shortcut!),
                            onTap: () => _choose(i),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
