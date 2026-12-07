import 'dart:io';

import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/action_list_row.dart';
import 'package:consolecrypt/core/widgets/common.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/settings/cli_installer.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

/// Settings → Command line: installs the bundled `consolecrypt-cli` (desktop).
class CliSettingsSection extends ConsumerStatefulWidget {
  const CliSettingsSection({super.key});

  @override
  ConsumerState<CliSettingsSection> createState() => _CliSettingsSectionState();
}

class _CliSettingsSectionState extends ConsumerState<CliSettingsSection> {
  bool _busy = false;

  String _skillStatus(AppLocalizations l, SkillInstallation status) {
    final installed = status.installedVersion == null
        ? l.cliSkillsReady
        : l.cliInstalledVersion(status.installedVersion!);
    return switch (status.state) {
      SkillInstallState.missing => l.cliSkillMissing,
      SkillInstallState.current => installed,
      SkillInstallState.outdated => [
        installed,
        if (status.bundledVersion != null) l.cliBundledVersion(status.bundledVersion!),
      ].join(' · '),
      SkillInstallState.legacy => l.cliSkillLegacy,
      SkillInstallState.modified => l.cliSkillsModified,
      SkillInstallState.failed => l.cliSkillCheckFailed,
    };
  }

  String _skillAction(AppLocalizations l, SkillInstallState? state) => switch (state) {
    SkillInstallState.current => l.cliReinstallAction,
    SkillInstallState.outdated || SkillInstallState.legacy => l.cliUpdateAction,
    _ => l.cliSkillsInstall,
  };

