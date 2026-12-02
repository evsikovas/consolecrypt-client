import 'dart:async';

import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/navigation_folder_icons.dart';
import 'package:consolecrypt/app/navigation_registry.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/ids.dart';
import 'package:consolecrypt/core/models/navigation.dart';
import 'package:consolecrypt/core/models/sync.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/core/widgets/nerd_symbols.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

part 'navigation_group_editor.dart';

final navigationPreferencesProvider = Provider<NavigationPreferences?>((ref) {
  final profile = ref.watch(activeProfileProvider);
  if (profile == null || ref.watch(appStageProvider) != AppStage.unlocked) return null;
  final id = profile.id.value;
  final legacy = ref.watch(localSettingsProvider).value?.navigationByProfile[id];
  final vault = ref.watch(vaultSettingsProvider).value;
  if (vault?.navigationProfile != id) return legacy;
  final layout = vault!.navigationLayout;
  if (legacy != null && (layout == null || layout.supported)) {
    final sync = profile.isSynced ? ref.watch(syncStatusProvider).value : null;
    // Let a joining device pull existing folders before importing its old local layout.
    if (layout != null || profile.isLocal || (sync?.state == SyncState.idle && sync?.lastSyncAt != null)) {
      ref.read(navigationPreferencesControllerProvider).migrate(id);
    }
  }
  return layout ?? legacy;
});

final navigationPreferencesControllerProvider = Provider(NavigationPreferencesController.new);

final class NavigationPreferencesController {
  NavigationPreferencesController(this.ref);
  final Ref ref;
  Future<void> _pending = Future<void>.value();
  final _migrating = <String>{};

  bool _active(String id) =>
      ref.mounted && ref.read(appStageProvider) == AppStage.unlocked && ref.read(activeProfileProvider)?.id.value == id;

  Future<void> _enqueue(Future<void> Function() work) {
    final result = _pending.then((_) => work());
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  void migrate(String id) {
    if (!_migrating.add(id)) return;
    _enqueue(() async {
      if (!_active(id)) return;
      final settings = ref.read(settingsServiceProvider);
      final legacy = settings.currentLocal.navigationByProfile[id];
      final vault = settings.currentVault;
      if (!_active(id) || legacy == null || vault == null || vault.navigationProfile != id) return;
      if (vault.navigationLayout == null) {
        if (!legacy.supported) return;
        await settings.updateVault(vault.copyWith(navigationLayout: legacy));
      }
      if (!_active(id)) return;
      final local = settings.currentLocal;
      if (identical(local.navigationByProfile[id], legacy)) {
        final remaining = {...local.navigationByProfile}..remove(id);
        await settings.updateLocal(local.copyWith(navigationByProfile: remaining));
      }
    }).whenComplete(() => _migrating.remove(id)).ignore();
  }

  Future<void> _change(String profileId, NavigationPreferences Function(NavigationPreferences) edit) =>
      _enqueue(() async {
        if (!_active(profileId)) return;
        final settings = ref.read(settingsServiceProvider);
        final vault = settings.currentVault;
        if (!_active(profileId) || vault == null || vault.navigationProfile != profileId) return;
        final current = settings.currentLocal;
        final prefs =
            vault.navigationLayout ??
            current.navigationByProfile[profileId] ??
            NavigationPreferences(
              visibility: {for (final section in navigationSections) section.id: section.defaultPinned},
            );
        if (!prefs.supported) return;
        final next = edit(prefs);
        if (identical(prefs, next)) return;
        await settings.updateVault(vault.copyWith(navigationLayout: next));
      });

  Iterable<String> get _sectionIds => navigationSections.map((item) => item.id);
  Set<String> get _availableIds => ref.read(availableNavigationSectionsProvider).map((item) => item.id).toSet();

  Future<void> setVisible(String profileId, String id, bool visible) =>
      _change(profileId, (prefs) => _sectionIds.contains(id) ? prefs.withVisibility(id, visible) : prefs);

  Future<void> restore(String profileId) => _change(
    profileId,
    (prefs) => NavigationPreferences(
      visibility: {...prefs.visibility, for (final item in navigationSections) item.id: item.defaultPinned},
    ),
  );

  Future<void> reorder(String profileId, List<String> arranged) => _change(profileId, (prefs) {
    if (!arranged.every(_availableIds.contains)) return prefs;
    return prefs.reorder(arranged, _sectionIds);
  });

  Future<void> createGroup(String profileId, String name, String icon) =>
      _change(profileId, (prefs) => prefs.addGroup(NavigationGroup(id: generateUuidV4(), name: name, icon: icon)));

  Future<void> updateGroup(String profileId, String groupId, String name, String icon) =>
      _change(profileId, (prefs) => prefs.updateGroup(groupId, name: name, icon: icon));

  Future<void> deleteGroup(String profileId, String groupId) =>
      _change(profileId, (prefs) => prefs.removeGroup(groupId));

  Future<void> moveToGroup(String profileId, String sectionId, String? groupId, {String? beforeId}) =>
      _change(profileId, (prefs) {
        final available = _availableIds;
        if (!available.contains(sectionId) || (beforeId != null && !available.contains(beforeId))) return prefs;
        return prefs.moveToGroup(sectionId, groupId, _sectionIds, beforeId: beforeId);
      });

  Future<void> reorderGroups(String profileId, List<String> groupIds) =>
      _change(profileId, (prefs) => prefs.reorderGroups(groupIds));

  Future<void> setGroupCollapsed(String profileId, String groupId, bool collapsed) =>
      _change(profileId, (prefs) => prefs.updateGroup(groupId, collapsed: collapsed));
}

/// Only wraps the navigation list, preserving profile/footer context actions.
class NavigationContextArea extends StatelessWidget {
  const NavigationContextArea({required this.child, super.key});
  final Widget child;

