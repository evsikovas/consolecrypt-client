import 'dart:convert';

import 'package:consolecrypt/core/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Import old device-local profiles only into the vault that owned them.
/// Native deterministic IDs make an interrupted import safe to repeat.
final queueMigrationProvider = FutureProvider<void>((ref) async {
  final profile = ref.watch(activeProfileProvider.select((p) => p?.id.value));
  final vault = ref.watch(
    vaultStatusProvider.select((s) => s.value?.isUnlocked == true ? s.value?.vaultId?.value : null),
  );
  if (profile == null || vault == null) return;
  final scope = '$profile/$vault';
  final raw = ref.watch(localSettingsProvider.select((s) => s.value?.queueConnections[scope]));
  if (raw == null) return;
  final inventory = ref.read(inventoryServiceProvider);
  final service = ref.read(settingsServiceProvider);
  final entries = jsonDecode(raw) as List<dynamic>;
  final remaining = <dynamic>[];
  for (final entry in entries) {
    if (!ref.mounted) return;
    try {
      final endpoint = Map<String, dynamic>.from(entry as Map);
      final name = endpoint.remove('name') as String;
      await inventory.saveQueueCredential(scope: scope, name: name, broker: endpoint, migrate: true);
    } catch (_) {
      remaining.add(entry);
    }
  }
  if (!ref.mounted) return;
  final settings = service.currentLocal;
  if (settings.queueConnections[scope] == raw && (remaining.isEmpty || remaining.length < entries.length)) {
    final local = {...settings.queueConnections};
    if (remaining.isEmpty) {
      local.remove(scope);
    } else {
      local[scope] = jsonEncode(remaining);
    }
    await service.updateLocal(settings.copyWith(queueConnections: local));
  }
  if (remaining.isNotEmpty) throw const FormatException('Queue migration incomplete');
});
