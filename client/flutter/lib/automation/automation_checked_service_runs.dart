import 'package:consolecrypt/app/critical_notice_providers.dart';
import 'package:consolecrypt/automation/automation_providers.dart';
import 'package:consolecrypt/automation/automation_service_delegation.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/legacy.dart' show ChangeNotifierProvider;

/// Retain only the operator's inputs for recent checks during this unlock.
/// A fresh prepare and confirmation are required for every apply.
final checkedServiceRunsProvider = ChangeNotifierProvider<CheckedServiceRuns>((ref) {
  ref.watch(automationScopeProvider);
  ref.watch(automationJobServiceProvider);
  ref.watch(criticalNoticeScopeProvider);
  return CheckedServiceRuns();
});

final class CheckedServiceRuns extends ChangeNotifier {
  final _checks = <String, ({String scheduleId, ServiceDelegationIntent intent})>{};
  final _recent = <String, ServiceDelegationPreview>{};

  void remember(ServiceDelegationPreview preview) {
    final id = preview.runId;
    if (id == null) return;
    _recent[preview.intent.runnerId] = preview;
    if (_recent.length > 8) _recent.remove(_recent.keys.first);
    if (preview.intent.run['mode'] == 'check') {
      _checks[id] = (scheduleId: preview.policy['schedule_id'] as String, intent: preview.intent);
      if (_checks.length > 8) _checks.remove(_checks.keys.first);
    }
    notifyListeners();
  }

  ServiceDelegationPreview? recent(String runnerId) => _recent[runnerId];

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

  void forget(String runId) {
    _checks.remove(runId);
    _recent.removeWhere((_, preview) => preview.runId == runId);
    notifyListeners();
  }
}
