import 'package:consolecrypt/account/account_disabled_screen.dart';
import 'package:consolecrypt/account/login_screen.dart';
import 'package:consolecrypt/account/welcome_screen.dart';
import 'package:consolecrypt/app/features.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/shell.dart';
import 'package:consolecrypt/automation/automation_screen.dart';
import 'package:consolecrypt/backups/backups_screen.dart';
import 'package:consolecrypt/backups/restore_screen.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/credentials/credentials_screen.dart';
import 'package:consolecrypt/db/databases_screen.dart';
import 'package:consolecrypt/devices/devices_screen.dart';
import 'package:consolecrypt/docker/docker_screen.dart';
import 'package:consolecrypt/editor/editor_resume.dart';
import 'package:consolecrypt/editor/editor_screen.dart';
import 'package:consolecrypt/groups/groups_screen.dart';
import 'package:consolecrypt/hosts/host_editor_screen.dart';
import 'package:consolecrypt/hosts/hosts_screen.dart';
import 'package:consolecrypt/hosts/known_hosts_screen.dart';
import 'package:consolecrypt/keepass/kdbx_dialog.dart';
import 'package:consolecrypt/keepass/vault_connection_dialog.dart';
import 'package:consolecrypt/kubernetes/kubernetes_screen.dart';
import 'package:consolecrypt/monitoring/monitoring_screen.dart';
import 'package:consolecrypt/port_check/port_check_screen.dart';
import 'package:consolecrypt/queues/queues_screen.dart';
import 'package:consolecrypt/rdp/rdp_screen.dart';
import 'package:consolecrypt/remote_files/remote_files_screen.dart';
import 'package:consolecrypt/settings/settings_screen.dart';
import 'package:consolecrypt/sftp/sftp_screen.dart';
import 'package:consolecrypt/sharing/sharing_screen.dart';
import 'package:consolecrypt/sync/sync_screen.dart';
import 'package:consolecrypt/tcpdump/tcpdump_screen.dart';
import 'package:consolecrypt/terminal/terminal_screen.dart';
import 'package:consolecrypt/tunnels/tunnels_screen.dart';
import 'package:consolecrypt/vault/approval_wait_screen.dart';
import 'package:consolecrypt/vault/create_vault_screen.dart';
import 'package:consolecrypt/vault/recovery_kit_screen.dart';
import 'package:consolecrypt/vault/recovery_screen.dart';
import 'package:consolecrypt/vault/unlock_screen.dart';
import 'package:consolecrypt/vault/verify_kit_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

final rootNavigatorKey = GlobalKey<NavigatorState>(debugLabel: 'root');

/// Branch order of the shell (sidebar order).
enum ShellBranch {
  hosts,
  groups,
  credentials,
  knownHosts,
  terminal,
  sftp,
  tunnels,
  devices,
  sync,
  backups,
  settings,
  sharing,
  rdp,
  kubernetes,
  databases,
  docker,
  passwords,
  automation,
  tcpdump,
  portCheck,
  monitoring,
  editor,
  queues,
  remoteFiles,
}

Page<void> _page(Widget child) => NoTransitionPage<void>(
  child: Material(type: MaterialType.transparency, child: child),
);

GoRoute _gate(String path, Widget Function(GoRouterState state) build) =>
    GoRoute(path: path, pageBuilder: (context, state) => _page(build(state)));

StatefulShellBranch _branch(String path, Widget child, {List<RouteBase> routes = const []}) => StatefulShellBranch(
  routes: [GoRoute(path: path, pageBuilder: (context, state) => _page(child), routes: routes)],
);

