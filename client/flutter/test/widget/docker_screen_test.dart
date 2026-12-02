import 'dart:async';

import 'package:consolecrypt/app/workspace_forwards.dart';
import 'package:consolecrypt/app/workspace_tools_controller.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/mock/mock_backend.dart';
import 'package:consolecrypt/core/mock/mock_docker.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/security/secure_clipboard.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/services/terminal_service.dart';
import 'package:consolecrypt/docker/docker_container_list.dart';
import 'package:consolecrypt/docker/docker_format.dart';
import 'package:consolecrypt/docker/docker_host_path.dart';
import 'package:consolecrypt/docker/docker_image_list.dart';
import 'package:consolecrypt/docker/docker_image_pods.dart';
import 'package:consolecrypt/docker/docker_providers.dart';
import 'package:consolecrypt/docker/docker_screen.dart';
import 'package:consolecrypt/docker/docker_service.dart';
import 'package:consolecrypt/docker/docker_terminal.dart';
import 'package:consolecrypt/docker/docker_workspace.dart';
import 'package:consolecrypt/kubernetes/kube_browser_service.dart';
import 'package:consolecrypt/kubernetes/kube_providers.dart';
import 'package:consolecrypt/kubernetes/kube_service.dart';
import 'package:consolecrypt/sftp/sftp_controller.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

class _Docker extends MockDockerService {
  final forwardsStarted = <({String containerId, int remotePort, int localPort})>[];

  @override
  Future<DockerForward> startForward(
    String sessionId,
    String containerId, {
    required int remotePort,
    int localPort = 0,
  }) {
    forwardsStarted.add((containerId: containerId, remotePort: remotePort, localPort: localPort));
    return super.startForward(sessionId, containerId, remotePort: remotePort, localPort: localPort);
  }
}

class _ObservedDocker extends _Docker implements DockerObservationService {
  final cachePrunes = <String>[];
  @override
  Future<DockerJson> buildCache(String sessionId) async => {
    'reclaimable': cachePrunes.isEmpty ? 512 : 0,
    'items': [
      {'id': 'busy-cache', 'description': 'Build dependencies', 'bytes': 64, 'inUse': true},
      if (cachePrunes.isEmpty) {'id': 'old-cache', 'description': 'Copy sources', 'bytes': 512, 'inUse': false},
    ],
  };
  @override
  Future<int> pruneBuildCache(String sessionId) async {
    cachePrunes.add(sessionId);
    return 256;
  }

  @override
  Future<DockerJson> diskUsage(String sessionId) async => {
    'images': {'bytes': 1048576, 'count': 2, 'reclaimable': 512},
    'volumes': {'bytes': 0, 'count': 0},
    'cache': {'bytes': null, 'count': 1},
    'containers': {'bytes': 2048, 'count': 3},
  };
  @override
  Future<List<DockerJson>> recentEvents(String sessionId) async => [
    {'timeMs': 1700000000000, 'name': 'shop-api-1', 'id': '123', 'action': 'die', 'exitCode': 137},
    {'timeMs': 1699999999000, 'name': 'shop-worker-1', 'id': '456', 'action': 'restart'},
  ];
  @override
  Future<List<DockerJson>> networks(String sessionId) async => [
    {
      'id': 'a123',
      'name': 'test-net',
      'driver': 'bridge',
      'scope': 'local',
      'ranges': [
        {'subnet': '172.28.0.0/16', 'gateway': '172.28.0.1'},
      ],
    },
  ];
  @override
  Future<List<DockerImage>> images(String sessionId) async => [
    if (removed.isEmpty)
      DockerImage.fromJson({
        'id': 'sha256:abcd',
        'consumers': <DockerJson>[],
        'tags': null,
        'digests': ['registry.example/project/server@sha256:abcd'],
        'created': DateTime.now().subtract(const Duration(days: 28)).millisecondsSinceEpoch ~/ 1000,
        'size': 4194304,
      }),
  ];
  final removed = <(String, String, String?)>[];
  @override
  Future<bool> removeImage(String sessionId, String id, {String? tag}) async {
    removed.add((sessionId, id, tag));
    return true;
  }

  @override
  Future<DockerJson> telemetry(String sessionId, String containerId) async => {
    'cpu': 22.0,
    'memory': 512,
    'limit': 4096,
    'pids': 17,
    'processes': [
      ['42', 'app', '2.0', '0.4', '3:08', 'worker'],
    ],
  };
}

class _VolumeDocker extends _Docker {
  final attempts = <String>[];
  @override
  Future<List<DockerVolume>> volumes(String sessionId) async => [
    const DockerVolume(name: 'used', identity: 'used', usedBy: ['stopped-db']),
    const DockerVolume(name: 'busy-now', identity: 'busy-now'),
    if (!attempts.contains('free')) const DockerVolume(name: 'free', identity: 'free'),
  ];
  @override
  Future<bool> removeVolume(String sessionId, DockerVolume volume) async {
    attempts.add(volume.name);
    return volume.name == 'free';
  }
}

class _PodUsageKube extends Fake implements KubeService, KubeBrowserService {
  final pages = <(String?, String?, bool)>[];
  final disconnected = <String>[];

  @override
  Future<List<KubeConnection>> inventory() async => [
    KubeConnection.fromJson({'id': 'cluster', 'name': 'Cluster', 'namespace': 'apps'}, null),
  ];

  @override
  Future<KubeSession> connect(String contextId) async =>
      KubeSession(id: 'lookup', contextId: contextId, serverVersion: '', production: false);

  @override
  Future<void> disconnect(String sessionId) async => disconnected.add(sessionId);

  @override
  Future<KubeResourcePage> listResources(
    String sessionId,
    KubeResourceKind kind, {
    String? namespace,
    String? labelSelector,
    String? continueToken,
    int limit = 200,
    bool includeObjects = false,
  }) async {
    pages.add((namespace, continueToken, includeObjects));
    return KubeResourcePage.fromJson({
      'continue_token': continueToken == null ? 'next' : null,
      'items': [
        if (continueToken != null)
          {
            'name': 'web-1',
            'namespace': 'apps',
            'object': {
              'spec': {
                'containers': [
                  {'image': 'server@sha256:abcd'},
                ],
              },
              'status': {'phase': 'Running'},
            },
          },
      ],
    }, includeObjects: includeObjects);
  }
}

class _UsageDocker extends _ObservedDocker {
  @override
  Future<List<DockerImage>> images(String sessionId) async => [
    for (final (id, consumers) in [
      ('old', <Object>[]),
      ('older', <Object>[]),
      (
        'used',
        [
          {'name': 'db', 'state': 'exited', 'namespace': 'ops', 'pod': 'postgres-0'},
        ],
      ),
    ])
      if (!removed.any((record) => record.$2 == id))
        DockerImage.fromJson({
          'id': id,
          'tags': ['app:$id'],
          'consumers': consumers,
        }),
  ];
  @override
  Future<List<DockerContainer>> containers(String sessionId, {bool all = true}) async => [
    for (final (name, state, status) in [
      ('api', DockerContainerState.running, 'Up 2 hours'),
      ('old', DockerContainerState.exited, 'Exited (0) 1 week ago'),
      ('worker', DockerContainerState.exited, 'Exited (137) 2 minutes ago'),
    ])
      DockerContainer(id: name, name: name, image: 'app:$name', state: state, status: status),
  ];
}

class _PortRangeDocker extends _Docker {
  final large = DockerContainer(
    id: 'many-ports',
    name: 'range-container',
    image: 'example.invalid/samba:fixture',
    state: DockerContainerState.running,
    ports: List.generate(16384, (index) => DockerPort(privatePort: 49152 + index, protocol: 'tcp')),
  );

