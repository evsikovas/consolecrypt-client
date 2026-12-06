import 'package:consolecrypt/core/models/models.dart';

abstract interface class SessionAgentService {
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
