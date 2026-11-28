import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:consolecrypt/core/bridge/mapping.dart';
import 'package:consolecrypt/core/bridge/rust_account.dart';
import 'package:consolecrypt/core/models/credential.dart';
import 'package:consolecrypt/core/models/step_up.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/docker/docker_service.dart';
import 'package:consolecrypt/src/rust/api/docker.dart' as native;

/// Docker engines through the native core: the local socket or a saved SSH
/// host's engine socket. Logs are polled in batches.
final class RustDockerService implements DockerService, DockerObservationService {
  @override
  Future<DockerJson> telemetry(String sessionId, String containerId) async =>
      _decodeInspect(await guard(() => native.dockerTelemetry(sessionId: sessionId, container: containerId)));
  @override
  Future<DockerJson> diskUsage(String sessionId) async =>
      _decodeInspect(await guard(() => native.dockerDiskUsage(sessionId: sessionId)));
  @override
  Future<DockerJson> buildCache(String sessionId) async =>
      _decodeLargeReply(await guard(() => native.dockerBuildCache(sessionId: sessionId)), _decodeInspect);
  @override
  Future<int> pruneBuildCache(String sessionId) => guard(() => native.dockerPruneBuildCache(sessionId: sessionId));
  @override
  Future<bool> removeVolume(String sessionId, DockerVolume volume) =>
      guard(() => native.dockerRemoveVolume(sessionId: sessionId, name: volume.name, identity: volume.identity));
  @override
  Future<List<DockerJson>> recentEvents(String sessionId) async =>
      _decodeLargeReply(await guard(() => native.dockerRecentEvents(sessionId: sessionId)), _decodeRows);
  @override
  Future<List<DockerJson>> networks(String sessionId) async =>
      _decodeLargeReply(await guard(() => native.dockerNetworks(sessionId: sessionId)), _decodeRows);
  static List<DockerJson> _decodeRows(String wire) => (jsonDecode(wire) as List).cast<DockerJson>();

  @override
  Future<List<DockerImage>> images(String sessionId) async =>
      _decodeLargeReply(await guard(() => native.dockerImages(sessionId: sessionId)), _decodeImages);

  static List<DockerImage> _decodeImages(String wire) =>
      (jsonDecode(wire) as List).cast<DockerJson>().map(DockerImage.fromJson).toList();

  @override
  Future<bool> removeImage(String sessionId, String id, {String? tag}) =>
      guard(() => native.dockerRemoveImage(sessionId: sessionId, imageId: id, tag: tag));

  @override
  Future<List<DockerHost>> hosts() async => [
    for (final host in (jsonDecode(await guard(native.dockerHosts)) as List).cast<DockerJson>())
      DockerHost.fromJson(host),
  ];

  @override
  Future<DockerSessionInfo> connect(String hostId) async {
    final json = jsonDecode(await guard(() => native.dockerConnect(hostId: hostId))) as DockerJson;
    if (json['outcome'] == 'connected') return DockerSessionInfo.fromJson(json);
    throw DockerException(switch (json['failure']) {
      'permission_denied' => DockerFailure.permissionDenied,
      'not_running' => DockerFailure.notRunning,
      'connection_failed' => DockerFailure.connectionFailed,
      _ => DockerFailure.other,
    }, json['detail'] as String? ?? '');
  }

  @override
  Future<void> disconnect(String sessionId) => guard(() => native.dockerDisconnect(sessionId: sessionId));

  @override
  Future<List<DockerContainer>> containers(String sessionId, {bool all = true}) async {
    final wire = await guard(() => native.dockerContainers(sessionId: sessionId, all: all));
    return _decodeLargeReply(wire, _decodeContainers);
  }

  static List<DockerContainer> _decodeContainers(String wire) => [
    for (final item in (jsonDecode(wire) as List).cast<DockerJson>()) DockerContainer.fromJson(item),
  ];

  static DockerJson _decodeInspect(String wire) => jsonDecode(wire) as DockerJson;

  static Future<T> _decodeLargeReply<T>(String wire, T Function(String) decode) async =>
      wire.length < 64 * 1024 ? decode(wire) : Isolate.run(() => decode(wire));

