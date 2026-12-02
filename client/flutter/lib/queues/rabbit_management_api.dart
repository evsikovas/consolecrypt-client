import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/src/rust/api/queues.dart' as native;
import 'package:flutter_riverpod/flutter_riverpod.dart';

class RabbitManagementBridge {
  const RabbitManagementBridge();

  Future<Map<String, dynamic>> mutate(String sessionId, Map<String, dynamic> request, {Uint8List? password}) async {
    final result = await native.queueRabbitAdmin(
      sessionId: sessionId,
      operationJson: jsonEncode(request),
      password: password,
    );
    return (jsonDecode(result) as Map).cast<String, dynamic>();
  }
}

final rabbitManagementProvider = Provider<RabbitManagementBridge>((_) => const RabbitManagementBridge());
