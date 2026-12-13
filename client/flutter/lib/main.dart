import 'dart:convert';
import 'dart:ui' show AppExitResponse;

import 'package:consolecrypt/app/app.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/core/bridge/rust_app_services.dart';
import 'package:consolecrypt/core/bridge/rust_sessions.dart';
import 'package:consolecrypt/core/bridge/startup_error_app.dart';
import 'package:consolecrypt/core/models/terminal.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/storage/app_storage_paths.dart';
import 'package:consolecrypt/core/storage/storage_migration_app.dart';
import 'package:consolecrypt/src/rust/api/ssh.dart' as rs_ssh;
import 'package:consolecrypt/terminal/terminal_minimal_mode.dart';
import 'package:consolecrypt/terminal/terminal_only_app.dart';
import 'package:consolecrypt/terminal/terminal_only_settings.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Entry point. Loads the Rust core (flutter_rust_bridge, ADR-0101 §8),
/// initializes app-core and reopens the last profile (locked), then starts
/// the UI on [RustAppServices] (`appServicesProvider`). If the native library
/// cannot be loaded or the core fails to start, a clear error screen is
/// shown — never a silent fallback to mocks.
///
/// `flutter run --dart-define=CC_MOCK=true` runs on the in-memory mock
/// backend instead.
Future<void> main([List<String> arguments = const []]) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!AppPlatform.isMobile && arguments.contains(terminalOnlyFlag)) {
    try {
      await RustAppServices.loadLibrary();
      final profile = jsonDecode(await rs_ssh.terminalOnlyStart()) as Map<String, dynamic>?;
      final initialShell = profile == null ? null : LocalShellProfile.fromJson(profile);
      final service = RustTerminalService.localOnly(initialShell);
      final settings = await TerminalOnlySettings.open();
      AppLifecycleListener(
        onExitRequested: () async {
          await settings.flush();
          await rs_ssh.terminalOnlyShutdown();
          return AppExitResponse.exit;
        },
      );
      runApp(
        TerminalOnlyApp(
          service: service,
          settings: settings,
          initialShell: initialShell,
          openWindow: () async {
            await settings.flush();
            await openTerminalOnlyWindow();
          },
        ),
      );
    } on Object catch (error) {
      runApp(StartupErrorApp(error: error));
    }
    return;
  }
  if (!useMockBackend) {
    try {
      var storagePaths = await AppStoragePaths.resolve(migrate: false);
      if (storagePaths.needsMigration) {
        runApp(const StorageMigrationApp());
        await WidgetsBinding.instance.endOfFrame;
        storagePaths = await storagePaths.migrateLegacyStorage();
      }
      await RustAppServices.open(const RustCoreOptions(), storagePaths);
    } on Object catch (error) {
      runApp(StartupErrorApp(error: error));
      return;
    }
  }
  runApp(const ProviderScope(child: ConsoleCryptApp()));
}