  @override
  Future<List<DockerContainer>> containers(String sessionId, {bool all = true}) async => [
    large,
    const DockerContainer(
      id: 'next-container',
      name: 'second-container',
      image: 'example.invalid/worker:fixture',
      state: DockerContainerState.running,
    ),
  ];

  @override
  Future<DockerContainerDetail> inspect(String sessionId, String containerId) async =>
      DockerContainerDetail(container: large, inspect: const {});
}

class _DigestDocker extends _Docker {
  final lookups = <(String, String, String)>[];
  @override
  Future<List<String>> imageRepoDigests(String sessionId, String imageId, String sourceImage) {
    lookups.add((sessionId, imageId, sourceImage));
    return super.imageRepoDigests(sessionId, imageId, sourceImage);
  }
}

class _RemovalDocker extends _Docker {
  final selections = <DockerRemovalSelection>[];
  bool partial = false;

  @override
  Future<DockerRemovalPlan> removalPlan(String sessionId, String containerId) async {
    final plan = await super.removalPlan(sessionId, containerId);
    return DockerRemovalPlan(
      planId: plan.planId,
      containerId: plan.containerId,
      name: plan.name,
      running: plan.running,
      resources: const [
        DockerRemovalResource(
          kind: DockerRemovalKind.volume,
          id: 'data',
          name: 'data',
          eligible: true,
          reason: 'eligible',
        ),
        DockerRemovalResource(
          kind: DockerRemovalKind.volume,
          id: 'shared',
          name: 'other-data',
          eligible: false,
          reason: 'shared',
        ),
        DockerRemovalResource(
          kind: DockerRemovalKind.bind,
          id: '/home/user',
          name: '/home/user',
          eligible: false,
          reason: 'bind',
        ),
        DockerRemovalResource(
          kind: DockerRemovalKind.network,
          id: 'nid',
          name: 'private-net',
          eligible: true,
          reason: 'eligible',
        ),
      ],
    );
  }

  @override
  Future<DockerRemovalResult> removeWithCleanup(
    String sessionId,
    String containerId,
    DockerRemovalSelection selection,
  ) async {
    selections.add(selection);
    final actual = await super.removeWithCleanup(
      sessionId,
      containerId,
      DockerRemovalSelection(
        planId: selection.planId,
        stopRunning: selection.stopRunning,
        confirmName: selection.confirmName,
      ),
    );
    return DockerRemovalResult(
      containerRemoved: actual.containerRemoved,
      containerStopped: actual.containerStopped,
      resources: [
        if (partial)
          const DockerRemovalOutcome(
            kind: DockerRemovalKind.network,
            id: 'nid',
            name: 'private-net',
            status: DockerRemovalStatus.skipped,
            reason: 'in_use',
          ),
      ],
    );
  }
}

/// Docker over SSH on the demo inventory host [hostId] (the engine data is
/// the mock's `ssh-web` host).
class _SshDocker extends _Docker {
  _SshDocker(this.hostId);
  final String hostId;

  @override
  Future<List<DockerHost>> hosts() async => [DockerHost(id: hostId, name: 'prod-web-1', kind: DockerHostKind.ssh)];

  @override
  Future<DockerSessionInfo> connect(String hostId) async {
    final info = await super.connect('ssh-web');
    return DockerSessionInfo(
      id: info.id,
      hostId: this.hostId,
      hostName: info.hostName,
      engineVersion: info.engineVersion,
      os: info.os,
      arch: info.arch,
    );
  }
}

/// Records what was copied and how (secrets are cleared automatically).
class _Clipboard extends SecureClipboard {
  final secrets = <String>[];
  final plain = <String>[];
  final private = <String>[];
  @override
  Future<void> copySecret(
    String value, {
    bool Function()? isCurrent,
    Duration? limit,
    bool autoGenerated = false,
  }) async => secrets.add(value);
  @override
  Future<void> copyPlain(String value) async => plain.add(value);
  @override
  Future<void> copyPrivate(String value) async => private.add(value);
}

class _Terminal implements TerminalService, DockerTerminalService {
  final targets = <DockerTerminalTarget>[];
  @override
  Future<TerminalSessionHandle> openDocker({required DockerTerminalTarget target, required TerminalSize size}) async {
    targets.add(target);
    return TerminalSessionHandle(
      id: TerminalSessionId.generate(),
      output: const Stream.empty(),
      events: Stream.value(const TerminalStateChanged(SessionConnectionState.connected)),
    );
  }

  @override
  Future<TerminalSessionHandle> open({required ObjectId hostId, required TerminalSize size}) =>
      throw UnimplementedError();
  @override
  Future<void> write(TerminalSessionId id, Uint8List data) async {}
  @override
  Future<void> resize(TerminalSessionId id, TerminalSize size) async {}
  @override
  Future<void> close(TerminalSessionId id) async {}
  @override
  Future<void> reconnect(TerminalSessionId id) async {}
  @override
  Future<void> answerHostKey(TerminalSessionId id, HostKeyDecision decision) async {}
  @override
  Future<void> answerPassword(TerminalSessionId id, SecretText? password) async => password?.wipe();
}

Future<void> _pump(
  WidgetTester tester, {
  DockerService? service,
  bool available = true,
  Size size = const Size(1400, 900),
  TerminalService? terminal,
  MockBackend? signedIn,
  ValueNotifier<DockerScope>? scope,
  KubeScope? kubeScope,
  SecureClipboard? clipboard,
}) async {
  final backend = signedIn ?? testBackend();
  addTearDown(backend.dispose);
  if (terminal != null) await backend.debugSignInDemoAndUnlock();
  final unlocked = terminal != null || signedIn != null;
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        appServicesProvider.overrideWithValue(backend.services),
        if (kubeScope != null) kubeScopeProvider.overrideWithValue(kubeScope),
        dockerServiceProvider.overrideWithValue(available ? service ?? _Docker() : null),
        if (scope == null)
          dockerScopeProvider.overrideWithValue(const DockerScope('profile', true))
        else
          dockerScopeProvider.overrideWith((ref) {
            void changed() => ref.invalidateSelf();
            scope.addListener(changed);
            ref.onDispose(() => scope.removeListener(changed));
            return scope.value;
          }),
        if (clipboard != null) secureClipboardProvider.overrideWithValue(clipboard),
        if (terminal != null) terminalServiceProvider.overrideWithValue(terminal),
        if (unlocked) activeProfileProvider.overrideWithValue(backend.profiles.currentProfiles.active),
      ],
      child: const MaterialApp(
        locale: Locale('en'),
        localizationsDelegates: [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: DockerScreen()),
      ),
    ),
  );
  await settle(tester);
  if (unlocked) {
    final container = ProviderScope.containerOf(tester.element(find.byType(DockerScreen)));
    container.read(activeProfileProvider);
    container.read(vaultStatusProvider);
    await settle(tester);
  }
}

Future<void> _connectLocal(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('docker-connect-local')));
  await settle(tester);
}

/// Select all, then copy, with [modifier] held.
Future<void> _copyAllWithKeyboard(WidgetTester tester, LogicalKeyboardKey modifier) async {
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
  await tester.sendKeyUpEvent(modifier);
  await settle(tester);
}

/// Full id of the container row showing [name].
String _id(WidgetTester tester, String name) => tester
    .widget<DockerContainerRow>(find.ancestor(of: find.text(name), matching: find.byType(DockerContainerRow)).first)
    .container
    .id;

