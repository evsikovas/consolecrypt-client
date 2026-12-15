import 'package:consolecrypt/l10n/app_localizations_ru.dart';
import 'package:consolecrypt/wslc/app/desk_controller.dart';
import 'package:consolecrypt/wslc/src/rust/api/desk.dart';
import 'package:consolecrypt/wslc/src/rust/models.dart';
import 'package:flutter_test/flutter_test.dart';

/// Minimal runtime with a single event on the first poll.
class EventsApi implements WslcApi {
  EventsApi({this.imagePrune = false});

  final bool imagePrune;
  int containerReads = 0;
  int imageReads = 0;
  bool sent = false;

  @override
  Future<RuntimeInfo> probeRuntime({String? cliPath}) async => RuntimeInfo(
    cliPath: r'C:\Program Files\WSL\wslc.exe',
    cliVersion: imagePrune ? 'wslc 3.1.0.0' : 'wslc 3.0.3.0',
    versionSupported: true,
    versionVerified: !imagePrune,
    readable: true,
  );

  @override
  Future<List<ContainerSummary>> listContainers() async {
    containerReads++;
    return [
      ContainerSummary(
        id: 'a' * 64,
        name: 'web',
        state: containerReads > 1 ? ContainerState.running : ContainerState.exited,
      ),
    ];
  }

  @override
  Future<List<ImageSummary>> listImages() async {
    imageReads++;
    return const [];
  }

  @override
  Future<List<VolumeSummary>> listVolumes() async => const [];

  @override
  Future<List<NetworkSummary>> listNetworks() async => const [];

  @override
  Future<void> startEvents() async {}

  @override
  Future<EventBatch> takeEvents() async {
    final events = sent
        ? const <DeskEvent>[]
        : [
            if (imagePrune)
              const DeskEvent(kind: 'image', action: 'prune', id: '', time: 1)
            else
              DeskEvent(kind: 'container', action: 'start', id: 'a' * 64, name: 'web', time: 1),
          ];
    sent = true;
    return EventBatch(events: events, running: true);
  }

  @override
  Future<List<ContainerStats>> containerStats() async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('WSLc 3.1 image prune refreshes only images without a resource ID', () async {
    final api = EventsApi(imagePrune: true);
    final controller = DeskController(api: api, l10n: AppLocalizationsRu());
    addTearDown(controller.dispose);
    await controller.connect(null);
    expect(api.imageReads, 1);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(controller.eventsLive, isTrue);
    expect(api.imageReads, 2);
    expect(api.containerReads, 1);
  });

  test('an event re-reads only the affected section and goes live', () async {
    final api = EventsApi();
    final controller = DeskController(api: api, l10n: AppLocalizationsRu());
    final received = <DeskEvent>[];
    controller.events.listen(received.add);
    await controller.connect(null);
    expect(api.containerReads, 1);
    expect(api.imageReads, 1);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(controller.eventsLive, isTrue);
    expect(received.single.action, 'start');
    expect(api.containerReads, 2);
    expect(api.imageReads, 1, reason: 'a container start does not touch images');
    expect(controller.containers.single.state, ContainerState.running);
    controller.dispose();
  });
}
