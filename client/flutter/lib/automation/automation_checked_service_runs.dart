import 'package:consolecrypt/app/critical_notice_providers.dart';
import 'package:consolecrypt/automation/automation_providers.dart';
import 'package:consolecrypt/automation/automation_service_delegation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Retain only the operator's inputs for recent checks during this unlock.
/// A fresh prepare and confirmation are required for every apply.
final checkedServiceRunsProvider = Provider<CheckedServiceRuns>((ref) {
  ref.watch(automationScopeProvider);
  ref.watch(automationJobServiceProvider);
  ref.watch(criticalNoticeScopeProvider);
  return CheckedServiceRuns();
});

final class CheckedServiceRuns {
  final _checks = <String, ({String scheduleId, ServiceDelegationIntent intent})>{};

  void remember(ServiceDelegationPreview preview) {
    final id = preview.runId;
    if (id == null || preview.intent.run['mode'] != 'check') return;
    _checks[id] = (scheduleId: preview.policy['schedule_id'] as String, intent: preview.intent);
    if (_checks.length > 8) _checks.remove(_checks.keys.first);
  }

  ServiceDelegationIntent? find({
    required String profileId,
    required String nonce,
    required String runnerId,
    required String runId,
    required int runnerRevision,
    required String scheduleId,
    required String projectId,
  }) {
    final entry = _checks[runId];
    if (entry == null || entry.scheduleId != scheduleId) return null;
    final check = entry.intent;
    if (check.scope.profileId != profileId ||
        check.scope.notificationScopeId != nonce ||
        check.runnerId != runnerId ||
        check.runnerRevision != runnerRevision ||
        check.run['project_id'] != projectId) {
      return null;
    }
    return check;
  }

  void forget(String runId) => _checks.remove(runId);
}