  @override
  Future<DockerContainerDetail> inspect(String sessionId, String containerId) async {
    final wire = await guard(() => native.dockerInspect(sessionId: sessionId, container: containerId));
    final inspect = await _decodeLargeReply(wire, _decodeInspect);
    final listed = (await containers(sessionId)).where((c) => c.id == containerId || c.name == containerId);
    final container =
        listed.firstOrNull ??
        DockerContainer(
          id: inspect['Id'] as String? ?? containerId,
          name: (inspect['Name'] as String? ?? containerId).replaceFirst('/', ''),
          image: (inspect['Config'] as Map?)?['Image'] as String? ?? '',
          state: DockerContainerState.unknown,
        );
    return DockerContainerDetail(container: container, inspect: inspect);
  }

  @override
  Future<String> publishImage(
    String sessionId,
    String imageId,
    Credential credential,
    String repository,
    String tag, {
    DockerBuildContext? build,
  }) => guard(
    () => native.dockerPublishImage(
      sessionId: sessionId,
      imageId: imageId,
      credentialId: credential.id.value,
      buildJson: build == null ? null : jsonEncode({'directory': build.directory, 'platforms': build.platforms}),
      repository: repository,
      tag: tag,
    ),
  );

  @override
  Future<List<String>> imageRepoDigests(String sessionId, String imageId, String sourceImage) =>
      guard(() => native.dockerImageRepoDigests(sessionId: sessionId, imageId: imageId, sourceImage: sourceImage));

  @override
  Future<DockerJson> revealInspect(String sessionId, String containerId, StepUpProof proof) async {
    try {
      final json = await withStepUp(
        proof,
        (passphrase, token) => guard(
          () => native.dockerInspectReveal(
            sessionId: sessionId,
            container: containerId,
            passphrase: passphrase,
            presenceToken: token,
          ),
        ),
      );
      return jsonDecode(json) as DockerJson;
    } on AppException catch (error) {
      if (error.code == AppErrorCode.wrongPassphrase) throw const DockerWrongPassphrase();
      rethrow;
    }
  }

  @override
  bool containsSecret(String text) => native.dockerContainsSecret(text: text);

  @override
  Future<void> action(String sessionId, String containerId, DockerAction action) =>
      guard(() => native.dockerAction(sessionId: sessionId, container: containerId, action: action.name));

  @override
  Future<DockerRemovalPlan> removalPlan(String sessionId, String containerId) async {
    final wire = await guard(() => native.dockerRemovalPlan(sessionId: sessionId, container: containerId));
    return DockerRemovalPlan.fromJson(decodeObject(wire));
  }

  @override
  Future<DockerRemovalResult> removeWithCleanup(
    String sessionId,
    String containerId,
    DockerRemovalSelection selection,
  ) async {
    final wire = await guard(
      () => native.dockerRemoveWithCleanup(
        sessionId: sessionId,
        container: containerId,
        selectionJson: jsonEncode(selection.toJson()),
      ),
    );
    return DockerRemovalResult.fromJson(decodeObject(wire));
  }

  @override
  Stream<List<DockerLogLine>> logs(
    String sessionId,
    String containerId, {
    int tail = 500,
    bool follow = true,
    bool timestamps = false,
  }) {
    String? stream;
    var cancelled = false;
    late final StreamController<List<DockerLogLine>> controller;
    Future<void> run() async {
      try {
        stream = await guard(
          () => native.dockerLogsStart(
            sessionId: sessionId,
            container: containerId,
            tail: tail,
            follow: follow,
            timestamps: timestamps,
          ),
        );
        while (!cancelled) {
          final batch = jsonDecode(await guard(() => native.dockerLogsPoll(streamId: stream!, waitMs: 1000)));
          if (batch == null) break;
          final lines = [for (final line in (batch as List).cast<DockerJson>()) DockerLogLine.fromJson(line)];
          if (lines.isNotEmpty && !cancelled) controller.add(lines);
        }
      } on AppException catch (error, stack) {
        if (!cancelled) controller.addError(error, stack);
      } finally {
        if (!controller.isClosed) await controller.close();
      }
    }

    controller = StreamController<List<DockerLogLine>>(
      onListen: () => unawaited(run()),
      onCancel: () async {
        cancelled = true;
        final id = stream;
        if (id != null) {
          try {
            await native.dockerLogsStop(streamId: id);
          } catch (_) {}
        }
      },
    );
    return controller.stream;
  }

  @override
  Future<List<DockerVolume>> volumes(String sessionId) async => [
    for (final item
        in (jsonDecode(await guard(() => native.dockerVolumes(sessionId: sessionId))) as List).cast<DockerJson>())
      DockerVolume.fromJson(item),
  ];