final routerProvider = Provider<GoRouter>((ref) {
  final stage = ValueNotifier<AppStage>(ref.read(appStageProvider));
  // Keep the vault/profile boundary active while the editor branch is unmounted.
  ref.listen(editorResumeProvider, (_, _) {});
  ProfileId? resumeEditor;
  ref.listen(activeProfileProvider.select((p) => p?.id), (_, _) => resumeEditor = null);

  final router = GoRouter(
    navigatorKey: rootNavigatorKey,
    initialLocation: AppRoutes.hosts,
    refreshListenable: stage,
    redirect: (context, state) {
      if (stage.value == AppStage.unlocked &&
          state.matchedLocation == AppRoutes.unlock &&
          resumeEditor != null &&
          ref.read(activeProfileProvider)?.id == resumeEditor) {
        resumeEditor = null;
        return AppRoutes.editor;
      }
      return redirectFor(stage.value, state.matchedLocation) ??
          (!kubernetesEnabled && state.matchedLocation.startsWith(AppRoutes.kubernetes) ? AppRoutes.hosts : null) ??
          (!databasesEnabled && state.matchedLocation.startsWith(AppRoutes.databases) ? AppRoutes.hosts : null) ??
          (!dockerEnabled && state.matchedLocation.startsWith(AppRoutes.docker) ? AppRoutes.hosts : null);
    },
    routes: [
      _gate(AppRoutes.loading, (_) => const _SplashScreen()),
      _gate(AppRoutes.welcome, (_) => const WelcomeScreen()),
      _gate(AppRoutes.login, (s) => LoginScreen(newProfile: s.uri.queryParameters['new'] == '1')),
      _gate(AppRoutes.accountDisabled, (_) => const AccountDisabledScreen()),
      _gate(AppRoutes.restore, (_) => const RestoreBackupScreen()),
      _gate(AppRoutes.onboarding, (_) => const CreateVaultScreen()),
      _gate(AppRoutes.recoveryKit, (_) => const RecoveryKitScreen()),
      _gate(AppRoutes.verifyKit, (_) => const VerifyKitScreen()),
      _gate(AppRoutes.localNotice, (_) => const LocalNoticeScreen()),
      _gate(AppRoutes.unlock, (_) => const UnlockScreen()),
      _gate(AppRoutes.approval, (_) => const ApprovalWaitScreen()),
      _gate(AppRoutes.recovery, (_) => const RecoveryScreen()),
      // Compatibility links open a tool next to the default workspace.
      GoRoute(path: AppRoutes.snippets, redirect: (_, _) => '${AppRoutes.hosts}?tool=snippets'),
      GoRoute(path: AppRoutes.ai, redirect: (_, _) => '${AppRoutes.hosts}?tool=ai'),
      StatefulShellRoute.indexedStack(
        builder: (context, state, shell) => AppShell(
          navigationShell: shell,
          location: state.uri.path,
          requestedTool: state.uri.queryParameters['tool'],
        ),
        branches: [
          _branch(
            AppRoutes.hosts,
            const HostsScreen(),
            routes: [
              GoRoute(
                path: 'new',
                pageBuilder: (context, state) => _page(
                  HostEditorScreen(
                    key: ValueKey('new-host-${state.uri.queryParameters['protocol'] == 'rdp' ? 'rdp' : 'ssh'}'),
                    initialProtocol: state.uri.queryParameters['protocol'] == 'rdp'
                        ? HostProtocol.rdp
                        : HostProtocol.ssh,
                    initialGroupId: state.uri.queryParameters['group'] == null
                        ? null
                        : ObjectId(state.uri.queryParameters['group']!),
                  ),
                ),
              ),
              GoRoute(
                path: ':id',
                pageBuilder: (context, state) => _page(HostEditorScreen(hostId: ObjectId(state.pathParameters['id']!))),
              ),
            ],
          ),
          _branch(AppRoutes.groups, const GroupsScreen()),
          _branch(AppRoutes.credentials, const CredentialsScreen()),
          _branch(AppRoutes.knownHosts, const KnownHostsScreen()),
          _branch(AppRoutes.terminal, const TerminalScreen()),
          _branch(AppRoutes.sftp, const SftpScreen()),
          _branch(AppRoutes.tunnels, const TunnelsScreen()),
          _branch(AppRoutes.devices, const DevicesScreen()),
          _branch(AppRoutes.sync, const SyncScreen()),
          _branch(AppRoutes.backups, const BackupsScreen()),
          _branch(AppRoutes.settings, const SettingsScreen()),
          _branch(AppRoutes.sharing, const SharingScreen()),
          _branch(AppRoutes.rdp, const RdpScreen()),
          _branch(AppRoutes.kubernetes, const KubernetesScreen()),
          _branch(AppRoutes.databases, const DatabasesScreen()),
          _branch(AppRoutes.docker, const DockerScreen()),
          _branch(
            AppRoutes.passwords,
            const KdbxManagerScreen(),
            routes: [
              GoRoute(
                path: 'vault',
                pageBuilder: (context, state) {
                  final id = state.uri.queryParameters['connection'];
                  return _page(
                    ExternalVaultWorkspace(key: ValueKey(id), id: id, onClose: () => context.go(AppRoutes.passwords)),
                  );
                },
              ),
            ],
          ),
          _branch(AppRoutes.automation, const AutomationScreen()),
          _branch(AppRoutes.tcpdump, const TcpdumpScreen()),
          _branch(AppRoutes.portCheck, const PortCheckScreen()),
          _branch(AppRoutes.monitoring, const MonitoringScreen()),
          _branch(
            AppRoutes.editor,
            Consumer(
              builder: (_, ref, _) {
                final owner = ref.watch(activeProfileProvider.select((p) => p?.id));
                return EditorScreen(key: ValueKey(owner));
              },
            ),
          ),
          _branch(AppRoutes.queues, const QueuesScreen()),
          _branch(AppRoutes.remoteFiles, const RemoteFilesScreen()),
        ],
      ),
    ],
  );
  ref.listen(appStageProvider, (previous, next) {
    if (previous == AppStage.unlocked && next == AppStage.locked) {
      resumeEditor = router.routerDelegate.currentConfiguration.uri.path == AppRoutes.editor
          ? ref.read(activeProfileProvider)?.id
          : null;
    } else if (next != AppStage.locked && next != AppStage.unlocked) {
      resumeEditor = null;
    }
    stage.value = next;
  });
  ref.onDispose(() {
    router.dispose();
    stage.dispose();
  });
  return router;
});

class _SplashScreen extends StatelessWidget {
  const _SplashScreen();

  @override
  Widget build(BuildContext context) => const Scaffold(body: Center(child: CircularProgressIndicator()));
}
