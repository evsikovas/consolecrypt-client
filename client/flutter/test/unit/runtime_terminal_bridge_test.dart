import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/core/bridge/rust_backend.dart';
import 'package:consolecrypt/core/bridge/rust_sessions.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/services/session_agent_service.dart';
import 'package:consolecrypt/src/rust/api/app.dart';
import 'package:consolecrypt/src/rust/api/ssh.dart';
import 'package:consolecrypt/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late _Native api;
  late RustBackend backend;
  late RustTerminalService service;
  setUp(() {
    api = _Native();
    RustLib.initMock(api: api);
    backend = RustBackend(
      const CoreInfo(dataDir: '/unused', platform: 'macos', coreVersion: 'test', alreadyInitialized: false),
    );
    service = RustTerminalService(backend);
  });
  tearDown(() async {
    await api.frames.close();
    await backend.dispose();
    RustLib.dispose();
  });

  test('approved kubectl installer adopts native output and closes without event listener', () async {
    const size = TerminalSize(100, 30, pixelWidth: 800, pixelHeight: 480);
    final attached = await service.attachRuntime('approved-installer', size: size);
    expect((attached.target as LocalTerminalTarget).profile.id, 'kubectl-install');
    expect(api.resized, [('approved-installer', size)]);
    final output = attached.handle.output.first;
    api.frames.add(
      TerminalFrame(kind: TerminalFrameKind.data, data: Uint8List.fromList(utf8.encode('Installing kubectl'))),
    );
    expect(utf8.decode(await output), 'Installing kubectl');
    await service.close(attached.handle.id).timeout(const Duration(seconds: 1));
    expect(api.closed, ['approved-installer']);
  });

  test('workspace CLI access reaches native code without an open terminal', () async {
    const workspace = SessionAgentService.workspace;
    final info = await service.sessionAgentAction(workspace, 'profile_info');
    expect(info, isEmpty);
    await service.sessionAgentAction(workspace, 'profile_create', {'level': 'read', 'minutes': 15});
    await service.sessionAgentAction(workspace, 'profile_revoke', {'profile': 'test'});
    expect(api.agentCalls, [
      {'terminalId': 'workspace', 'action': 'profile_info'},
      {'terminalId': 'workspace', 'level': 'read', 'minutes': 15, 'action': 'profile_create'},
      {'terminalId': 'workspace', 'profile': 'test', 'action': 'profile_revoke'},
    ]);
  });

  test('closed SSH sessions and the standalone terminal cannot use the workspace route', () async {
    await expectLater(
      service.sessionAgentAction(const TerminalSessionId('closed'), 'probe'),
      throwsA(isA<AppException>()),
    );
    await expectLater(
      RustTerminalService.localOnly(null).sessionAgentAction(SessionAgentService.workspace, 'profile_info'),
      throwsA(isA<AppException>()),
    );
    expect(api.agentCalls, isEmpty);
  });

  test('unapproved runtime profile is not resized or attached', () async {
    api.profile = 'arbitrary-command';
    await expectLater(service.attachRuntime('other'), throwsA(isA<AppException>()));
    expect(api.resized, isEmpty);
    expect(api.attached, isEmpty);
  });
}

class _Native implements RustLibApi {
  // Closed by test teardown after the service has revoked its attachment.
  // ignore: close_sinks
  final frames = StreamController<TerminalFrame>.broadcast();
  final resized = <(String, TerminalSize)>[];
  final closed = <String>[];
  final attached = <String>[];
  String profile = 'kubectl-install';
  final agentCalls = <Map<String, dynamic>>[];

  @override
  Future<String> crateApiSshTerminalSessionAgent({required String terminalId, required String requestJson}) async {
    agentCalls.add({'terminalId': terminalId, ...jsonDecode(requestJson) as Map<String, dynamic>});
    return '{}';
  }

  @override
  Future<String> crateApiSshTerminalInfo({required String terminalId}) async => jsonEncode({
    'title': 'kubectl · brew',
    'target': {'kind': 'local', 'profile_id': profile, 'shell': '/opt/homebrew/bin/brew'},
  });
  @override
  Future<void> crateApiSshTerminalResize({
    required String terminalId,
    required int cols,
    required int rows,
    required int pixelWidth,
    required int pixelHeight,
  }) async {
    resized.add((terminalId, TerminalSize(cols, rows, pixelWidth: pixelWidth, pixelHeight: pixelHeight)));
  }

  @override
  Stream<TerminalFrame> crateApiSshTerminalAttach({required String terminalId}) {
    attached.add(terminalId);
    return frames.stream;
  }

  @override
  Future<void> crateApiSshTerminalClose({required String terminalId}) async {
    closed.add(terminalId);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected bridge call: ${invocation.memberName}');
}