  Future<void> _skills() async {
    final l = context.l10n;
    setState(() => _busy = true);
    final installer = ref.read(cliInstallerProvider);
    final states = Map.fromEntries(
      await Future.wait(
        SkillClient.values.map((client) async => MapEntry(client, await installer.skillStatus(client))),
      ),
    );
    if (!mounted) return;
    setState(() => _busy = false);
    SkillClient? selected;
    final client = await showAppDialog<SkillClient>(
      context,
      builder: (dialog) => StatefulBuilder(
        builder: (dialog, select) => GlassDialog(
          title: l.cliSkillManager,
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final client in SkillClient.values)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      children: [
                        Expanded(
                          child: ActionListRow(
                            key: ValueKey('skill-choice-${client.name}'),
                            title: client.label,
                            subtitle: _skillStatus(l, states[client]!),
                            selected: selected == client,
                            onPressed: () => select(() => selected = client),
                          ),
                        ),
                        const SizedBox(width: GlassSpacing.s8),
                        GlassIconButton(
                          style: GlassIconButtonStyle.plain,
                          tooltip: '${l.cliSkillsGuide} · ${client.label}',
                          icon: Icons.open_in_new_rounded,
                          onPressed: () async {
                            try {
                              if (await launchUrl(Uri.parse(client.guide), mode: LaunchMode.externalApplication)) {
                                return;
                              }
                            } on Exception {
                              /* The system has no browser handler. */
                            }
                            if (dialog.mounted) showSnack(dialog, l.aboutOpenLinkError, error: true);
                          },
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          secondaryActions: [GlassButton(label: l.commonCancel, onPressed: () => closeDialog<SkillClient>(dialog))],
          primaryAction: GlassButton.prominent(
            key: const ValueKey('skill-install-confirm'),
            label: _skillAction(l, states[selected]?.state),
            onPressed: switch (states[selected]?.state) {
              null || SkillInstallState.modified || SkillInstallState.failed => null,
              _ => () => closeDialog(dialog, selected),
            },
          ),
        ),
      ),
    );
    if (!mounted || client == null) return;
    setState(() => _busy = true);
    try {
      final status = await installer.installSkill(
        client,
        reinstall: states[client]?.state == SkillInstallState.current,
      );
      if (!mounted) return;
      final results = [
        'cc-cli · ${_skillStatus(l, status)}',
        if (status.preservedLegacy.isNotEmpty) l.cliSkillLegacyKept(status.preservedLegacy.join(', ')),
      ].join('\n');
      showSnack(context, results, title: client.label, error: status.state == SkillInstallState.failed);
    } on CliInstallException {
      if (mounted) showSnack(context, l.cliFailed, error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _change(Future<void> Function(CliInstaller) change, String success) async {
    if (_busy) return;
    final l = context.l10n;
    final installer = ref.read(cliInstallerProvider);
    setState(() => _busy = true);
    try {
      await change(installer);
      if (mounted) showSnack(context, success);
    } on CliInstallException catch (e) {
      if (!mounted || e.code == 'cancelled') return;
      showSnack(context, e.code == 'conflict' ? l.cliConflict(e.detail ?? cliCommand) : l.cliFailed, error: true);
    } finally {
      if (mounted) {
        ref.invalidate(cliCommandStateProvider);
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (AppPlatform.isMobile) return const SizedBox.shrink();
    final l = context.l10n;
    final response = ref.watch(cliCommandStateProvider);
    final state = response.value;
    final bundled = state?.bundled != null;
    final installed = state?.installed ?? false;
    final repair = installed && !state!.onPath && state.canRepairPath && state.conflict == null;
    final status = state == null
        ? (response.hasError ? l.cliSkillCheckFailed : null)
        : !bundled
        ? l.cliNotBundled
        : installed
        ? l.cliInstalled(state.location ?? cliCommand)
        : l.cliNotInstalled;
    final action = installed ? (state!.needsUpdate ? 'update' : 'reinstall') : 'install';
    return Padding(
      padding: const EdgeInsets.only(bottom: GlassSpacing.s16),
      child: SectionCard(
        key: const ValueKey('settings-cli'),
        title: l.cliTitle,
        icon: Icons.terminal_rounded,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (status != null) Text(status, key: const ValueKey('cli-status')),
            if (installed)
              Text(
                state!.installedVersion == null ? l.cliUnknownVersion : l.cliInstalledVersion(state.installedVersion!),
              ),
            if (state?.bundledVersion != null && state!.installedVersion != state.bundledVersion)
              Text(l.cliBundledVersion(state.bundledVersion!)),
            if (state?.conflict != null) Text(l.cliConflict(state!.conflict!)),
            if (installed && !state!.onPath) ...[
              const SizedBox(height: GlassSpacing.s4),
              Text(
                repair && state.pathProfile != null
                    ? l.cliPathProfileHint(state.pathProfile!)
                    : l.cliNotOnPath(state.location == null ? '~/.local/bin' : File(state.location!).parent.path),
                key: const ValueKey('cli-not-on-path'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (bundled) ...[
              const SizedBox(height: GlassSpacing.s12),
              Wrap(
                spacing: GlassSpacing.s8,
                runSpacing: GlassSpacing.s8,
                children: [
                  if (repair)
                    GlassButton.prominent(
                      key: const ValueKey('cli-add-path'),
                      label: l.cliAddToPath,
                      icon: Icons.add_rounded,
                      onPressed: _busy ? null : () => _change((i) => i.repairPath(), l.cliPathAdded),
                    ),
                  if (state!.conflict == null)
                    GlassButton(
                      style: repair ? GlassButtonStyle.glass : GlassButtonStyle.prominent,
                      key: ValueKey('cli-$action'),
                      label: switch (action) {
                        'update' => l.cliUpdateAction,
                        'reinstall' => l.cliReinstallAction,
                        _ => l.cliInstall,
                      },
                      icon: installed ? Icons.refresh_rounded : Icons.download_rounded,
                      onPressed: _busy ? null : () => _change((i) => i.install(), l.cliInstalledHint),
                    ),
                  if (installed && state.canRemove)
                    GlassButton(
                      key: const ValueKey('cli-uninstall'),
                      label: l.cliUninstall,
                      icon: Icons.remove_circle_outline_rounded,
                      onPressed: _busy ? null : () => _change((i) => i.uninstall(), l.cliRemoved),
                    ),
                  GlassButton(
                    key: const ValueKey('cli-skills'),
                    label: l.cliSkillManager,
                    icon: Icons.extension_outlined,
                    onPressed: _busy ? null : _skills,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
