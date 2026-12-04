import 'dart:async';
import 'dart:io';

import 'package:consolecrypt/ai/code_blocks.dart';
import 'package:consolecrypt/app/features.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/navigation_customization.dart';
import 'package:consolecrypt/app/navigation_registry.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/app/tool_icons.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/l10n/labels.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/core/widgets/risk_badge.dart';
import 'package:consolecrypt/keepass/external_vault_store.dart';
import 'package:consolecrypt/keepass/kdbx_dialog.dart';
import 'package:consolecrypt/keepass/password_manager.dart';
import 'package:consolecrypt/keepass/secret_field_picker.dart';
import 'package:consolecrypt/keepass/vault_connection_dialog.dart';
import 'package:consolecrypt/kubernetes/kube_navigation.dart';
import 'package:consolecrypt/kubernetes/kube_providers.dart';
import 'package:consolecrypt/kubernetes/kube_service.dart';
import 'package:consolecrypt/rdp/rdp_launcher.dart';
import 'package:consolecrypt/snippets/run_flow.dart';
import 'package:consolecrypt/terminal/terminal_minimal_mode.dart';
import 'package:consolecrypt/terminal/terminal_status_bar.dart';
import 'package:consolecrypt/terminal/terminal_tabs_controller.dart';
import 'package:consolecrypt/terminal/terminal_target_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

// Launch Windows' own selection overlay; only Windows receives the selected pixels.
final windowsScreenSnipProvider = Provider<Future<bool> Function()>(
  (ref) => () async {
    final local = Platform.environment['LOCALAPPDATA'];
    final windows = Platform.environment['SystemRoot'];
    final paths = [
      if (local != null) '$local\\Microsoft\\WindowsApps\\SnippingTool.exe', // l10n-ignore: Windows executable path
      if (windows != null) '$windows\\System32\\SnippingTool.exe',
    ];
    for (final path in paths) {
      try {
        await Process.start(path, ['/clip'], mode: ProcessStartMode.detached);
        return true;
      } on ProcessException {
        continue;
      }
    }
    return false;
  },
);

/// Open-palette marker per root navigator (not a global: a torn-down
/// navigator must not leave a stale "open" flag behind).
final Expando<bool> _paletteOpen = Expando<bool>('command palette open'); // l10n-ignore: Expando debug name

