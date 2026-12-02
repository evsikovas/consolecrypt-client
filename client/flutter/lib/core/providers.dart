import 'dart:async';
import 'dart:convert';

import 'package:consolecrypt/ai/local_ai_providers.dart';
import 'package:consolecrypt/core/bridge/rust_app_services.dart';
import 'package:consolecrypt/core/mock/mock_backend.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/security/secure_clipboard.dart';
import 'package:consolecrypt/core/services/app_services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// `--dart-define=CC_MOCK=true`: run the UI on the in-memory mock backend
/// (demos, UI work without the Rust toolchain). Widget tests override
/// [appServicesProvider] with their own `MockBackend` instead.
const useMockBackend = bool.fromEnvironment('CC_MOCK');

/// THE swap point (ADR-0101 §8). Default: the real Rust core
/// ([RustAppServices], opened in `main.dart` before `runApp`); with
/// `CC_MOCK=true` the in-memory mock backend.
final appServicesProvider = Provider<AppServices>((ref) {
  if (useMockBackend) {
    final backend = MockBackend();
    ref.onDispose(() => unawaited(backend.dispose()));
    return backend.services;
  }
  final rust = RustAppServices.current;
  if (rust == null) {
    throw StateError('RustAppServices.open() must complete before the app starts (see main.dart)');
  }
  return rust.services;
});

// Service accessors --------------------------------------------------------

final profileServiceProvider = Provider<ProfileService>((ref) => ref.watch(appServicesProvider).profiles);
final authServiceProvider = Provider<AuthService>((ref) => ref.watch(appServicesProvider).auth);
final vaultServiceProvider = Provider<VaultService>((ref) => ref.watch(appServicesProvider).vault);
final inventoryServiceProvider = Provider<InventoryService>((ref) => ref.watch(appServicesProvider).inventory);
final terminalServiceProvider = Provider<TerminalService>((ref) => ref.watch(appServicesProvider).terminal);
final sftpServiceProvider = Provider<SftpService>((ref) => ref.watch(appServicesProvider).sftp);
final tunnelServiceProvider = Provider<TunnelService>((ref) => ref.watch(appServicesProvider).tunnels);
final snippetServiceProvider = Provider<SnippetService>((ref) => ref.watch(appServicesProvider).snippets);
final aiServiceProvider = Provider<AiService>((ref) => withDeviceLocalAi(ref, ref.watch(appServicesProvider).ai));
final devicesServiceProvider = Provider<DevicesService>((ref) => ref.watch(appServicesProvider).devices);
final syncServiceProvider = Provider<SyncService>((ref) => ref.watch(appServicesProvider).sync);
final settingsServiceProvider = Provider<SettingsService>((ref) => ref.watch(appServicesProvider).settings);
final backupServiceProvider = Provider<BackupService>((ref) => ref.watch(appServicesProvider).backups);
final fileDialogServiceProvider = Provider<FileDialogService>((ref) => ref.watch(appServicesProvider).files);
final developerControlsProvider = Provider<DeveloperControls?>((ref) => ref.watch(appServicesProvider).developer);

// State streams ------------------------------------------------------------

final profilesProvider = StreamProvider<ProfilesState>((ref) => ref.watch(profileServiceProvider).watchProfiles());
final activeProfileProvider = Provider<Profile?>((ref) => ref.watch(profilesProvider).value?.active);
final authStateProvider = StreamProvider<AuthState>((ref) => ref.watch(authServiceProvider).watchAuthState());

/// Remembered sign-ins per server / profile (device-local, non-secret).
final signInHintsProvider = StreamProvider<SignInHints>((ref) => ref.watch(authServiceProvider).watchSignInHints());
final vaultStatusProvider = StreamProvider<VaultStatus>((ref) => ref.watch(vaultServiceProvider).watchStatus());

final hostsProvider = StreamProvider<List<Host>>((ref) => ref.watch(inventoryServiceProvider).watchHosts());
final groupsProvider = StreamProvider<List<Group>>((ref) => ref.watch(inventoryServiceProvider).watchGroups());
final jumpProfilesProvider = StreamProvider<List<JumpProfile>>(
  (ref) => ref.watch(inventoryServiceProvider).watchJumpProfiles(),
);
final credentialsProvider = StreamProvider<List<Credential>>(
  (ref) => ref.watch(inventoryServiceProvider).watchCredentials(),
);
final knownHostsProvider = StreamProvider<List<KnownHost>>(
  (ref) => ref.watch(inventoryServiceProvider).watchKnownHosts(),
);
final snippetsProvider = StreamProvider<List<Snippet>>((ref) => ref.watch(snippetServiceProvider).watchSnippets());
final tunnelsProvider = StreamProvider<List<Tunnel>>((ref) => ref.watch(tunnelServiceProvider).watchTunnels());
final tunnelRuntimeProvider = StreamProvider<Map<ObjectId, TunnelRuntime>>(
  (ref) => ref.watch(tunnelServiceProvider).watchRuntime(),
);
final aiProvidersProvider = StreamProvider<List<AiProviderConfig>>(
  (ref) => ref.watch(aiServiceProvider).watchProviders(),
);
final devicesProvider = StreamProvider<DevicesSnapshot>((ref) => ref.watch(devicesServiceProvider).watchDevices());
final newDevicesProvider = StreamProvider<List<NewDeviceNotice>>(
  (ref) => ref.watch(devicesServiceProvider).watchNewDevices(),
);
final syncStatusProvider = StreamProvider<SyncStatus>((ref) => ref.watch(syncServiceProvider).watchStatus());

