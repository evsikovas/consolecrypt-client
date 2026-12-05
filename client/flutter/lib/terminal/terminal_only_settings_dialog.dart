import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/settings/appearance_controls.dart';
import 'package:consolecrypt/settings/clipboard_settings.dart';
import 'package:consolecrypt/settings/settings_search.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:material_ui/material_ui.dart';

class TerminalOnlySettingsDialog extends StatefulWidget {
  const TerminalOnlySettingsDialog({super.key});

  @override
  State<TerminalOnlySettingsDialog> createState() => _TerminalOnlySettingsDialogState();
}

class _TerminalOnlySettingsDialogState extends State<TerminalOnlySettingsDialog> with SingleTickerProviderStateMixin {
  final _roots = List.generate(3, (_) => GlobalKey());
  final _pages = PageController();
  late final _tabs = TabController(length: _roots.length, vsync: this);

  @override
  void dispose() {
    _tabs.dispose();
    _pages.dispose();
    super.dispose();
  }

  void _showPage(int index) {
    _tabs.index = index;
    if (_pages.hasClients) _pages.jumpToPage(index);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final titles = [l.settingsAppearanceTitle, l.settingsSecurityTitle, l.settingsTerminalTitle];
    const controls = [
      Column(
        children: [
          ThemeAndGlassControls(),
          InterfaceAppearanceControls(showProfilePreference: false),
          TerminalBackgroundControl(),
        ],
      ),
      MultilinePasteSetting(),
      TerminalDeviceControls(showServerMetrics: false),
    ];
    return GlassDialog(
      width: 840,
      title: l.navSettings,
      titleAction: SettingsSearchField(
        areas: [for (final (i, title) in titles.indexed) (root: _roots[i], title: title)],
        onReveal: (area, _) => _showPage(area),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TabBar(
            controller: _tabs,
            onTap: _showPage,
            tabs: [for (final title in titles) Tab(text: title)],
          ),
          const SizedBox(height: GlassSpacing.s12),
          Flexible(
            child: PageView(
              controller: _pages,
              onPageChanged: (i) => _tabs.index = i,
              // These three compact pages must be searchable before any tab is opened.
              allowImplicitScrolling: true,
              scrollCacheExtent: ScrollCacheExtent.viewport((_roots.length - 1).toDouble()),
              children: [
                for (final (i, child) in controls.indexed)
                  SingleChildScrollView(key: _roots[i], primary: false, child: child),
              ],
            ),
          ),
        ],
      ),
      primaryAction: GlassButton(label: l.commonDone, onPressed: () => closeDialog<void>(context)),
    );
  }
}