/// Cmd/Ctrl+K overlay: search hosts/snippets, quick actions, AI command
/// generation. Results are only inserted/run after an explicit action.
Future<void> showCommandPalette(
  BuildContext context, {
  String? selectedText,
  ObjectId? hostId,
  SnippetType? shellTarget,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  if (_paletteOpen[navigator] ?? false) return;
  _paletteOpen[navigator] = true;
  try {
    // `glass.thick`, live backdrop (refractive on macOS), one overlay level.
    await showAppDialog<void>(
      context,
      secure: true,
      builder: (_) => CommandPalette(selectedText: selectedText, hostId: hostId, shellTarget: shellTarget),
    );
  } finally {
    _paletteOpen[navigator] = false;
  }
}

/// Default AI provider (flagged default, else first).
AiProviderConfig? defaultProvider(List<AiProviderConfig> providers) =>
    providers.where((p) => p.isDefault).firstOrNull ?? providers.firstOrNull;

/// Why AI generation stopped; rendered as localized text.
enum _AiError { noProvider, failed }

/// Result groups of the palette (caption headers, §4.8).
enum _Group { hosts, snippets, kubernetes, passwords, ai, actions }

/// Password queries are an isolated local mode and must never reach AI.
String? passwordPaletteQuery(String input) {
  final match = RegExp(
    r'^\s*(?:пароли|passwords|contraseñas|密码)\s*:\s*(.*)$',
    caseSensitive: false,
    dotAll: true,
  ).firstMatch(input);
  return match?.group(1)?.trim();
}

/// Metadata-only labels from the planner; no credential secret is loaded.
typedef PaletteHostEndpoint = ({String? username, int? port});

final _hostEndpointsProvider = FutureProvider.autoDispose<Map<ObjectId, PaletteHostEndpoint>>((ref) async {
  final hosts = ref.watch(hostsProvider).value ?? const <Host>[];
  ref.watch(groupsProvider);
  final credentials = ref.watch(credentialByIdProvider);
  ref.watch(activeProfileProvider.select((profile) => profile?.id));
  final phase = ref.watch(vaultStatusProvider.select((status) => status.value?.phase));
  if (phase != VaultPhase.unlocked) return const {};
  final inventory = ref.watch(inventoryServiceProvider);
  final endpoints = <ObjectId, PaletteHostEndpoint>{};
  var next = 0;
  Future<void> resolveNext() async {
    while (ref.mounted && next < hosts.length) {
      final host = hosts[next++];
      if (host.isRdp) {
        endpoints[host.id] = (
          username: host.username ?? credentials[host.credentialId]?.username,
          port: host.port ?? defaultRdpPort,
        );
        continue;
      }
      if (host.username != null && host.port != null) {
        endpoints[host.id] = (username: host.username, port: host.port);
        continue;
      }
      try {
        final effective = await inventory.resolveEffective(host);
        if (!ref.mounted) return;
        endpoints[host.id] = (username: effective.username.value, port: effective.port.value);
      } on AppException {
        // A malformed/deleted host stays searchable by saved metadata.
        // Opening it still uses normal core validation and error feedback.
        if (!ref.mounted) return;
      }
    }
  }

  // Bound local planner work for large inventories. Names/IPs are searchable
  // while previews load; no search request goes to an AI provider.
  await Future.wait(List.generate(hosts.length.clamp(0, 4), (_) => resolveNext()));
  return Map.unmodifiable(endpoints);
});

/// Local search with name/address matches before username matches. Notes and
/// credentials are deliberately outside this index.
List<Host> searchPaletteHosts(
  List<Host> hosts, {
  required String query,
  Map<ObjectId, PaletteHostEndpoint> endpoints = const {},
  int limit = 8,
}) {
  if (limit <= 0) return const [];
  final q = query.trim().toLowerCase();
  final terms = q.split(RegExp(r'\s+'));
  String username(Host host) => (endpoints[host.id]?.username ?? host.username ?? '').toLowerCase();
  String address(Host host) => host.address.toLowerCase();
  final matches = hosts.where((host) {
    if (q.isEmpty) return true;
    final connection = _hostConnectionLabel(host, endpoints[host.id]).toLowerCase();
    final text = '${host.name.toLowerCase()} ${address(host)} ${username(host)} $connection';
    return terms.every(text.contains);
  }).toList();
  int rank(Host host) {
    final primary = [host.name.toLowerCase(), address(host)];
    if (primary.contains(q)) return 0;
    if (primary.any((value) => value.startsWith(q))) return 1;
    if (primary.any((value) => value.contains(q))) return 2;
    if (terms.every(primary.join(' ').contains)) return 3;
    return 4;
  }

  matches.sort((a, b) {
    var result = rank(a).compareTo(rank(b));
    if (result == 0) result = a.name.toLowerCase().compareTo(b.name.toLowerCase());
    if (result == 0) result = address(a).compareTo(address(b));
    if (result == 0) result = username(a).compareTo(username(b));
    return result == 0 ? a.id.value.compareTo(b.id.value) : result;
  });
  return matches.take(limit).toList();
}

String _hostConnectionLabel(Host host, PaletteHostEndpoint? endpoint) {
  final username = endpoint?.username ?? host.username;
  final port = endpoint?.port ?? host.port ?? (host.isRdp ? defaultRdpPort : null);
  final address = host.address.contains(':') && !host.address.startsWith('[') ? '[${host.address}]' : host.address;
  return '${username == null || username.isEmpty ? '' : '$username@'}$address${port == null ? '' : ':$port'}';
}

/// Palette queries stay local even if semantic snippet search elsewhere uses
/// an embedding provider. A host query must never become an embedding request.
List<SnippetSearchHit> searchPaletteSnippets(List<Snippet> snippets, {required String query, int limit = 8}) {
  if (limit <= 0) return const [];
  final q = query.trim().toLowerCase();
  final terms = q.split(RegExp(r'\s+'));
  bool exact(Snippet snippet) =>
      q.isNotEmpty && (snippet.name.toLowerCase() == q || snippet.template.toLowerCase() == q);
  final matches = snippets.where((snippet) {
    if (q.isEmpty) return true;
    final text = '${snippet.name} ${snippet.description} ${snippet.template} ${snippet.tags.join(' ')}'.toLowerCase();
    return terms.every(text.contains);
  }).toList();
  matches.sort((a, b) {
    if (exact(a) != exact(b)) return exact(a) ? -1 : 1;
    var result = b.usageCount.compareTo(a.usageCount);
    if (result == 0) {
      result = (b.lastUsedAt?.millisecondsSinceEpoch ?? 0).compareTo(a.lastUsedAt?.millisecondsSinceEpoch ?? 0);
    }
    return result == 0 ? a.name.toLowerCase().compareTo(b.name.toLowerCase()) : result;
  });
  return [
    for (final snippet in matches.take(limit))
      SnippetSearchHit(
        snippet: snippet,
        score: exact(snippet) ? 1 : 0,
        matchKind: exact(snippet) ? SearchMatchKind.exact : SearchMatchKind.text,
      ),
  ];
}

final class _Item {
  const _Item({
    required this.group,
    required this.icon,
    required this.title,
    required this.onSelect,
    this.subtitle,
    this.trailing,
    this.key,
    this.enabled = true,
  });

  final _Group group;
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback onSelect;
  final Key? key;
  final bool enabled;
}

class CommandPalette extends ConsumerStatefulWidget {
  const CommandPalette({super.key, this.selectedText, this.hostId, this.shellTarget});

  /// Allowed AI context (§14): selected terminal text, host id.
  final String? selectedText;
  final ObjectId? hostId;
  final SnippetType? shellTarget;

  @override
  ConsumerState<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends ConsumerState<CommandPalette> {
  final _input = TextEditingController();
  final _focus = FocusNode();
  int _selected = 0;
  Key? _keyboardSelection;
  ObjectId? _openingHost;
  bool _openingLocal = false;

  // AI generation state.
  StreamSubscription<AiStreamEvent>? _generation;
  String _streamed = '';
  GeneratedCommand? _command;
  RiskAssessment? _risk;
  SanitizationReport? _report;
  _AiError? _aiError;

  /// Raw provider diagnostic for [_AiError.failed] (never localized).
  String? _aiErrorDetail;
  bool _generating = false;
  bool _passwordBusy = false;
  ({PasswordVaultSession session, String entry})? _passwordCard;
  String _passwordSearch = '';
  String? _vaultPickerId;

  TerminalTarget? _originTarget;

  @override
  void initState() {
    super.initState();
    _originTarget = ref.read(terminalTabsProvider).active?.target;
  }

  SnippetType? get _shellTarget =>
      widget.shellTarget ??
      (widget.hostId == null && _originTarget is LocalTerminalTarget ? _originTarget?.shellType : null);

  @override
  void dispose() {
    unawaited(_generation?.cancel());
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged(String q) {
    if (passwordPaletteQuery(q) == null) _passwordCard = null;
    if (passwordPaletteQuery(q) != null) {
      unawaited(_generation?.cancel());
      _generation = null;
      _generating = false;
    }
    setState(() {
      _selected = 0;
      _keyboardSelection = null;
      _command = null;
      _streamed = '';
      _aiError = null;
    });
  }

  void _close() => Navigator.of(context).pop();

  void _setPasswordQuery() {
    _input.text = '${context.l10n.navPasswords}: ';
    _input.selection = TextSelection.collapsed(offset: _input.text.length);
    _onChanged(_input.text);
    _focus.requestFocus();
  }

  void _backPasswordEntries() {
    _passwordCard = null;
    _input.text = '${context.l10n.navPasswords}: $_passwordSearch';
    _input.selection = TextSelection.collapsed(offset: _input.text.length);
    _onChanged(_input.text);
    _focus.requestFocus();
  }

  Future<void> _passwordAction(Future<void> Function() action) async {
    if (_passwordBusy) return;
    setState(() => _passwordBusy = true);
    try {
      await action();
    } catch (error) {
      if (mounted) showSnack(context, passwordManagerError(context.l10n, error), error: true);
    } finally {
      if (mounted) {
        setState(() => _passwordBusy = false);
        _focus.requestFocus();
      }
    }
  }

  Iterable<_Item> _externalVaultItems(String query) sync* {
    final owner = ref.watch(passwordManagerProvider);
    if (!owner.valid) return;
    final title = context.l10n.externalVaultTitle;
    final terms = query.toLowerCase().split(RegExp(r'\s+')).where((term) => term.isNotEmpty);
    bool matches(String label) => terms.every(label.toLowerCase().contains);
    final saved = ref.watch(externalVaultConnectionsProvider);
    void open() {
      if (!owner.valid) return;
      final router = GoRouter.of(context);
      _close();
      router.go(AppRoutes.externalVault);
    }

    final productNames = '$title HashiCorp Vault OpenBao'; // l10n-ignore: search index of product names
    if (saved.isEmpty && matches(productNames)) {
      yield _Item(
        group: _Group.passwords,
        key: const ValueKey('palette-external-vault'),
        icon: Icons.shield_outlined,
        title: title,
        subtitle: context.l10n.navPasswords,
        enabled: !_passwordBusy,
        onSelect: open,
      );
    }
    final connections = saved.where((connection) => matches('$title ${connection.name} ${connection.endpoint.host}'));
    for (final connection in connections.take(50)) {
      yield _Item(
        group: _Group.passwords,
        key: ValueKey('palette-external-vault-${connection.id}'),
        icon: Icons.shield_outlined,
        title: connection.name,
        subtitle: title,
        enabled: !_passwordBusy,
        onSelect: () {
          if (!owner.valid) return;
          unawaited(_generation?.cancel());
          _focus.unfocus();
          setState(() => _vaultPickerId = connection.id);
        },
      );
    }
  }

  List<_Item> _passwordItems(String query) {
    final l = context.l10n;
    final manager = ref.watch(passwordManagerProvider);
    final terms = query.toLowerCase().split(RegExp(r'\s+'));
    bool matches(String text) => terms.every(text.toLowerCase().contains);
    String fieldLabel(String field) => switch (field) {
      'Password' => l.keepassEntryPassword,
      'UserName' => l.keepassUsername,
      'URL' => l.keepassUrl,
      'Notes' => l.keepassNotes,
      _ => field,
    };
    final result = <_Item>[];
    final card = _passwordCard;
    if (card != null &&
        (!manager.current(card.session) ||
            !card.session.rows('entries').any((e) => e['id'] == card.entry && e['recycled'] != true))) {
      _passwordCard = null;
    }
    if (_passwordCard case final selected?) {
      final session = selected.session;
      final entry = session.rows('entries').firstWhere((e) => e['id'] == selected.entry);
      for (final field in [
        'Password',
        'UserName',
        ...(entry['fields'] as List<Object?>? ?? []).cast<String>().where(
          (f) => !['title', 'username', 'password'].contains(f.toLowerCase()),
        ),
      ]) {
        if (!matches('${fieldLabel(field)} $field')) continue;
        result.add(
          _Item(
            group: _Group.passwords,
            key: ValueKey('palette-password-${session.source.id}-${entry['id']}-$field'),
            icon: field == 'UserName'
                ? Icons.person_outline_rounded
                : field == 'Notes'
                ? Icons.notes_rounded
                : Icons.copy_outlined,
            title: fieldLabel(field),
            subtitle: '${entry['title']} · ${session.source.name}', // l10n-ignore: user data.
            enabled: !_passwordBusy,
            onSelect: () => unawaited(
              _passwordAction(() async {
                final value = await manager.field(session, selected.entry, field);
                bool currentCard() =>
                    mounted &&
                    manager.current(session) &&
                    identical(_passwordCard?.session, session) &&
                    _passwordCard?.entry == selected.entry;
                if (!mounted || !currentCard()) return;
                await copySecretWithNotice(context, ref, value, isCurrent: currentCard);
                if (currentCard()) _close();
              }),
            ),
          ),
        );
      }
      result.add(
        _Item(
          group: _Group.passwords,
          key: const ValueKey('palette-password-back-entries'),
          icon: Icons.arrow_back_rounded,
          title: l.keepassBackEntries,
          subtitle: 'Esc', // l10n-ignore: key.
          onSelect: _backPasswordEntries,
        ),
      );
      return result;
    }
    if (manager.valid) {
      result.addAll(_externalVaultItems(query));
      for (final session in manager.sessions.values) {
        for (final entry in session.rows('entries')) {
          if (entry['recycled'] == true ||
              !matches(
                '${entry['title']} ${entry['username']} ${entry['url']} ${session.source.name} ${(entry['fields'] as List<Object?>? ?? []).join(' ')}', // l10n-ignore: search index of user data.
              )) {
            continue;
          }
          result.add(
            _Item(
              group: _Group.passwords,
              key: ValueKey('palette-password-card-${session.source.id}-${entry['id']}'),
              icon: Icons.key_outlined,
              title: entry['title']! as String,
              subtitle: '${entry['username']} · ${session.source.name} · ${l.keepassSelectCard}', // l10n-ignore: user data with localized hint.
              enabled: !_passwordBusy,
              onSelect: () {
                _passwordSearch = query;
                _passwordCard = (session: session, entry: entry['id']! as String);
                _setPasswordQuery();
              },
            ),
          );
          if (result.length >= 100) break;
        }
        if (result.length >= 100) break;
      }
      for (final source in manager.sources.where((s) => !manager.sessions.containsKey(s.id))) {
        result.add(
          _Item(
            group: _Group.passwords,
            key: ValueKey('palette-password-open-${source.id}'),
            icon: Icons.lock_outline_rounded,
            title: '${l.keepassUnlock} · ${source.name}',
            subtitle: source.remote ? 'WebDAV' : source.path,
            enabled: !_passwordBusy, // l10n-ignore: protocol name.
            onSelect: () => unawaited(
              _passwordAction(() async {
                manager.check();
                await unlockKdbxSource(context, ref, source);
                if (mounted && manager.valid) _onChanged(_input.text);
              }),
            ),
          ),
        );
      }
      result.add(
        _Item(
          group: _Group.passwords,
          key: const ValueKey('palette-password-open-file'),
          icon: Icons.folder_open_rounded,
          title: l.keepassOpen,
          subtitle: l.keepassPaletteHelp,
          enabled: !_passwordBusy,
          onSelect: () => unawaited(
            _passwordAction(() async {
              await chooseAndUnlockKdbx(context, ref);
              if (mounted && manager.valid) _onChanged(_input.text);
            }),
          ),
        ),
      );
    }
    result.add(
      _Item(
        group: _Group.passwords,
        key: const ValueKey('palette-password-manager'),
        icon: Icons.password_rounded,
        title: l.keepassOpenManager,
        subtitle: l.keepassTitle,
        enabled: !_passwordBusy,
        onSelect: () {
          final router = GoRouter.of(context);
          _close();
          router.go(AppRoutes.passwords);
        },
      ),
    );
    result.add(
      _Item(
        group: _Group.passwords,
        key: const ValueKey('palette-password-back'),
        icon: Icons.arrow_back_rounded,
        title: l.keepassPaletteBack,
        subtitle: 'Esc', // l10n-ignore: keyboard key.
        onSelect: () {
          _input.clear();
          _onChanged('');
        },
      ),
    ); // l10n-ignore: key label.
    return result;
  }

  Future<void> _newLocalTerminal() async {
    if (_openingLocal ||
        _openingHost != null ||
        AppPlatform.isMobile ||
        ref.read(appStageProvider) != AppStage.unlocked) {
      return;
    }
    final profile = ref.read(activeProfileProvider)?.id;
    final router = GoRouter.of(context);
    setState(() => _openingLocal = true);
    try {
      TerminalTarget? target;
      if (AppPlatform.isMacOS) {
        final profiles = await ref.read(localShellProfilesProvider.future);
        if (!mounted ||
            profile != ref.read(activeProfileProvider)?.id ||
            ref.read(appStageProvider) != AppStage.unlocked) {
          return;
        }
        final zsh = profiles.profiles.where((p) => terminalShellType(p.shell) == SnippetType.zsh).firstOrNull;
        if (zsh != null) target = LocalTerminalTarget(zsh);
      }
      if (target == null) {
        if (!mounted) return;
        target = await showTerminalTargetPicker(context, localOnly: true);
      }
      if (target == null ||
          !mounted ||
          profile != ref.read(activeProfileProvider)?.id ||
          ref.read(appStageProvider) != AppStage.unlocked) {
        return;
      }
      final tab = await runWithFeedback(context, () => ref.read(terminalTabsProvider.notifier).openTarget(target!));
      if (tab != null &&
          mounted &&
          profile == ref.read(activeProfileProvider)?.id &&
          ref.read(appStageProvider) == AppStage.unlocked) {
        _close();
        router.go(AppRoutes.terminal);
      }
    } catch (error) {
      if (mounted) showSnack(context, context.l10n.terminalLocalUnavailable, error: true);
    } finally {
      if (mounted) setState(() => _openingLocal = false);
    }
  }

  Future<void> _connect(ObjectId hostId) async {
    if (_openingHost != null || _openingLocal || ref.read(appStageProvider) != AppStage.unlocked) return;
    final host = ref.read(hostByIdProvider)[hostId];
    if (host == null) return;
    final router = GoRouter.of(context);
    setState(() => _openingHost = hostId);
    try {
      final Object? tab = host.isRdp
          ? await RdpLauncher.openSavedHost(context, ref, host)
          : await runWithFeedback(context, () => ref.read(terminalTabsProvider.notifier).open(host));
      if (tab != null && mounted) {
        _close();
        router.go(host.isRdp ? AppRoutes.rdp : AppRoutes.terminal);
      }
    } finally {
      if (mounted) setState(() => _openingHost = null);
    }
  }

  Future<void> _generate(String request) async {
    final provider = defaultProvider(ref.read(aiProvidersProvider).value ?? const []);
    if (provider == null) {
      setState(() => _aiError = _AiError.noProvider);
      return;
    }
    await _generation?.cancel();
    setState(() {
      _generating = true;
      _streamed = '';
      _command = null;
      _risk = null;
      _aiError = null;
    });
    _generation = ref
        .read(aiServiceProvider)
        .generateCommand(
          providerId: provider.id,
          request: request,
          dialect: _shellTarget,
          context: AiContextSelection(
            hostId: widget.hostId,
            selectedTerminalText: widget.selectedText,
            shellTarget: _shellTarget,
          ),
        )
        .listen((event) async {
          switch (event) {
            case AiDelta(:final text):
              setState(() => _streamed += text);
            case AiCompleted(:final command, :final report):
              RiskAssessment? risk;
              if (command != null) {
                risk = await ref
                    .read(snippetServiceProvider)
                    .assessRisk(
                      command.command,
                      declared: command.suggestedRisk,
                      source: SnippetSource.ai,
                      dialect: command.dialect ?? _shellTarget,
                    );
              }
              if (mounted) {
                setState(() {
                  _command = command;
                  _risk = risk;
                  _report = report;
                  _generating = false;
                });
              }
            case AiFailed(:final message):
              setState(() {
                _aiError = _AiError.failed;
                _aiErrorDetail = message;
                _generating = false;
              });
          }
        });
  }

  List<_Item> _items() {
    final l10n = context.l10n;
    final q = _input.text.trim();
    ref.watch(passwordManagerChangesProvider);
    ref.watch(vaultSettingsProvider);
    ref.watch(localSettingsProvider);
    final passwordQuery = passwordPaletteQuery(q);
    if (passwordQuery != null) return _passwordItems(passwordQuery);
    final router = GoRouter.of(context);
    final tabs = router.state.matchedLocation == AppRoutes.terminal ? ref.watch(terminalTabsProvider) : null;
    final activeTerminal = tabs?.active;
    final aiProviders = ref.watch(aiProvidersProvider);
    final endpointState = ref.watch(_hostEndpointsProvider);
    final endpoints = endpointState.isLoading
        ? const <ObjectId, PaletteHostEndpoint>{}
        : endpointState.value ?? const <ObjectId, PaletteHostEndpoint>{};
    final hosts = searchPaletteHosts(ref.watch(hostsProvider).value ?? const [], query: q, endpoints: endpoints);
    final snippets = searchPaletteSnippets(ref.watch(snippetsProvider).value ?? const [], query: q);
    final kubeScope = kubernetesEnabled ? ref.watch(kubeScopeProvider) : null;
    final kubeInventory = kubeScope?.unlocked == true
        ? ref.watch(kubeConnectionsProvider(kubeScope!))
        : const AsyncData<List<KubeConnection>>([]);
    final kubeConnections = kubeInventory.isLoading ? const <KubeConnection>[] : kubeInventory.value ?? const [];
    final activeKube = kubernetesEnabled ? ref.watch(kubeActiveNavigationProvider) : null;
    void openKube(KubeNavigationRequest request) {
      // A palette entry may outlive the profile from which it was rendered.
      if (!identical(ref.read(kubeScopeProvider), request.scope) || !request.scope.unlocked) return;
      ref.read(kubeNavigationProvider.notifier).open(request);
      _close();
      router.go(AppRoutes.kubernetes);
    }

    bool matchesKube(Iterable<String> values) =>
        q.isEmpty || values.any((value) => value.toLowerCase().contains(q.toLowerCase()));
    final items = <_Item>[
      ..._externalVaultItems(q),
      if (q.isEmpty ||
          ['пароли:', 'passwords:', 'kdbx', l10n.navPasswords.toLowerCase()].any((v) => v.contains(q.toLowerCase())))
        _Item(
          group: _Group.passwords,
          key: const ValueKey('palette-passwords'),
          icon: Icons.password_rounded,
          title: '${l10n.navPasswords}:',
          subtitle: l10n.keepassPaletteHelp,
          onSelect: () => _setPasswordQuery(),
        ),
      for (final host in hosts)
        _Item(
          group: _Group.hosts,
          key: ValueKey('palette-host-${host.id.value}'),
          icon: Icons.dns_outlined,
          title: host.name,
          subtitle: _hostConnectionLabel(host, endpoints[host.id]),
          enabled: _openingHost == null,
          trailing: _openingHost == host.id
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : Icon(host.isRdp ? ToolIcons.rdp : Icons.terminal_rounded, size: 16, semanticLabel: l10n.commonConnect),
          onSelect: () => unawaited(_connect(host.id)),
        ),
      for (final h in snippets)
        _Item(
          group: _Group.snippets,
          key: ValueKey('palette-snippet-${h.snippet.name}'),
          icon: h.matchKind == SearchMatchKind.semantic ? Icons.psychology_rounded : Icons.code_rounded,
          title: h.snippet.name,
          subtitle: h.snippet.template,
          trailing: RiskBadge(risk: h.snippet.riskLevel, dense: true),
          onSelect: () async {
            final ran = await runSnippetFlow(context, ref, h.snippet);
            if (ran && mounted) _close();
          },
        ),
      for (final connection
          in kubeConnections
              .where(
                (connection) =>
                    matchesKube([connection.name, connection.clusterName, connection.namespace, connection.server]),
              )
              .take(50))
        _Item(
          group: _Group.kubernetes,
          key: ValueKey('palette-kube-${connection.id}'),
          icon: ToolIcons.kubernetes,
          title: connection.name,
          subtitle: '${l10n.kubeCommandContext} · ${connection.clusterName} · ${connection.namespace}',
          onSelect: () => openKube(KubeNavigationRequest(scope: kubeScope!, contextId: connection.id)),
        ),
      if (activeKube != null && identical(activeKube.scope, kubeScope) && q.isNotEmpty) ...[
        for (final resource
            in activeKube.resources
                .where(
                  (resource) =>
                      resource.api.group.endsWith('.toolkit.fluxcd.io') &&
                      resource.api.group != 'notification.toolkit.fluxcd.io' &&
                      matchesKube([resource.name, resource.api.kind, 'flux', l10n.kubeGitOpsReconcile]),
                )
                .take(20))
          _Item(
            group: _Group.kubernetes,
            key: ValueKey('palette-flux-reconcile-${resource.id}'),
            icon: Icons.sync_rounded,
            title: '${l10n.kubeGitOpsReconcile} · ${resource.namespace ?? activeKube.namespace}/${resource.name}',
            subtitle: 'Flux · ${resource.api.kind}', // l10n-ignore: API kind and product name.
            onSelect: () => openKube(
              KubeNavigationRequest(
                scope: activeKube.scope,
                contextId: activeKube.contextId,
                namespace: resource.namespace,
                resource: resource,
                gitOpsAction: 'reconcile',
              ),
            ),
          ),
        for (final namespace in activeKube.namespaces.where((name) => matchesKube([name])).take(20))
          _Item(
            group: _Group.kubernetes,
            key: ValueKey('palette-kube-namespace-$namespace'),
            icon: Icons.folder_outlined,
            title: namespace,
            subtitle: l10n.kubeNamespace,
            onSelect: () => openKube(
              KubeNavigationRequest(scope: activeKube.scope, contextId: activeKube.contextId, namespace: namespace),
            ),
          ),
        for (final resource
            in activeKube.resources.where((resource) => matchesKube([resource.name, resource.api.kind])).take(30))
          _Item(
            group: _Group.kubernetes,
            key: ValueKey('palette-kube-resource-${resource.id}'),
            icon: Icons.account_tree_outlined,
            title: resource.name,
            subtitle: '${resource.api.kind} · ${resource.namespace ?? activeKube.namespace}',
            onSelect: () => openKube(
              KubeNavigationRequest(
                scope: activeKube.scope,
                contextId: activeKube.contextId,
                namespace: resource.namespace,
                resource: resource,
              ),
            ),
          ),
      ],
      if (q.isNotEmpty)
        _Item(
          group: _Group.ai,
          key: const ValueKey('palette-generate'),
          icon: Icons.auto_awesome_rounded,
          title: l10n.paletteGenerateCommand(q),
          subtitle: l10n.paletteGenerateSubtitle,
          enabled: !aiProviders.isLoading,
          onSelect: () => _generate(q),
        ),
    ];
    final actions = <_Item>[
      if (activeKube != null && activeKube.hasFlux && identical(activeKube.scope, kubeScope))
        for (final action in ['flow', 'suspended'])
          _Item(
            key: ValueKey('palette-flux-$action'),
            group: _Group.actions,
            icon: action == 'flow' ? Icons.account_tree_outlined : Icons.pause_circle_outline,
            title: 'Flux · ${action == 'flow' ? l10n.kubeGitOpsFlow : l10n.kubeGitOpsSuspended}', // l10n-ignore: product name plus localized action.
            onSelect: () => openKube(
              KubeNavigationRequest(
                scope: activeKube.scope,
                contextId: activeKube.contextId,
                namespace: activeKube.namespace,
                gitOpsAction: action,
              ),
            ),
          ),
      if (kubernetesEnabled)
        _Item(
          key: const ValueKey('palette-open-kubernetes'),
          group: _Group.actions,
          icon: ToolIcons.kubernetes,
          title: l10n.kubeCommandOpen,
          onSelect: () {
            _close();
            router.go(AppRoutes.kubernetes);
          },
        ),
      if (activeKube != null && identical(activeKube.scope, kubeScope))
        _Item(
          key: const ValueKey('palette-ask-kubernetes'),
          group: _Group.actions,
          icon: Icons.auto_awesome_rounded,
          title: l10n.kubeCommandAsk,
          onSelect: () => openKube(
            KubeNavigationRequest(
              scope: activeKube.scope,
              contextId: activeKube.contextId,
              namespace: activeKube.namespace,
              openAi: true,
            ),
          ),
        ),
      if (activeTerminal != null) ...[
        if (tabs!.activeTab!.allPanes.length < TerminalTabsController.maxPanes)
          for (final (axis, label, icon) in [
            (Axis.horizontal, l10n.terminalSplitRight, Icons.vertical_split_outlined),
            (Axis.vertical, l10n.terminalSplitDown, Icons.horizontal_split_outlined),
          ])
            _Item(
              group: _Group.actions,
              icon: icon,
              title: label,
              onSelect: () {
                final controller = ref.read(terminalTabsProvider.notifier);
                unawaited(runWithFeedback(context, () => controller.split(activeTerminal, axis)));
                _close();
              },
            ),
        _Item(
          group: _Group.actions,
          icon: Icons.search_rounded,
          title: l10n.terminalFindText,
          onSelect: () {
            ref.read(terminalTabsProvider.notifier).showFind(activeTerminal, true);
            _close();
          },
        ),
        _Item(
          group: _Group.actions,
          icon: Icons.translate_rounded,
          title: l10n.dbCsvEncoding,
          onSelect: () async {
            await showTerminalEncodingMenu(context, ref, activeTerminal);
            if (mounted) _close();
          },
        ),
      ],
      if (!AppPlatform.isMobile)
        _Item(
          key: const ValueKey('palette-new-local-terminal'),
          group: _Group.actions,
          icon: Icons.terminal_rounded,
          title: l10n.paletteNewLocalTerminal,
          enabled: !_openingLocal && _openingHost == null,
          onSelect: () => unawaited(_newLocalTerminal()),
        ),
      if (!AppPlatform.isMobile)
        _Item(
          key: const ValueKey('palette-terminal-only'),
          group: _Group.actions,
          icon: Icons.open_in_new_rounded,
          title: l10n.terminalOnlyOpen,
          onSelect: () async {
            final opened = await showTerminalOnlyWindow(context);
            if (opened && mounted) _close();
          },
        ),
      _Item(
        group: _Group.actions,
        icon: Icons.add_rounded,
        title: l10n.paletteNewHost,
        onSelect: () {
          _close();
          router.go(AppRoutes.newHost);
        },
      ),
      _Item(
        group: _Group.actions,
        icon: Icons.code_rounded,
        title: l10n.navSnippets,
        onSelect: () {
          ref.read(workspaceToolsProvider.notifier).open(WorkspaceTool.snippets);
          _close();
        },
      ),
      _Item(
        group: _Group.actions,
        icon: Icons.sticky_note_2_outlined,
        title: l10n.navNotes,
        onSelect: () {
          ref.read(workspaceToolsProvider.notifier).open(WorkspaceTool.notes);
          _close();
        },
      ),
      _Item(
        group: _Group.actions,
        icon: Icons.auto_awesome_rounded,
        title: l10n.paletteOpenAiChat,
        onSelect: () {
          ref.read(workspaceToolsProvider.notifier).open(WorkspaceTool.ai);
          _close();
        },
      ),
      _Item(
        group: _Group.actions,
        icon: Icons.settings_rounded,
        title: l10n.navSettings,
        onSelect: () {
          _close();
          router.go(AppRoutes.settings);
        },
      ),
      for (final section in ref.watch(availableNavigationSectionsProvider))
        if (section.branch != ShellBranch.settings &&
            (!section.syncedOnly || (ref.read(activeProfileProvider)?.isSynced ?? false)))
          _Item(
            group: _Group.actions,
            icon: section.icon,
            title: shellBranchLabel(section.branch, l10n),
            onSelect: () {
              _close();
              router.go(navigationBranchRoute(section.branch));
            },
          ),
      _Item(
        group: _Group.actions,
        icon: Icons.tune_rounded,
        title: l10n.navigationCustomize,
        onSelect: () {
          final parent = rootNavigatorKey.currentContext;
          _close();
          if (parent != null) unawaited(showNavigationCustomization(parent));
        },
      ),
      _Item(
        group: _Group.actions,
        icon: Icons.lock_rounded,
        title: l10n.paletteLockVault,
        onSelect: () {
          final vault = ref.read(vaultServiceProvider);
          _close();
          unawaited(vault.lock());
        },
      ),
    ];
    return [
      ...items.where((item) => item.group != _Group.ai),
      ...actions.where((a) => q.isEmpty || a.title.toLowerCase().contains(q.toLowerCase())),
      ...items.where((item) => item.group == _Group.ai),
    ];
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event, List<_Item> items) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape && passwordPaletteQuery(_input.text) != null) {
      if (_passwordCard != null) {
        _backPasswordEntries();
        return KeyEventResult.handled;
      }
      _input.clear();
      _onChanged('');
      return KeyEventResult.handled;
    }
    if (items.isEmpty) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      setState(() {
        _selected = (_selected + 1).clamp(0, items.length - 1);
        _keyboardSelection = items[_selected].key;
      });
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      setState(() {
        _selected = (_selected - 1).clamp(0, items.length - 1);
        _keyboardSelection = items[_selected].key;
      });
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _groupLabel(AppLocalizations l10n, _Group g) => switch (g) {
    _Group.hosts => l10n.navHosts,
    _Group.ai => l10n.paletteGroupAi,
    _Group.snippets => l10n.navSnippets,
    _Group.kubernetes => l10n.kubeCommandContext,
    _Group.passwords => _passwordCard == null ? l10n.navPasswords : l10n.keepassChooseField,
    _Group.actions => l10n.paletteGroupActions,
  };

  Future<void> _snip() async {
    if (!await ref.read(windowsScreenSnipProvider)() && mounted) {
      showSnack(context, context.l10n.paletteSnipFailed, error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final content = _content(context);
    if (!AppPlatform.isWindows) return content;
    // Explorer normally handles this globally. Fall back only if the focused
    // palette actually receives the chord.
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.keyS, meta: true, shift: true, includeRepeats: false): _snip},
      child: content,
    );
  }

  Widget _snipButton(AppLocalizations l10n) => GlassIconButton(
    key: const ValueKey('palette-snip'),
    tooltip: l10n.paletteScreenSnip,
    icon: Icons.screenshot_monitor_outlined,
    onPressed: _snip,
  );

  Widget _content(BuildContext context) {
    final tokens = GlassTokens.of(context);
    final l10n = context.l10n;
    if (_vaultPickerId case final id?) {
      return _PasswordPaletteSurface(
        key: const ValueKey('command-palette'),
        onClose: _close,
        content: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .6),
          child: ExternalVaultWorkspace(
            key: ValueKey(id),
            id: id,
            onCopied: _close,
            onClose: () => setState(() => _vaultPickerId = null),
          ),
        ),
        snip: AppPlatform.isWindows ? _snipButton(l10n) : null,
      );
    }
    final items = _items();
    if (_passwordCard case final card?) {
      final entry = card.session.rows('entries').firstWhere((e) => e['id'] == card.entry);
      return _PasswordPaletteSurface(
        key: const ValueKey('command-palette'),
        onClose: _close,
        snip: AppPlatform.isWindows ? _snipButton(l10n) : null,
        content: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .52),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.keepassChooseField, style: tokens.typography.caption),
              Flexible(
                child: SecretFieldPicker(
                  path: [card.session.source.name, entry['title']].join('  →  '),
                  engine: 'KDBX',
                  fields: [
                    for (final item in items)
                      if (item.key != const ValueKey('palette-password-back-entries'))
                        (key: item.key, label: item.title, copy: item.enabled ? item.onSelect : null),
                  ],
                  onBack: _backPasswordEntries,
                ),
              ),
            ],
          ),
        ),
      );
    }
    final showAi = _generating || _command != null || _aiError != null || _streamed.isNotEmpty;
    final selected = _selected.clamp(0, items.isEmpty ? 0 : items.length - 1);
    // Rows grouped under caption headers, in item order.
    final rows = <Widget>[];
    _Group? group;
    for (final (i, item) in items.indexed) {
      if (item.group != group) {
        group = item.group;
        rows.add(_GroupHeader(label: _groupLabel(l10n, item.group)));
      }
      rows.add(
        _PaletteRow(
          item: item,
          selected: i == selected,
          onHover: () {
            if (_selected != i) {
              setState(() {
                _selected = i;
                _keyboardSelection = null;
              });
            }
          },
        ),
      );
    }
    final search = SizedBox(
      height: 44,
      child: DecoratedBox(
        decoration: ShapeDecoration(color: tokens.surfaces.fillField, shape: const StadiumBorder()),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: GlassSpacing.s16),
          child: Row(
            children: [
              Icon(Icons.search_rounded, size: 20, color: tokens.secondaryLabel),
              const SizedBox(width: GlassSpacing.s8),
              Expanded(
                child: Focus(
                  onKeyEvent: (node, event) => _onKey(node, event, items),
                  child: TextField(
                    key: const ValueKey('palette-input'),
                    controller: _input,
                    focusNode: _focus,
                    autofocus: true,
                    style: tokens.typography.body.copyWith(fontSize: 17, height: 22 / 17, color: tokens.palette.label),
                    cursorColor: tokens.palette.accent,
                    decoration: InputDecoration.collapsed(
                      hintText: widget.selectedText == null ? l10n.paletteSearchHint : l10n.paletteAskSelectionHint,
                      hintStyle: tokens.typography.body.copyWith(fontSize: 17, color: tokens.secondaryLabel),
                    ).copyWith(filled: false),
                    onChanged: _onChanged,
                    onSubmitted: (_) {
                      if (_openingHost == null && items.isNotEmpty && items[selected].enabled) {
                        final item = items[selected];
                        // An unmatched host search must not send its query to
                        // AI. Choose the AI row by arrow keys or click first.
                        if (item.group != _Group.ai || (item.key != null && _keyboardSelection == item.key)) {
                          item.onSelect();
                        }
                      }
                      _focus.requestFocus();
                    },
                  ),
                ),
              ),
              if (AppPlatform.isWindows) _snipButton(l10n),
            ],
          ),
        ),
      ),
    );
    final body = Material(
      type: MaterialType.transparency,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          search,
          if (_passwordBusy) const LinearProgressIndicator(),
          if (showAi) _aiPanel(context),
          if (rows.isNotEmpty)
            Flexible(
              child: ScrollEdgeEffect(
                bottom: true,
                extent: 16,
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(top: GlassSpacing.s4, bottom: GlassSpacing.s8),
                  children: rows,
                ),
              ),
            ),
        ],
      ),
    );
    final shape = GlassRadii.shape(tokens.radii.palette);
    const padding = EdgeInsets.all(GlassSpacing.s8);
    final animation = GlassDialogScope.maybeOf(context)?.animation;
    final Widget surface = animation == null
        ? GlassSurface(variant: GlassVariant.thick, shape: shape, padding: padding, child: body)
        : AnimatedBuilder(
            animation: animation,
            builder: (context, child) {
              final reverse = animation.status == AnimationStatus.reverse;
              final presence = (reverse ? GlassMotion.dismiss : GlassMotion.appear).transform(animation.value);
              return GlassSurface(
                variant: GlassVariant.thick,
                shape: shape,
                padding: padding,
                backdrop: BackdropMode.live,
                overlay: true,
                presence: presence,
                child: child!,
              );
            },
            child: body,
          );
    final maxHeight = MediaQuery.sizeOf(context).height * 0.6;
    // The route pads 24; the palette sits 96 from the window top (§4.8).
    return Align(
      alignment: Alignment.topCenter,
      child: Padding(
        padding: const EdgeInsets.only(top: 72),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 640, maxHeight: maxHeight),
          child: Semantics(
            scopesRoute: true,
            namesRoute: true,
            explicitChildNodes: true,
            label: l10n.commandPalette,
            child: KeyedSubtree(key: const ValueKey('command-palette'), child: surface),
          ),
        ),
      ),
    );
  }

  Widget _aiPanel(BuildContext context) {
    final l10n = context.l10n;
    final tokens = GlassTokens.of(context);
    final t = tokens.typography;
    final command = _command;
    final secondary = t.callout.copyWith(color: tokens.secondaryLabel);
    final danger = t.callout.copyWith(color: tokens.palette.danger);
    return Padding(
      padding: const EdgeInsets.fromLTRB(GlassSpacing.s8, GlassSpacing.s12, GlassSpacing.s8, GlassSpacing.s4),
      child: Column(
        key: const ValueKey('palette-ai-panel'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 18, color: tokens.palette.accent),
              const SizedBox(width: GlassSpacing.s6),
              Text(l10n.paletteAiSuggestion, style: t.bodyEmph.copyWith(color: tokens.palette.label)),
              const Spacer(),
              if (_risk != null) RiskBadge(risk: _risk!.effective),
            ],
          ),
          const SizedBox(height: GlassSpacing.s8),
          if (_aiError case final error?) ...[
            Text(switch (error) {
              _AiError.noProvider => l10n.paletteErrorNoProvider,
              _AiError.failed => l10n.aiChatErrorRequestFailed,
            }, style: danger),
            if (error == _AiError.failed && (_aiErrorDetail?.isNotEmpty ?? false)) Text(_aiErrorDetail!, style: danger),
          ] else if (command == null)
            Text(
              _streamed.isEmpty ? l10n.paletteThinking : _streamed,
              style: t.body.copyWith(color: tokens.palette.label),
            )
          else ...[
            CommandActionsCard(command: command.command, suggestedRisk: command.suggestedRisk, onDone: _close),
            const SizedBox(height: GlassSpacing.s6),
            Text(command.explanation, style: secondary),
            if (_risk != null && _risk!.effective != command.suggestedRisk)
              Text(
                l10n.paletteRiskMismatch(command.suggestedRisk.localized(l10n), _risk!.effective.localized(l10n)),
                style: danger,
              ),
            if (_report != null) Text(describeSanitization(l10n, _report!), style: secondary),
          ],
        ],
      ),
    );
  }
}