/// A deletion of the synced vault scheduled by another device (protocol
/// 1.13); null when nothing is pending or the service cannot tell.
final vaultDeletionProvider = FutureProvider.autoDispose<DateTime?>((ref) async {
  ref.watch(activeProfileProvider.select((p) => p?.id));
  final service = ref.watch(syncServiceProvider);
  if (service is! VaultDeletionControl) return null;
  try {
    return await (service as VaultDeletionControl).scheduledVaultDeletion();
  } on AppException {
    return null;
  }
});
final localSettingsProvider = StreamProvider<LocalSettings>((ref) => ref.watch(settingsServiceProvider).watchLocal());

/// Import settings only into their owning unlocked vault. The Rust operation
/// is idempotent and opens legacy sealed access keys inside the vault.
final storageMigrationProvider = FutureProvider<void>((ref) async {
  final profile = ref.watch(activeProfileProvider.select((p) => p?.id.value));
  final vault = ref.watch(
    vaultStatusProvider.select((s) => s.value?.isUnlocked == true ? s.value?.vaultId?.value : null),
  );
  if (profile == null || vault == null) return;
  final scope = '$profile/$vault';
  final raw = ref.watch(localSettingsProvider.select((s) => s.value?.remoteFileConnections[scope]));
  if (raw == null) return;
  final inventory = ref.read(inventoryServiceProvider);
  final settings = ref.read(settingsServiceProvider);
  final entries = jsonDecode(raw) as List<dynamic>;
  final remaining = <dynamic>[];
  for (final entry in entries) {
    if (!ref.mounted) return;
    try {
      final config = Map<String, dynamic>.from(entry as Map);
      final name = config.remove('name') as String;
      final sealed = config.remove('sealed_access_key') as String?;
      await inventory.saveStorageCredential(
        scope: scope,
        name: name,
        storage: config,
        migrate: true,
        legacySealedKey: sealed,
      );
    } catch (_) {
      remaining.add(entry);
    }
  }
  if (!ref.mounted) return;
  final current = settings.currentLocal;
  if (current.remoteFileConnections[scope] == raw && (remaining.isEmpty || remaining.length < entries.length)) {
    final local = {...current.remoteFileConnections};
    if (remaining.isEmpty) {
      local.remove(scope);
    } else {
      local[scope] = jsonEncode(remaining);
    }
    await settings.updateLocal(current.copyWith(remoteFileConnections: local));
  }
  if (remaining.isNotEmpty) throw const FormatException('Storage migration incomplete');
});

final vaultSettingsProvider = StreamProvider<VaultSettings?>((ref) => ref.watch(settingsServiceProvider).watchVault());
final transfersProvider = StreamProvider<List<TransferJob>>((ref) => ref.watch(sftpServiceProvider).watchTransfers());
final backupScheduleProvider = StreamProvider<BackupSchedule>(
  (ref) => ref.watch(backupServiceProvider).watchSchedule(),
);
final recentBackupsProvider = StreamProvider<List<BackupInfo>>(
  (ref) => ref.watch(backupServiceProvider).watchRecentBackups(),
);

/// Lookup helpers (id → object) used across screens.
final hostByIdProvider = Provider<Map<ObjectId, Host>>(
  (ref) => {for (final h in ref.watch(hostsProvider).value ?? const <Host>[]) h.id: h},
);
final credentialByIdProvider = Provider<Map<ObjectId, Credential>>(
  (ref) => {for (final c in ref.watch(credentialsProvider).value ?? const <Credential>[]) c.id: c},
);
final groupByIdProvider = Provider<Map<ObjectId, Group>>(
  (ref) => {for (final g in ref.watch(groupsProvider).value ?? const <Group>[]) g.id: g},
);

/// Device-local record of a pending clipboard clear (native backend only).
final clipboardClearStoreProvider = Provider<ClipboardClearStore?>(
  (ref) => useMockBackend ? null : RustAppServices.current?.clipboardClearStore,
);

/// Clipboard with auto-clear duration from settings (30 s … 1 day). A clear
/// still pending from before a restart is finished on start and on resume.
final secureClipboardProvider = Provider<SecureClipboard>((ref) {
  final seconds = ref.read(localSettingsProvider).value?.clipboardClearSeconds ?? 30;
  final clipboard = SecureClipboard(
    clearAfter: Duration(seconds: clipboardClearSeconds(seconds)),
    store: ref.read(clipboardClearStoreProvider),
  );
  ref.listen(localSettingsProvider.select((s) => s.value?.clipboardClearSeconds), (_, seconds) {
    if (seconds != null) clipboard.updateClearAfter(Duration(seconds: clipboardClearSeconds(seconds)));
  });
  final lifecycle = AppLifecycleListener(onResume: () => unawaited(clipboard.clearExpired()));
  unawaited(clipboard.clearExpired());
  ref.onDispose(() {
    lifecycle.dispose();
    clipboard.dispose();
  });
  return clipboard;
});
