import 'package:consolecrypt/automation/automation_job_result_metadata.dart';
import 'package:consolecrypt/automation/automation_service.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

String automationHistoryDate(BuildContext context, DateTime time) =>
    DateFormat.yMMMd(Localizations.localeOf(context).toString()).add_Hm().format(time.toLocal());

String? automationHistoryTime(BuildContext context, AutomationJson job) {
  final facts = automationResultMetadata(job).facts;
  final runner = facts['runner'] as Map<String, Object?>?;
  final result = runner?['result'] as Map<String, Object?>?;
  final process = result?['runner_execution'] as Map<String, Object?>?;
  final started = DateTime.tryParse(process?['spawnObservedUtc'] as String? ?? '');
  if (started != null) return context.l10n.automationJobStartedAt(automationHistoryDate(context, started));
  // Older runners and jobs cancelled while queued may never report a process start.
  final accepted = job['accepted_at'];
  if (accepted is! int || accepted <= 0 || accepted > 253402300799) return null;
  return context.l10n.automationJobAcceptedAt(
    automationHistoryDate(context, DateTime.fromMillisecondsSinceEpoch(accepted * 1000, isUtc: true)),
  );
}