class _PasswordPaletteSurface extends StatelessWidget {
  const _PasswordPaletteSurface({super.key, required this.content, required this.onClose, this.snip});
  final Widget content;
  final VoidCallback onClose;
  final Widget? snip;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n, tokens = GlassTokens.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 660),
      child: SecureSurface(
        padding: EdgeInsets.zero,
        opaque: true,
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(
                  spacing: 8,
                  children: [
                    const Icon(Icons.search, size: 17),
                    Expanded(child: Text(l.commandPalette, style: tokens.typography.bodyEmph)),
                    ?snip,
                    const Text('Esc'), // l10n-ignore: keyboard keycap.
                    GlassIconButton(
                      icon: Icons.close,
                      tooltip: l.commonClose,
                      style: GlassIconButtonStyle.plain,
                      onPressed: onClose,
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Flexible(child: content),
            ],
          ),
        ),
      ),
    );
  }
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(GlassSpacing.s12, GlassSpacing.s8, GlassSpacing.s12, GlassSpacing.s2),
      child: Semantics(
        header: true,
        child: Text(label, style: tokens.typography.caption.copyWith(color: tokens.secondaryLabel)),
      ),
    );
  }
}

/// A result row (§4.8): 40 high, concentric radius (22 − 8 = 14), icon,
/// title (body/600), subtitle (callout), trailing risk badge. Selected: the
/// accent at α .14 / .22 with a 3 px accent leading bar.
class _PaletteRow extends StatelessWidget {
  const _PaletteRow({required this.item, required this.selected, required this.onHover});