  Future<void> _menu(BuildContext context, Offset position) async {
    final selected = await showGlassMenu<bool>(
      context: context,
      anchor: Rect.fromLTWH(position.dx, position.dy, 1, 1),
      entries: [GlassMenuItem(value: true, label: context.l10n.navigationCustomize, icon: Icons.tune_rounded)],
    );
    if (selected == true && context.mounted) await showNavigationCustomization(context);
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (event) {
      if (!AppPlatform.isMobile &&
          AppPlatform.usesMeta &&
          event.buttons == kPrimaryButton &&
          HardwareKeyboard.instance.isControlPressed) {
        // macOS Control-click is secondary activation. Cancel the underlying
        // primary gesture so a section is not opened while its menu appears.
        GestureBinding.instance.cancelPointer(event.pointer);
        unawaited(_menu(context, event.position));
      }
    },
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onSecondaryTapDown: AppWindowLayout.isPhone(context)
          ? null
          : (details) => unawaited(_menu(context, details.globalPosition)),
      child: child,
    ),
  );
}

Future<void> showNavigationCustomization(BuildContext context) async {
  final ref = ProviderScope.containerOf(context, listen: false);
  final profile = ref.read(activeProfileProvider)?.id.value;
  if (profile == null || ref.read(appStageProvider) != AppStage.unlocked) return;
  await showGlassDialog<void>(context, builder: (_) => _NavigationCustomization(profileId: profile));
}

enum _NavigationAction { customize }

Future<void> showAllNavigationSections(BuildContext context, {required ValueChanged<ShellBranch> onSelect}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final profile = container.read(activeProfileProvider);
  if (profile == null || container.read(appStageProvider) != AppStage.unlocked) return;
  final result = await showGlassDialog<Object>(
    context,
    builder: (context) => Consumer(
      builder: (context, ref, _) {
        _closeOnProfileChange(context, ref, profile.id.value);
        final l = context.l10n;
        return GlassDialog(
          key: const ValueKey('all-navigation-sections'),
          title: l.navigationAllSections,
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final item in ref.watch(availableNavigationSectionsProvider))
                  if (!item.syncedOnly || profile.isSynced)
                    ListTile(
                      key: ValueKey('all-nav-${item.id}'),
                      leading: navigationSectionIcon(item),
                      title: Text(shellBranchLabel(item.branch, l)),
                      onTap: () => Navigator.of(context).pop(item.branch),
                    ),
              ],
            ),
          ),
          primaryAction: GlassButton(
            label: l.navigationCustomize,
            icon: Icons.tune_rounded,
            onPressed: () => Navigator.of(context).pop(_NavigationAction.customize),
          ),
        );
      },
    ),
  );
  if (!context.mounted ||
      container.read(appStageProvider) != AppStage.unlocked ||
      container.read(activeProfileProvider)?.id != profile.id) {
    return;
  }
  if (result is ShellBranch) onSelect(result);
  if (result == _NavigationAction.customize) await showNavigationCustomization(context);
}

void _closeOnProfileChange(BuildContext context, WidgetRef ref, String profileId) {
  void close() {
    if (context.mounted && ModalRoute.of(context)?.isCurrent == true) Navigator.of(context).pop();
  }

  ref.listen(activeProfileProvider, (_, next) {
    if (next?.id.value != profileId) close();
  });
  ref.listen(appStageProvider, (_, next) {
    if (next != AppStage.unlocked) close();
  });
}