void main() {
  testWidgets('image list shows compact names, size and age, and confirms deletion', (tester) async {
    final service = _ObservedDocker();
    final kubernetes = _PodUsageKube();
    const session = DockerSessionInfo(id: 'fixture', hostId: 'local', hostName: 'Test', engineVersion: 'test');
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: DockerImageList(service: service, session: session, kubernetes: kubernetes),
          ),
        ),
      ),
    );
    await settle(tester);
    final name = find.text('registry.example/project/server');
    expect(name, findsOneWidget);
    expect(tester.widget<Text>(name).maxLines, 1);
    expect(find.text('4 wk ago'), findsOneWidget);
    expect(find.text('4.0 MiB'), findsOneWidget);
    await tester.tap(name);
    await settle(tester);
    expect(find.text('sha256:abcd'), findsOneWidget);
    expect(find.textContaining('apps/web-1 · Running'), findsOneWidget);
    expect(kubernetes.pages, [('apps', null, true), ('apps', 'next', true)]);
    expect(kubernetes.disconnected, ['lookup']);
    await tester.tap(find.widgetWithText(GlassButton, 'Delete'));
    await settle(tester);
    await tapKey(tester, 'confirm-cancel');
    expect(service.removed, isEmpty);
    Future<void> remove() async {
      final gesture = await tester.startGesture(
        tester.getCenter(name),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await gesture.up();
      await settle(tester);
      expect(find.text('Details'), findsOneWidget);
      await tester.tap(find.text('Delete image'));
      await settle(tester);
    }

    await remove();
    await tapKey(tester, 'confirm-cancel');
    expect(service.removed, isEmpty);
    await remove();
    await tapKey(tester, 'confirm-ok');
    expect(service.removed, [('fixture', 'sha256:abcd', null)]);
    expect(name, findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('Pod references distinguish immutable content and mutable tags', () {
    final image = DockerImage.fromJson({
      'id': 'sha256:config',
      'tags': ['docker.io/library/nginx:latest'],
      'digests': ['nginx@sha256:manifest'],
    });
    expect(
      matchPodImage(image, {
        'spec': {
          'initContainers': [
            {'image': 'nginx'},
          ],
        },
      }),
      PodImageMatch.tag,
    );
    expect(
      matchPodImage(image, {
        'status': {
          'ephemeralContainerStatuses': [
            {'imageID': 'docker-pullable://nginx@sha256:manifest'},
          ],
        },
      }),
      PodImageMatch.digest,
    );
    expect(
      matchPodImage(image, {
        'spec': {
          'containers': [
            {'image': 'another/nginx:latest'},
          ],
        },
      }),
      isNull,
    );
  });

  testWidgets('SSH container filters distinguish a failed exit from a stopped container', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appServicesProvider.overrideWithValue(backend.services)],
        child: MaterialApp(
          locale: const Locale('en'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
          home: Scaffold(
            body: DockerWorkspace(
              sessionPanel: true,
              onDisconnect: () {},
              service: _UsageDocker(),
              session: const DockerSessionInfo(id: 'test', hostId: 'ssh', hostName: 'Test', engineVersion: 'test'),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    expect(tester.getTopLeft(find.text('worker')).dy, lessThan(tester.getTopLeft(find.text('api')).dy));
    await tapKey(tester, 'docker-panel-sort');
    await tester.tap(find.text('Name A–Z'));
    await settle(tester);
    expect(tester.getTopLeft(find.text('api')).dy, lessThan(tester.getTopLeft(find.text('worker')).dy));
    await tapKey(tester, 'docker-panel-filter');
    await tester.tap(find.text('Failed').last);
    await settle(tester);
    expect(find.text('worker'), findsOneWidget);
    expect(find.text('old'), findsNothing);
    expect(find.text('api'), findsNothing);
  });

  testWidgets('image details show stopped consumers and bulk cleanup deletes only selected unused references', (
    tester,
  ) async {
    final service = _UsageDocker();
    await _pump(tester, service: service);
    await _connectLocal(tester);
    await tapKey(tester, 'docker-view-images');
    await tester.tap(find.text('app:used'));
    await settle(tester);
    expect(find.textContaining('Pod ops/postgres-0', findRichText: true), findsOneWidget);
    final delete = find.widgetWithText(GlassButton, 'Delete');
    expect(tester.widget<GlassButton>(delete).onPressed, isNull);
    await tester.tap(find.text('Close'));
    await settle(tester);
    await tapKey(tester, 'docker-image-filter');
    await tester.tap(find.text('Unused').last);
    await settle(tester);
    expect(find.text('app:used'), findsNothing);
    await tester.tap(find.byTooltip('Select visible unused images'));
    await settle(tester);
    await tester.tap(find.text('Delete selected (2)'));
    await settle(tester);
    await tapKey(tester, 'confirm-cancel');
    expect(service.removed, isEmpty);
    await tester.tap(find.text('Delete selected (2)'));
    await settle(tester);
    await tapKey(tester, 'confirm-ok');
    expect(service.removed.map((v) => v.$2), unorderedEquals(['old', 'older']));
  });

  testWidgets('main engine inventory lists images and networks including empty networks', (tester) async {
    await _pump(tester, service: _ObservedDocker());
    await _connectLocal(tester);
    await tapKey(tester, 'docker-view-images');
    expect(find.text('registry.example/project/server'), findsOneWidget);
    await tapKey(tester, 'docker-view-networks');
    await tester.tap(find.text('test-net'));
    await settle(tester);
    expect(find.textContaining('172.28.0.1'), findsOneWidget);
    expect(find.text('Connected containers (0)'), findsOneWidget);
    await tapKey(tester, 'docker-view-containers');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('cache cleanup confirms the host and reports the actual freed space', (tester) async {
    final service = _ObservedDocker();
    await _pump(tester, service: service);
    await _connectLocal(tester);
    await tapKey(tester, 'docker-view-disk');
    await tapKey(tester, 'docker-usage-cache');
    expect(find.text('Copy sources'), findsOneWidget);
    await enterKey(tester, 'docker-filter-input', 'dependencies');
    expect(find.text('Copy sources'), findsNothing);
    expect(find.text('Build dependencies'), findsOneWidget);
    await enterKey(tester, 'docker-filter-input', '');

    await tapKey(tester, 'docker-cache-clean');
    expect(find.text('Clear build cache on This computer?'), findsOneWidget);
    await tapKey(tester, 'confirm-cancel');
    expect(service.cachePrunes, isEmpty);
    await tapKey(tester, 'docker-cache-clean');
    await tapKey(tester, 'confirm-ok');
    expect(service.cachePrunes, ['docker-session-1']);
    expect(find.textContaining('Space freed: 256'), findsOneWidget);
    expect(find.text('Build dependencies'), findsOneWidget);
    expect(find.text('Copy sources'), findsNothing);
    expect(tester.widget<GlassButton>(find.byKey(const ValueKey('docker-cache-clean'))).onPressed, isNull);
  });
  testWidgets('batch volume removal skips mounted volumes and continues after a conflict', (tester) async {
    final service = _VolumeDocker();
    await _pump(tester, service: service);
    await _connectLocal(tester);
    await tapKey(tester, 'docker-view-volumes');
    expect(tester.widget<Checkbox>(find.byKey(const ValueKey('docker-volume-select-used'))).onChanged, isNull);
    await enterKey(tester, 'docker-filter-input', 'free');
    await tester.tap(find.byTooltip('Select visible unused volumes'));
    await settle(tester);
    expect(find.text('Delete selected (1)'), findsOneWidget);
    await enterKey(tester, 'docker-filter-input', '');
    expect(find.text('Delete selected (1)'), findsNothing);
    await tester.tap(find.byTooltip('Select visible unused volumes'));
    await settle(tester);
    await tester.tap(find.text('Delete selected (2)'));
    await settle(tester);
    expect(find.textContaining('All data in the selected volumes'), findsOneWidget);
    await tapKey(tester, 'confirm-cancel');
    expect(service.attempts, isEmpty);
    await tester.tap(find.text('Delete selected (2)'));
    await settle(tester);
    await tapKey(tester, 'confirm-ok');
    expect(service.attempts, ['busy-now', 'free']);
    expect(find.textContaining('Docker reports that the resource is in use.'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await settle(tester);
    expect(find.text('free'), findsNothing);
    expect(find.text('busy-now'), findsOneWidget);
  });

  testWidgets('disk usage and lifecycle events follow the active engine and filter', (tester) async {
    await _pump(tester, service: _ObservedDocker(), size: const Size(720, 820));
    await _connectLocal(tester);
    await tapKey(tester, 'docker-view-disk');
    expect(find.byKey(const ValueKey('docker-usage-cache')), findsOneWidget);
    expect(find.text('1.0 MiB'), findsOneWidget);
    expect(find.text('—'), findsOneWidget);
    await tapKey(tester, 'docker-view-events');
    expect(find.text('Restarted'), findsOneWidget);
    expect(find.text('Exit code 137'), findsOneWidget);
    await enterKey(tester, 'docker-filter-input', 'worker');
    expect(find.text('shop-worker-1'), findsOneWidget);
    expect(find.text('shop-api-1'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('resource and process cards show the sample and removal is last', (tester) async {
    await _pump(tester, service: _ObservedDocker());
    await _connectLocal(tester);
    await tapKey(tester, 'docker-menu-button-${_id(tester, 'shop-postgres-1')}');
    await tapKey(tester, 'docker-menu-details');
    final resourceCard = find.ancestor(of: find.text('Resource usage'), matching: find.byType(ContentSurface)).first;
    final processCard = find.ancestor(of: find.text('worker'), matching: find.byType(ContentSurface)).first;
    expect(tester.getRect(resourceCard).bottom, lessThan(tester.getRect(processCard).top));
    final remove = tester.getRect(find.byKey(const ValueKey('docker-details-remove')));
    final deploy = tester.getRect(find.byKey(const ValueKey('docker-details-kubernetes')));
    expect(remove.top > deploy.top || remove.left >= deploy.right, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('16,384 ports are bounded in the row and paginated in overview and forwarding', (tester) async {
    await _pump(tester, service: _PortRangeDocker());
    await _connectLocal(tester);
    final row = find.byKey(const ValueKey('docker-container-many-ports'));
    expect(find.descendant(of: row, matching: find.text('49157/tcp')), findsOneWidget);
    expect(find.descendant(of: row, matching: find.text('49158/tcp')), findsNothing);
    expect(find.descendant(of: row, matching: find.text('16384 ports')), findsOneWidget);
    expect(find.byKey(const ValueKey('docker-container-next-container')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('docker-name-many-ports')));
    await settle(tester);

    final overview = find.byKey(const ValueKey('docker-overview'));
    final ports = find.descendant(of: overview, matching: find.byKey(const ValueKey('docker-ports')));
    final next = find.descendant(of: overview, matching: find.byKey(const ValueKey('docker-ports-next')));
    await tester.ensureVisible(next);
    expect(find.descendant(of: ports, matching: find.byType(SelectableText)), findsNWidgets(20));
    expect(find.descendant(of: ports, matching: find.text('49172/tcp')), findsNothing);
    await tester.tap(next);
    await settle(tester);
    expect(find.descendant(of: ports, matching: find.text('49152/tcp')), findsNothing);
    expect(find.descendant(of: ports, matching: find.text('49172/tcp')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('docker-details-forward')));
    await settle(tester);
    final dialog = find.byKey(const ValueKey('docker-forward-dialog'));
    final nextForward = find.descendant(of: dialog, matching: find.byKey(const ValueKey('docker-ports-next')));
    expect(find.descendant(of: dialog, matching: find.byType(ChoiceChip)), findsNWidgets(20));
    await tester.tap(nextForward);
    await settle(tester);
    expect(
      find.descendant(of: dialog, matching: find.byKey(const ValueKey('docker-forward-port-49172'))),
      findsOneWidget,
    );
    final input = find.byKey(const ValueKey('docker-forward-remote'));
    await tester.enterText(input, '65535');
    expect(tester.widget<TextField>(input).controller!.text, '65535');
  });

  testWidgets('without a native Docker service the section says it is unavailable', (tester) async {
    await _pump(tester, available: false);
    expect(find.byKey(const ValueKey('docker-unavailable')), findsOneWidget);
    expect(find.text('Docker is unavailable'), findsOneWidget);
  });

  testWidgets('image lookup runs only when opening the Kubernetes wizard and uses the exact container image ID', (
    tester,
  ) async {
    final service = _DigestDocker(), backend = testBackend();
    await backend.debugSignInDemoAndUnlock();
    await _pump(tester, signedIn: backend, service: service, kubeScope: const KubeScope('profile', true));
    await _connectLocal(tester);
    final id = _id(tester, 'shop-api-1');
    await tester.tap(find.byKey(ValueKey('docker-name-$id')));
    await settle(tester);
    expect(service.lookups, isEmpty);
    await tapKey(tester, 'docker-details-kubernetes');
    final (session, imageId, sourceImage) = service.lookups.single;
    final inspect = await service.inspect(session, id);
    expect(imageId, inspect.inspect['Image']);
    expect(sourceImage, inspect.container.image);
    expect(
      tester.widget<TextField>(find.byKey(const ValueKey('docker-kube-image'))).controller!.text,
      'docker.io/example/shop-api:2.4.1',
    );
    await tapKey(tester, 'docker-kube-pin');
    expect(
      tester.widget<TextField>(find.byKey(const ValueKey('docker-kube-image'))).controller!.text,
      contains('@sha256:'),
    );
    expect(find.text('AI provider'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an unlocked desktop shows WSLc only on Windows', (tester) async {
    final backend = testBackend();
    await backend.debugSignInDemoAndUnlock();
    await _pump(tester, signedIn: backend);
    final launcher = find.byKey(const ValueKey('docker-open-wslc'));
    if (defaultTargetPlatform == TargetPlatform.windows) {
      expect(tester.widget<GlassButton>(launcher).style, GlassButtonStyle.prominent);
    } else {
      expect(launcher, findsNothing);
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS, TargetPlatform.linux}));

  testWidgets('picking a host lists containers grouped by compose project', (tester) async {
    await _pump(tester);
    expect(find.byKey(const ValueKey('docker-host-local')), findsOneWidget);
    expect(find.text('This computer'), findsOneWidget);
    expect(find.text('web-01'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('docker-host-search-input')), 'ci');
    await tester.pump();
    expect(find.text('web-01'), findsNothing);
    expect(find.text('ci-runner'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('docker-host-search-input')), '');
    await tester.pump();

    await _connectLocal(tester);
    expect(find.byKey(const ValueKey('docker-engine-header')), findsOneWidget);
    expect(find.textContaining('Engine 27.3.1'), findsOneWidget);
    expect(find.textContaining('linux/arm64'), findsOneWidget);
    expect(find.textContaining('5 of 8 running'), findsOneWidget);

    // Running compose projects alphabetically, loose containers after them.
    final proxy = tester.getTopLeft(find.byKey(const ValueKey('docker-group-proxy')));
    final shop = tester.getTopLeft(find.byKey(const ValueKey('docker-group-shop')));
    final standalone = tester.getTopLeft(find.byKey(const ValueKey('docker-group-')));
    expect(proxy.dy, lessThan(shop.dy));
    expect(shop.dy, lessThan(standalone.dy));
    expect(tester.widget<Text>(find.byKey(const ValueKey('docker-group-title-'))).data, 'Containers');
    expect(tester.widget<Text>(find.byKey(const ValueKey('docker-group-count-shop'))).data, '4/4 running');
    expect(tester.widget<Text>(find.byKey(const ValueKey('docker-group-count-proxy'))).data, '1/2 running');
    expect(find.text('(web)'), findsOneWidget);
    expect(find.text('0.0.0.0:8080→80/tcp'), findsOneWidget);
    expect(find.text('127.0.0.1:9090→80/tcp'), findsOneWidget);
    final api = _id(tester, 'shop-api-1');
    expect(find.byKey(ValueKey('docker-health-$api')), findsOneWidget);
    expect(find.textContaining(api.substring(0, 12)), findsWidgets);

    // Collapse a group.
    await tester.tap(find.byKey(const ValueKey('docker-group-shop')));
    await settle(tester);
    expect(find.text('shop-web-1'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('docker-group-shop')));
    await settle(tester);
    expect(find.text('shop-web-1'), findsOneWidget);

    // Hide stopped containers and filter by image.
    expect(find.text('proxy-cache-1'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('docker-filter-running')));
    await settle(tester);
    expect(find.text('proxy-cache-1'), findsNothing);
    expect(find.text('backup-once'), findsNothing);
    expect(find.text('queue-worker'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('docker-filter-input')), 'postgres');
    await tester.pump();
    expect(find.text('shop-postgres-1'), findsOneWidget);
    expect(find.text('shop-web-1'), findsNothing);
    expect(find.byKey(const ValueKey('docker-group-proxy')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a permission error explains the docker group and offers the command to copy', (tester) async {
    final service = _Docker();
    await _pump(tester, service: service);
    await tester.tap(find.byKey(const ValueKey('docker-connect-${MockDockerService.permissionDeniedHostId}')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-error-permission')), findsOneWidget);
    expect(find.text('No access to the Docker socket'), findsOneWidget);
    expect(find.textContaining('“docker” group'), findsOneWidget);
    final command = tester.widget<SelectableText>(find.byKey(const ValueKey('docker-permission-command')));
    expect(command.data, startsWith('sudo usermod -aG docker '));
    expect(find.byKey(const ValueKey('docker-permission-copy')), findsOneWidget);
    expect(find.byKey(const ValueKey('docker-engine-header')), findsNothing);
    // Retrying fails the same way and never runs anything on the host.
    await tester.tap(find.byKey(const ValueKey('docker-connect-retry')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-error-permission')), findsOneWidget);
    expect(service.actions, isEmpty);
  });

  testWidgets('other connect failures are explained', (tester) async {
    final service = _ThrowingDocker(const DockerException(DockerFailure.notRunning));
    await _pump(tester, service: service);
    await _connectLocal(tester);
    expect(find.byKey(const ValueKey('docker-error-not-running')), findsOneWidget);
    service.error = const DockerException(DockerFailure.connectionFailed, 'ssh: handshake failed');
    await tester.tap(find.byKey(const ValueKey('docker-connect-retry')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-error-connection')), findsOneWidget);
    expect(find.textContaining('ssh: handshake failed'), findsOneWidget);
  });

  testWidgets('row actions call the service; kill and remove ask first', (tester) async {
    final service = _RemovalDocker();
    await _pump(tester, service: service);
    await _connectLocal(tester);
    final web = _id(tester, 'shop-web-1');
    await tapKey(tester, 'docker-stop-$web');
    expect(service.actions, [(web, DockerAction.stop)]);
    expect(find.byKey(ValueKey('docker-start-$web')), findsOneWidget);

    final cache = _id(tester, 'proxy-cache-1');
    await tapKey(tester, 'docker-menu-button-$cache');
    final menuRemove = find.byKey(const ValueKey('docker-menu-remove'));
    expect(menuRemove.hitTestable(), findsOneWidget);
    expect(
      tester.getTopLeft(menuRemove).dy,
      greaterThan(tester.getTopLeft(find.byKey(const ValueKey('docker-menu-details'))).dy),
    );
    expect(
      tester.getTopLeft(menuRemove).dy,
      lessThan(tester.getTopLeft(find.byKey(const ValueKey('docker-menu-logs'))).dy),
    );
    await tapKey(tester, 'docker-menu-remove');
    expect(find.text('Remove proxy-cache-1?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('confirm-cancel')));
    await settle(tester);
    expect(service.actions.where((a) => a.$2 == DockerAction.remove), isEmpty);
    expect(find.text('proxy-cache-1'), findsOneWidget);

    await tester.tap(find.text('proxy-cache-1'), buttons: kSecondaryMouseButton);
    await settle(tester);
    expect(menuRemove.hitTestable(), findsOneWidget);
    await tapKey(tester, 'docker-menu-remove');
    expect(tester.widget<GlassButton>(find.byKey(const ValueKey('confirm-ok'))).onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey('confirm-ok')));
    await settle(tester);
    expect(service.actions.last, (cache, DockerAction.remove));
    final selection = service.selections.single;
    expect(selection.stopRunning, isFalse);
    expect(selection.volumes, isEmpty);
    expect(selection.networks, isEmpty);
    expect(find.text('proxy-cache-1'), findsNothing);

    final redis = _id(tester, 'shop-redis-1');
    await tapKey(tester, 'docker-menu-button-$redis');
    await tapKey(tester, 'docker-menu-kill');
    expect(find.text('Kill shop-redis-1?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('confirm-ok')));
    await settle(tester);
    expect(service.actions.last, (redis, DockerAction.kill));
    expect(tester.takeException(), isNull);
  });

  testWidgets('container details review stop, protected attachments and a partial cleanup on a narrow screen', (
    tester,
  ) async {
    final service = _RemovalDocker()..partial = true;
    await _pump(tester, service: service, size: const Size(410, 840));
    await _connectLocal(tester);
    final name = find.text('shop-redis-1');
    await tester.ensureVisible(name);
    await tester.tap(name);
    await settle(tester);
    expect(find.byTooltip('Remove container…'), findsOneWidget);
    await tapKey(tester, 'docker-details-remove');
    Finder key(String id) => find.byKey(ValueKey(id));
    expect(find.text('Host files are kept'), findsOneWidget);
    expect(find.text('Used by another container'), findsOneWidget);
    expect(key('docker-remove-volume-shared'), findsNothing);
    expect(key('docker-remove-bind-/home/user'), findsNothing);
    expect(tester.widget<CheckboxListTile>(key('docker-remove-volume-data')).value, isFalse);
    expect(tester.widget<CheckboxListTile>(key('docker-remove-network-nid')).value, isFalse);
    expect(key('docker-remove-volume-warning'), findsNothing);
    await tapKey(tester, 'docker-remove-volume-data');
    expect(key('docker-remove-volume-warning'), findsOneWidget);
    await tapKey(tester, 'docker-remove-volume-data');
    expect(tester.widget<GlassButton>(key('confirm-ok')).onPressed, isNull);
    await tapKey(tester, 'docker-remove-stop');
    await tapKey(tester, 'docker-remove-network-nid');
    await tapKey(tester, 'confirm-ok');
    final selection = service.selections.single;
    expect(selection.confirmName, 'shop-redis-1');
    expect(selection.networks, ['nid']);
    expect(selection.volumes, isEmpty);
    expect(selection.stopRunning, isTrue);
    expect(find.text('Container removed'), findsOneWidget);
    expect(find.text('private-net'), findsOneWidget);
    expect(find.textContaining('Docker reports that the resource is in use.'), findsOneWidget);
    await tapKey(tester, 'docker-removal-result-close');
    expect(find.text('The container no longer exists'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('locking the profile dismisses the removal plan without applying it', (tester) async {
    final scope = ValueNotifier(const DockerScope('profile', true));
    addTearDown(scope.dispose);
    final service = _RemovalDocker();
    await _pump(tester, service: service, scope: scope);
    await _connectLocal(tester);
    final cache = _id(tester, 'proxy-cache-1');
    await tapKey(tester, 'docker-menu-button-$cache');
    await tapKey(tester, 'docker-menu-remove');
    scope.value = const DockerScope('profile', false);
    await settle(tester);
    expect(find.byKey(const ValueKey('confirm-ok')), findsNothing);
    expect(service.selections, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Docker details resize in both directions and keep the list usable', (tester) async {
    await _pump(tester);
    await _connectLocal(tester);
    await tapKey(tester, 'docker-menu-button-${_id(tester, 'shop-postgres-1')}');
    await tapKey(tester, 'docker-menu-details');
    final divider = find.byKey(const ValueKey('docker-details-divider'));
    final details = find.byKey(const ValueKey('docker-container-details'));
    final list = find.byKey(const ValueKey('docker-containers'));
    double width() => tester.getSize(details).width;
    final initial = width();
    await tester.drag(divider, const Offset(-120, 0));
    await settle(tester);
    expect(width(), closeTo(initial + 120, 1));
    await tester.drag(divider, const Offset(2000, 0));
    await settle(tester);
    expect(width(), 360);
    await tester.drag(divider, const Offset(-2000, 0));
    await settle(tester);
    expect(tester.getSize(list).width, greaterThanOrEqualTo(400));
    expect(tester.getRect(list).right, lessThan(tester.getRect(details).left));
    expect(tester.takeException(), isNull);
  });

  testWidgets('details show inspect data, logs with stderr in its own colour, and JSON', (tester) async {
    await _pump(tester);
    await _connectLocal(tester);
    await tester.ensureVisible(find.text('shop-postgres-1'));
    await tester.tap(find.text('shop-postgres-1'));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-container-details')), findsOneWidget);
    expect(find.text('postgres:16'), findsWidgets);
    final overview = find.byKey(const ValueKey('docker-overview'));
    for (final text in ['172.18.0.2', '/var/lib/postgresql/data', 'POSTGRES_PASSWORD=••••••']) {
      final finder = find.textContaining(text);
      await tester.dragUntilVisible(finder, overview, const Offset(0, -150));
      expect(finder, findsOneWidget);
    }
    expect(find.byKey(const ValueKey('docker-mounts')), findsOneWidget);

    // Secrets appear only after the vault passphrase.
    await tapKey(tester, 'docker-env-reveal');
    await tester.enterText(find.byKey(const ValueKey('docker-reveal-passphrase')), 'wrong');
    await tapKey(tester, 'docker-reveal-submit');
    expect(find.text('Wrong vault passphrase.'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('docker-reveal-passphrase')), MockDockerService.demoPassphrase);
    await tapKey(tester, 'docker-reveal-submit');
    expect(find.byKey(const ValueKey('docker-reveal-dialog')), findsNothing);
    expect(find.textContaining('POSTGRES_PASSWORD=demo-postgres-pass'), findsOneWidget);
    await tapKey(tester, 'docker-env-hide');
    expect(find.textContaining('demo-postgres-pass'), findsNothing);

    final api = _id(tester, 'shop-api-1');
    await tapKey(tester, 'docker-logs-$api');
    expect(find.text('shop-api-1'), findsWidgets);
    expect(find.byKey(const ValueKey('docker-log-lines')), findsOneWidget);
    final stdout = tester.widget<Text>(find.text('Starting service…'));
    final stderr = tester.widget<Text>(find.text('deprecation: config key "workers" is ignored'));
    final palette = GlassTokens.of(tester.element(find.byKey(const ValueKey('docker-log-lines')))).palette;
    expect(stderr.style?.color, palette.danger);
    expect(stdout.style?.color, palette.label);

    await tester.enterText(find.byKey(const ValueKey('docker-log-find-input')), 'deprecation');
    await tester.pump();
    expect(find.text('Starting service…'), findsNothing);
    expect(find.text('1 match'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('docker-log-find-input')), '');
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('docker-log-timestamps')));
    await settle(tester);
    expect(find.textContaining('2026-10-21T09:00:00'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('docker-log-clear')));
    await tester.pump();
    expect(find.byKey(const ValueKey('docker-log-lines')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('docker-tab-json')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-inspect-json')), findsOneWidget);
    expect(find.byKey(const ValueKey('docker-json-copy')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('docker-details-close')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-container-details')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'inspect JSON hides secrets until the passphrase; the full JSON is copied as a secret and dropped on lock',
    (tester) async {
      final scope = ValueNotifier(const DockerScope('profile', true));
      final clipboard = _Clipboard();
      await _pump(tester, scope: scope, clipboard: clipboard);
      await _connectLocal(tester);
      await tester.ensureVisible(find.text('shop-redis-1'));
      await tester.tap(find.text('shop-redis-1'));
      await settle(tester);
      // The overview's command line comes from the masked inspect.
      expect(find.textContaining('redis-server --requirepass ••••••'), findsOneWidget);
      expect(find.textContaining('demo-redis-pass'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('docker-tab-json')));
      await settle(tester);
      expect(find.byKey(const ValueKey('docker-json-masked')), findsOneWidget);
      await tester.tap(find.byTooltip('Show full value'));
      await settle(tester);
      String raw() => tester
          .widgetList<SelectableText>(
            find.descendant(
              of: find.byKey(const ValueKey('docker-inspect-json')),
              matching: find.byType(SelectableText),
            ),
          )
          .map((text) => text.data ?? '')
          .join();
      expect(raw(), contains('"--requirepass",\n      "••••••"'));
      expect(raw(), isNot(contains('demo-redis-pass')));
      // The masked JSON is ordinary text.
      await tapKey(tester, 'docker-json-copy');
      expect(clipboard.plain.single, isNot(contains('demo-redis-pass')));

      await tapKey(tester, 'docker-json-reveal');
      expect(find.byKey(const ValueKey('docker-json-reveal-dialog')), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('docker-reveal-passphrase')), 'wrong');
      await tapKey(tester, 'docker-reveal-submit');
      expect(find.text('Wrong vault passphrase.'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('docker-reveal-passphrase')), MockDockerService.demoPassphrase);
      await tapKey(tester, 'docker-reveal-submit');
      expect(find.byKey(const ValueKey('docker-json-hide')), findsOneWidget);
      await tester.tap(find.byTooltip('Show full value'));
      await settle(tester);
      expect(raw(), contains('demo-redis-pass'));
      await tapKey(tester, 'docker-json-copy');
      expect(clipboard.secrets.single, contains('demo-redis-pass'));
      expect(clipboard.plain, hasLength(1));

      // Locking the vault drops the full JSON.
      scope.value = const DockerScope('profile', false);
      await settle(tester);
      expect(find.textContaining('demo-redis-pass'), findsNothing);
    },
  );

  testWidgets('the full JSON is dropped when the card closes or reloads', (tester) async {
    await _pump(tester);
    await _connectLocal(tester);
    await tester.ensureVisible(find.text('shop-api-1'));
    await tester.tap(find.text('shop-api-1'));
    await settle(tester);
    // Overview: the URL password and the token label are masked.
    final overview = find.byKey(const ValueKey('docker-overview'));
    for (final text in ['DATABASE_URL=postgres://shop:••••••@postgres:5432/shop', 'com.example.deploy.token']) {
      final finder = find.textContaining(text);
      await tester.dragUntilVisible(finder, overview, const Offset(0, -150));
      expect(finder, findsWidgets);
    }
    expect(find.textContaining('demo-'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('docker-tab-json')));
    await settle(tester);
    await tapKey(tester, 'docker-json-reveal');
    await tester.enterText(find.byKey(const ValueKey('docker-reveal-passphrase')), MockDockerService.demoPassphrase);
    await tapKey(tester, 'docker-reveal-submit');
    expect(find.byKey(const ValueKey('docker-json-full-view')), findsOneWidget);
    await tapKey(tester, 'docker-details-refresh');
    expect(find.byKey(const ValueKey('docker-json-masked-view')), findsOneWidget);
    expect(find.byKey(const ValueKey('docker-json-reveal')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('docker-details-close')));
    await settle(tester);
    await tester.tap(find.text('shop-api-1'));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('docker-tab-json')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-json-masked-view')), findsOneWidget);
  });

  testWidgets('copied log text with a secret goes to the clipboard as a secret', (tester) async {
    final clipboard = _Clipboard();
    await _pump(tester, clipboard: clipboard);
    await _connectLocal(tester);
    final api = _id(tester, 'shop-api-1');
    await tapKey(tester, 'docker-logs-$api');
    // Logs are shown as they are.
    expect(find.textContaining('postgres://shop:demo-postgres-pass@'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('docker-log-copy')));
    await settle(tester);
    expect(clipboard.secrets.single, contains('demo-postgres-pass'));
    expect(clipboard.plain, isEmpty);

    await tester.enterText(find.byKey(const ValueKey('docker-log-find-input')), 'GET /api');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('docker-log-copy')));
    await settle(tester);
    // Ordinary log text stays out of clipboard history but is not cleared.
    expect(clipboard.private.single, startsWith('GET /api/orders/'));
    expect(clipboard.plain, isEmpty);

    // A selection copied with the keyboard takes the same path.
    await tester.enterText(find.byKey(const ValueKey('docker-log-find-input')), 'connecting');
    await tester.pump();
    await tester.tap(find.textContaining('connecting to'));
    await tester.pump();
    await _copyAllWithKeyboard(tester, LogicalKeyboardKey.controlLeft);
    await settle(tester);
    expect(clipboard.secrets, hasLength(2));
    expect(clipboard.secrets.last, contains('demo-postgres-pass'));
  });

  testWidgets('on macOS Cmd+C on selected log lines takes the secret path too', (tester) async {
    final clipboard = _Clipboard();
    await _pump(tester, clipboard: clipboard);
    await _connectLocal(tester);
    await tapKey(tester, 'docker-logs-${_id(tester, 'shop-api-1')}');
    await tester.tap(find.textContaining('connecting to'));
    await tester.pump();
    await _copyAllWithKeyboard(tester, LogicalKeyboardKey.metaLeft);
    expect(clipboard.secrets.single, contains('demo-postgres-pass'));
    expect(clipboard.plain, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('the first container terminal of a profile says it gives full access, once', (tester) async {
    final terminal = _Terminal();
    await _pump(tester, terminal: terminal);
    await _connectLocal(tester);
    final web = _id(tester, 'shop-web-1');
    await tapKey(tester, 'docker-terminal-$web');
    expect(find.byKey(const ValueKey('docker-terminal-hint')), findsOneWidget);
    expect(
      find.text('The terminal gives full access to the container, including its environment variables.'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('docker-terminal-open')));
    await settle(tester);
    await tapKey(tester, 'docker-terminal-$web');
    expect(find.byKey(const ValueKey('docker-terminal-dialog')), findsOneWidget);
    expect(find.byKey(const ValueKey('docker-terminal-hint')), findsNothing);
  });

  testWidgets('forward dialog is prefilled with the container ports and starts a forward', (tester) async {
    final service = _Docker();
    await _pump(tester, service: service);
    await _connectLocal(tester);
    final postgres = _id(tester, 'shop-postgres-1');
    await tapKey(tester, 'docker-menu-button-$postgres');
    await tapKey(tester, 'docker-menu-forward');
    expect(find.byKey(const ValueKey('docker-forward-dialog')), findsOneWidget);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('docker-forward-remote'))).controller!.text, '5432');
    expect(tester.widget<TextField>(find.byKey(const ValueKey('docker-forward-local'))).controller!.text, '0');
    expect(find.byKey(const ValueKey('docker-forward-port-5432')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('docker-forward-local')), '15432');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('docker-forward-start')));
    await settle(tester);
    expect(service.forwardsStarted, [(containerId: postgres, remotePort: 5432, localPort: 15432)]);
    expect(find.text('127.0.0.1:15432'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('docker-forward-done')));
    await settle(tester);

    // The shared right panel (with the Kubernetes forwards) opens.
    final container = ProviderScope.containerOf(tester.element(find.byType(DockerScreen)));
    expect(container.read(workspaceToolsProvider).selected, WorkspaceTool.forwards);
    expect((await service.forwards()).single.containerName, 'shop-postgres-1');
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('the shared forwards panel lists and stops Docker forwards', (tester) async {
    final service = _Docker();
    final session = await service.connect(DockerHost.localId);
    final container = (await service.containers(session.id)).firstWhere((c) => c.name == 'shop-postgres-1');
    final forward = await service.startForward(session.id, container.id, remotePort: 5432);
    final backend = testBackend();
    addTearDown(backend.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appServicesProvider.overrideWithValue(backend.services),
          dockerServiceProvider.overrideWithValue(service),
          dockerScopeProvider.overrideWithValue(const DockerScope('profile', true)),
        ],
        child: const MaterialApp(
          locale: Locale('en'),
          localizationsDelegates: [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: WorkspaceForwardsPanel()),
        ),
      ),
    );
    await settle(tester);
    expect(find.text('Docker'), findsOneWidget);
    expect(find.text('→ shop-postgres-1:5432'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('docker-forward-stop-${forward.id}')));
    await settle(tester);
    expect(await service.forwards(), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('terminal asks for the shell and opens a container terminal tab', (tester) async {
    final terminal = _Terminal();
    await _pump(tester, terminal: terminal);
    await _connectLocal(tester);
    final web = _id(tester, 'shop-web-1');
    await tapKey(tester, 'docker-terminal-$web');
    expect(find.byKey(const ValueKey('docker-terminal-dialog')), findsOneWidget);
    expect(find.text('Detect automatically (bash, ash or sh)'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('docker-terminal-shell')));
    await settle(tester);
    await tester.tap(find.text('/bin/bash').last);
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('docker-terminal-open')));
    await settle(tester);
    expect(terminal.targets, hasLength(1));
    final target = terminal.targets.single;
    expect(target.containerId, web);
    expect(target.containerName, 'shop-web-1');
    expect(target.command, ['/bin/bash']);
    expect(target.sessionId, isNotEmpty);
    expect(find.byKey(const ValueKey('docker-terminal-dialog')), findsNothing);

    // The default is the auto-detect marker.
    await tapKey(tester, 'docker-terminal-$web');
    await tester.tap(find.byKey(const ValueKey('docker-terminal-open')));
    await settle(tester);
    expect(terminal.targets.last.command, [dockerAutoShell]);
  });

  testWidgets('narrow layout pushes details and forwards without overflow', (tester) async {
    await _pump(tester, size: const Size(390, 844));
    expect(tester.takeException(), isNull);
    await _connectLocal(tester);
    expect(tester.takeException(), isNull);
    await tester.dragUntilVisible(
      find.text('shop-web-1'),
      find.byKey(const ValueKey('docker-containers')),
      const Offset(0, -200),
    );
    await settle(tester);
    await tester.tap(find.text('shop-web-1'));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-container-details')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('docker-tab-logs')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-log-lines')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('docker-details-close')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-container-details')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('docker-forwards-toggle')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-forwards-panel')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('docker-forwards-close')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-forwards-panel')), findsNothing);
    // Scroll through the whole list.
    await tester.drag(find.byKey(const ValueKey('docker-containers')), const Offset(0, -2000));
    await settle(tester);
    expect(tester.takeException(), isNull);
  });

  group('host paths open the folder', () {
    const nginx = '/srv/shop/nginx.conf';
    const shopVolume = '/var/lib/docker/volumes/shop_data/_data';

    Future<void> openWebDetails(WidgetTester tester) async {
      await tester.ensureVisible(find.text('shop-web-1'));
      await tester.tap(find.text('shop-web-1'));
      await settle(tester);
      await tester.dragUntilVisible(
        find.byKey(const ValueKey('docker-mounts')),
        find.byKey(const ValueKey('docker-overview')),
        const Offset(0, -150),
      );
      await settle(tester);
    }

    SftpState sftp(WidgetTester tester) =>
        ProviderScope.containerOf(tester.element(find.byType(DockerScreen))).read(sftpControllerProvider);

    testWidgets('SSH: a bind file opens its folder in SFTP of that host with the file selected; a volume its '
        'mount point, unreadable folders say permission denied', (tester) async {
      final backend = testBackend();
      await backend.debugSignInDemoAndUnlock();
      final host = backend.inventory.currentHosts.firstWhere((h) => h.name == 'prod-web-1');
      await _pump(tester, service: _SshDocker(host.id.value), signedIn: backend);
      await tapKey(tester, 'docker-connect-${host.id.value}');
      await openWebDetails(tester);

      final link = find.byKey(const ValueKey('docker-path-$nginx'));
      expect(link, findsOneWidget);
      expect(find.byTooltip('Open in SFTP'), findsWidgets);
      await tester.tap(link);
      await settle(tester);
      var state = sftp(tester);
      expect(state.host?.id, host.id);
      expect(state.remotePath, '/srv/shop', reason: 'a file opens its parent folder');
      expect(state.selection, {nginx});

      // Volumes view: the mount point, in the same SFTP session.
      final session = state.session;
      await tapKey(tester, 'docker-view-volumes');
      await tapKey(tester, 'docker-path-$shopVolume');
      state = sftp(tester);
      expect(state.session, session);
      expect(state.remotePath, shopVolume);
      expect(state.currentFailure?.code, AppErrorCode.forbidden, reason: '/var/lib/docker is root-only (710)');
      expect(tester.takeException(), isNull);
    });

    testWidgets('local Docker Desktop: volumes are not clickable and say why; binds reveal in Finder', (tester) async {
      await _pump(tester);
      await _connectLocal(tester);
      await openWebDetails(tester);
      expect(find.byKey(const ValueKey('docker-path-$nginx')), findsOneWidget);
      expect(find.byTooltip('Show in Finder'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('docker-details-close')));
      await settle(tester);

      await tapKey(tester, 'docker-view-volumes');
      expect(find.byKey(const ValueKey('docker-path-$shopVolume')), findsNothing);
      final disabled = find.byKey(const ValueKey('docker-path-disabled-$shopVolume'));
      expect(disabled, findsOneWidget);
      final tooltip = tester.widget<Tooltip>(find.ancestor(of: disabled, matching: find.byType(Tooltip)).first);
      expect(tooltip.message, contains('Docker virtual machine'));
      await tester.tap(disabled);
      await settle(tester);
      expect(sftp(tester).host, isNull, reason: 'nothing is opened');
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('local Docker on Linux: volume mount points are real local folders', (tester) async {
      await _pump(tester);
      await _connectLocal(tester);
      await tapKey(tester, 'docker-view-volumes');
      expect(find.byKey(const ValueKey('docker-path-$shopVolume')), findsOneWidget);
      expect(find.byKey(const ValueKey('docker-path-disabled-$shopVolume')), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    test('Docker Desktop bind sources map to paths on this computer', () {
      expect(dockerLocalPath('/host_mnt/Users/me/app'), '/Users/me/app');
      expect(dockerLocalPath('/run/desktop/mnt/host/c/Users/me/app', windows: true), r'C:\Users\me\app');
      expect(dockerLocalPath('/opt/x/postgres-init.sql', windows: false), '/opt/x/postgres-init.sql');
      // Bundles are revealed in Finder, never opened (`open` would launch them).
      expect(macOSRevealsInstead('/Users/me/Downloads/Tool.app'), isTrue);
      expect(macOSRevealsInstead('/Users/me/Downloads/Run.workflow/'), isTrue);
      expect(macOSRevealsInstead('/Users/me/app'), isFalse);
      expect(macOSRevealsInstead('/Users/me/.config'), isFalse);
    });
  });

  testWidgets('disconnecting returns to the host picker', (tester) async {
    await _pump(tester);
    await _connectLocal(tester);
    await tester.tap(find.byKey(const ValueKey('docker-disconnect')));
    await settle(tester);
    expect(find.byKey(const ValueKey('docker-host-local')), findsOneWidget);
  });

  testWidgets('the sidebar opens the Docker section of the app', (tester) async {
    final backend = testBackend();
    addTearDown(backend.dispose);
    await backend.debugSignInDemoAndUnlock();
    await pumpApp(tester, backend);
    await tapKey(tester, 'nav-docker');
    expect(find.byType(DockerScreen), findsOneWidget);
    await _connectLocal(tester);
    expect(find.text('shop-web-1'), findsOneWidget);
    await tapKey(tester, 'nav-hosts');
    await tapKey(tester, 'nav-docker');
    // The engine session survives switching sections.
    expect(find.byKey(const ValueKey('docker-engine-header')), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  group('formatting', () {
    test('ports show the published binding', () {
      expect(
        formatDockerPort(const DockerPort(privatePort: 80, publicPort: 8080, protocol: 'tcp', ip: '0.0.0.0')),
        '0.0.0.0:8080→80/tcp',
      );
      expect(formatDockerPort(const DockerPort(privatePort: 53, protocol: 'udp')), '53/udp');
      expect(
        formatDockerPort(const DockerPort(privatePort: 80, publicPort: 80, protocol: 'tcp', ip: '::')),
        '[::]:80→80/tcp',
      );
    });

    testWidgets('volumes view lists volumes with the containers using them', (tester) async {
      await _pump(tester);
      await _connectLocal(tester);
      await tapKey(tester, 'docker-view-volumes');
      expect(find.byKey(const ValueKey('docker-volumes')), findsOneWidget);
      expect(find.text('shop_data'), findsOneWidget);
      expect(find.text('orphaned-cache'), findsOneWidget);
      expect(find.text('not used'), findsOneWidget);
      expect(find.byKey(const ValueKey('docker-state-filter')), findsNothing);
      await tapKey(tester, 'docker-view-containers');
      expect(find.byKey(const ValueKey('docker-state-filter')), findsOneWidget);
    });

    test('groups sort projects and keep standalone containers last', () {
      DockerContainer c(String name, {String? project, DockerContainerState state = DockerContainerState.running}) =>
          DockerContainer(id: name, name: name, image: 'img', state: state, composeProject: project);
      final groups = groupDockerContainers([
        c('solo'),
        c('b1', project: 'beta'),
        c('a1', project: 'alpha', state: DockerContainerState.exited),
        c('a2', project: 'alpha'),
      ]);
      expect(groups.map((g) => g.project), ['alpha', 'beta', null]);
      expect((groups.first.running, groups.first.total), (1, 2));
      final running = groupDockerContainers([
        c('a1', project: 'alpha', state: DockerContainerState.exited),
      ], filter: DockerStateFilter.running);
      expect(running, isEmpty);
    });

    test('running groups and containers come first, stopped ones last', () {
      DockerContainer c(String name, {String? project, DockerContainerState state = DockerContainerState.running}) =>
          DockerContainer(id: name, name: name, image: 'img', state: state, composeProject: project);
      final groups = groupDockerContainers([
        c('z-old', project: 'archive', state: DockerContainerState.exited),
        c('solo-stopped', state: DockerContainerState.exited),
        c('solo-up'),
        c('b-stopped', project: 'shop', state: DockerContainerState.exited),
        c('a-up', project: 'shop'),
      ]);
      expect(groups.map((g) => g.project), ['shop', null, 'archive']);
      expect(groups.first.containers.map((c) => c.name), ['a-up', 'b-stopped']);
      expect(groups[1].containers.map((c) => c.name), ['solo-up', 'solo-stopped']);
      final stopped = groupDockerContainers([
        c('up', project: 'shop'),
        c('down', project: 'shop', state: DockerContainerState.exited),
      ], filter: DockerStateFilter.stopped);
      expect(stopped.single.containers.map((c) => c.name), ['down']);
    });
  });
}

class _ThrowingDocker extends MockDockerService {
  _ThrowingDocker(this.error);
  DockerException error;
  @override
  Future<DockerSessionInfo> connect(String hostId) async => throw error;
}