  @override
  Future<List<String>> revealEnvironment(String sessionId, String containerId, StepUpProof proof) async {
    try {
      final json = await withStepUp(
        proof,
        (passphrase, token) => guard(
          () => native.dockerRevealEnvironment(
            sessionId: sessionId,
            container: containerId,
            passphrase: passphrase,
            presenceToken: token,
          ),
        ),
      );
      return (jsonDecode(json) as List).cast<String>();
    } on AppException catch (error) {
      if (error.code == AppErrorCode.wrongPassphrase) throw const DockerWrongPassphrase();
      rethrow;
    }
  }

  @override
  Future<DockerComposeProject> composeProject(String sessionId, String project) async {
    try {
      final json = await guard(() => native.dockerComposeProject(sessionId: sessionId, project: project));
      return DockerComposeProject.fromJson(jsonDecode(json) as DockerJson);
    } on AppException catch (error) {
      final failure = switch (error.args['rule']) {
        'compose_project_not_found' => DockerComposeFailure.projectGone,
        'compose_files_unknown' || 'compose_files_invalid' => DockerComposeFailure.filesUnknown,
        _ => null,
      };
      if (failure != null) throw DockerComposeException(failure);
      rethrow;
    }
  }

  @override
  Future<DockerComposeProject?> composeReveal(String sessionId, String project, String grant) async {
    final json = jsonDecode(
      await guard(() => native.dockerComposeReveal(sessionId: sessionId, project: project, grant: grant)),
    );
    return json == null ? null : DockerComposeProject.fromJson(json as DockerJson);
  }

  @override
  Future<String> composeUnlock(String sessionId, String project, StepUpProof proof) async {
    try {
      return await withStepUp(
        proof,
        (passphrase, token) => guard(
          () => native.dockerComposeUnlock(
            sessionId: sessionId,
            project: project,
            passphrase: passphrase,
            presenceToken: token,
          ),
        ),
      );
    } on AppException catch (error) {
      if (error.code == AppErrorCode.wrongPassphrase) throw const DockerWrongPassphrase();
      rethrow;
    }
  }

  @override
  Future<DockerComposeSaveResult> composeSave(
    String sessionId,
    String project,
    String grant,
    List<DockerComposeEdit> edits, {
    bool apply = true,
    bool allowSharedDirs = false,
  }) async {
    // The edited texts travel as one UTF-8 buffer that is zeroed here and
    // in the core.
    final payload = Uint8List.fromList(
      utf8.encode(
        jsonEncode([
          for (final edit in edits) {'path': edit.path, 'content': edit.content.expose(), 'digest': edit.digest},
        ]),
      ),
    );
    for (final edit in edits) {
      edit.content.wipe();
    }
    try {
      final json = await guard(
        () => native.dockerComposeSave(
          sessionId: sessionId,
          project: project,
          grant: grant,
          edits: payload,
          apply: apply,
          allowSharedDirs: allowSharedDirs,
        ),
      );
      return dockerComposeSaveResultFromJson(jsonDecode(json) as DockerJson);
    } finally {
      payload.fillRange(0, payload.length, 0);
    }
  }

  @override
  Stream<DockerComposeJobUpdate> composeJob(String jobId) async* {
    while (true) {
      final update = DockerComposeJobUpdate.fromJson(
        jsonDecode(await guard(() => native.dockerComposeJobPoll(jobId: jobId, waitMs: 1000))) as DockerJson,
      );
      if (update.lines.isNotEmpty || update.done) yield update;
      if (update.done) return;
    }
  }

  @override
  Future<DockerForward> startForward(
    String sessionId,
    String containerId, {
    required int remotePort,
    int localPort = 0,
  }) async => DockerForward.fromJson(
    jsonDecode(
      await guard(
        () => native.dockerForwardStart(
          sessionId: sessionId,
          container: containerId,
          remotePort: remotePort,
          localPort: localPort,
        ),
      ),
    ) as DockerJson,
  );

  @override
  Future<List<DockerForward>> forwards() async => [
    for (final item in (jsonDecode(await guard(native.dockerForwards)) as List).cast<DockerJson>())
      DockerForward.fromJson(item),
  ];

  @override
  Future<void> stopForward(String forwardId) => guard(() => native.dockerForwardStop(forwardId: forwardId));
}
