import 'package:consolecrypt/core/models/models.dart';

abstract interface class SessionAgentService {
  /// Workspace profile operations have no parent SSH tab. The native handler
  /// checks the unlocked vault and validates the scope of each operation.
  static const workspace = TerminalSessionId('workspace');

  Future<Map<String, dynamic>> sessionAgentAction(
    TerminalSessionId parent,
    String action, [
    Map<String, Object> fields = const {},
  ]);
  Future<({TerminalSessionHandle handle, String wire})> attachAgentSession(
    TerminalSessionId parent,
    String session, {
    required bool large,
  });
}