  final _Item item;
  final bool selected;
  final VoidCallback onHover;

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    final t = tokens.typography;
    final radius = GlassRadii.concentric(tokens.radii.palette, GlassSpacing.s8);
    return Semantics(
      button: true,
      enabled: item.enabled,
      selected: selected,
      label: item.subtitle == null ? item.title : '${item.title}, ${item.subtitle}',
      child: MouseRegion(
        cursor: item.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => onHover(),
        child: GestureDetector(
          key: item.key,
          behavior: HitTestBehavior.opaque,
          onTap: item.enabled ? item.onSelect : null,
          child: ExcludeSemantics(
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: selected
                    ? tokens.palette.accentFill.withValues(alpha: tokens.isDark ? 0.22 : 0.14)
                    : const Color(0x00000000),
                shape: GlassRadii.shape(radius),
              ),
              child: SizedBox(
                height: 40,
                child: Row(
                  children: [
                    SizedBox(
                      width: 3,
                      height: 20,
                      child: selected
                          ? DecoratedBox(
                              decoration: ShapeDecoration(color: tokens.palette.accent, shape: const StadiumBorder()),
                            )
                          : null,
                    ),
                    const SizedBox(width: GlassSpacing.s8),
                    Icon(item.icon, size: 18, color: selected ? tokens.palette.accent : tokens.secondaryLabel),
                    const SizedBox(width: GlassSpacing.s12),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.bodyEmph.copyWith(color: tokens.palette.label, height: 1.25),
                          ),
                          if (item.subtitle != null)
                            Text(
                              item.subtitle!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: t.callout.copyWith(color: tokens.secondaryLabel, height: 1.25),
                            ),
                        ],
                      ),
                    ),
                    if (item.trailing != null) ...[const SizedBox(width: GlassSpacing.s8), item.trailing!],
                    const SizedBox(width: GlassSpacing.s8),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
