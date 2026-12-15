import 'package:consolecrypt/app/critical_notice_providers.dart';
import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/services/runtime_notice_events.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final automationServiceProvider = Provider<AutomationService?>((ref) => ref.watch(appServicesProvider).automation);

final automationRunnerServiceProvider = Provider<AutomationRunnerService?>((ref) {
  final service = ref.watch(automationServiceProvider);
  return service is AutomationRunnerService ? service as AutomationRunnerService : null;
});

final automationJobServiceProvider = Provider<AutomationJobService?>((ref) {
  final service = ref.watch(automationServiceProvider);
  return service is AutomationJobService ? service as AutomationJobService : null;
});

final automationRunnersProvider = FutureProvider.autoDispose<AutomationRunnerCatalog?>((ref) async {
  final scope = ref.watch(automationScopeProvider);
  final service = ref.watch(automationRunnerServiceProvider);
  if (!scope.unlocked || service == null) return null;
  final catalog = await service.runners();
  if (!AppPlatform.isMobile) return catalog;
  return AutomationRunnerCatalog(
    readOnly: catalog.readOnly,
    synced: catalog.synced,
    syncFailed: catalog.syncFailed,
    runners: catalog.runners.where((runner) => runner.configuration?['kind'] != 'local').toList(),
  );
});

final automationRuntimeFramesProvider = StreamProvider.autoDispose<RuntimeNoticeFrame>((ref) {
  return ref.watch(criticalRuntimeEventsProvider)?.watchRuntimeNotices() ?? const Stream<RuntimeNoticeFrame>.empty();
});

final class AutomationScope {
  const AutomationScope(this.profileId, this.unlocked);
  final Object? profileId;
  final bool unlocked;
}

final automationScopeProvider = Provider<AutomationScope>(
  (ref) => AutomationScope(
    ref.watch(activeProfileProvider.select((profile) => profile?.id)),
    ref.watch(appStageProvider) == AppStage.unlocked,
  ),
);

final automationProjectsProvider = FutureProvider.autoDispose<AutomationProjectCatalog?>((ref) async {
  final scope = ref.watch(automationScopeProvider);
  final service = ref.watch(automationServiceProvider);
  if (!scope.unlocked || service == null) return null;
  return service.projects();
});

typedef AutomationScheduleCatalogRequest = ({
  AutomationScheduleCatalogService service,
  String profile,
  String scope,
  int epoch,
});

typedef AutomationRunHistoryRequest = ({AutomationScheduleCatalogRequest scope, String parent, String? before});
typedef AutomationRunHistoryPage = ({List<AutomationJson> rows, String? next});
final automationRunHistoryProvider = FutureProvider.autoDispose
    .family<AutomationRunHistoryPage, AutomationRunHistoryRequest>((ref, request) async {
      final s = request.scope;
      final result = await s.service.scheduleCatalog({
        'version': 1,
        'profileId': s.profile,
        'notificationScopeId': s.scope,
        'runHistoryFor': request.parent,
        'beforeRun': ?request.before,
      });
      final rows = result['records'];
      final next = result['nextRun'];
      if (result['version'] != 1 ||
          result['profileId'] != s.profile ||
          result['notificationScopeId'] != s.scope ||
          result['metadataOnly'] != true ||
          rows is! List ||
          rows.length > 32 ||
          (next != null && next is! String)) {
        throw const FormatException('run history');
      }
      final ids = <String>{};
      for (final row in rows) {
        if (row is! AutomationJson ||
            row['runnerId'] != request.parent ||
            row['runId'] is! String ||
            !ids.add(row['runId'] as String) ||
            row['scheduleId'] is! String ||
            row['playbook'] is! String ||
            row['runnerRevision'] is! int ||
            row['issuedUtc'] is! int ||
            row['expiresUtc'] is! String ||
            DateTime.tryParse(row['expiresUtc'] as String) == null) {
          throw const FormatException('run history');
        }
      }
      if (next != null && (rows.length != 32 || (rows.last as AutomationJson)['runId'] != next)) {
        throw const FormatException('run history');
      }
      return (rows: rows.cast<AutomationJson>().toList(growable: false), next: next as String?);
    });

final automationScheduleCatalogProvider = FutureProvider.autoDispose
    .family<List<AutomationJson>, AutomationScheduleCatalogRequest>((ref, request) async {
      final result = await request.service.scheduleCatalog({
        'version': 1,
        'profileId': request.profile,
        'notificationScopeId': request.scope,
      });
      final rows = result['records'];
      if (result['version'] != 1 ||
          result['profileId'] != request.profile ||
          result['notificationScopeId'] != request.scope ||
          result['metadataOnly'] != true ||
          rows is! List ||
          rows.length > 32) {
        throw const FormatException('schedule catalog');
      }
      return rows.cast<AutomationJson>().toList(growable: false);
    });
