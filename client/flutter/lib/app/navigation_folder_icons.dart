import 'package:consolecrypt/app/tool_icons.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/models/navigation.dart';
import 'package:consolecrypt/core/widgets/nerd_symbols.dart';
import 'package:material_ui/material_ui.dart';

const navigationFolderIcons = <String, IconData>{
  'folder': Icons.folder_outlined,
  'server': Icons.dns_outlined,
  'terminal': Icons.terminal_rounded,
  'code': Icons.code_rounded,
  'network': Icons.hub_outlined,
  'database': Icons.storage_rounded,
  'shield': Icons.shield_outlined,
  'tools': Icons.build_outlined,
  'star': Icons.star_border_rounded,
  'cloud': Icons.cloud_outlined,
  'containers': Icons.inventory_2_outlined,
  'docker': ToolIcons.docker,
  'kubernetes': ToolIcons.kubernetes,
  'queues': Icons.layers_outlined,
  'automation': ToolIcons.automation,
  'monitoring': Icons.monitor_heart_outlined,
  'storage': Icons.sd_storage_outlined,
  'key': Icons.key_rounded,
  'tunnels': Icons.swap_horiz_rounded,
  'backups': Icons.save_alt_rounded,
  'logs': Icons.subject_rounded,
  'tasks': Icons.checklist_rounded,
  'scheduler': Icons.schedule_outlined,
  'devices': Icons.devices_rounded,
  'team': Icons.people_outline_rounded,
  'notes': Icons.sticky_note_2_outlined,
  'notifications': Icons.notifications_none_rounded,
  'rdp': ToolIcons.rdp,
  'tcpdump': ToolIcons.tcpdump,
  'sync': Icons.sync_rounded,
};

Widget navigationFolderGlyph(String key, {double? size}) {
  final code = navigationNerdCodePoint(key);
  return code == null
      ? Icon(navigationFolderIcons[key] ?? Icons.folder_outlined, size: size)
      : NerdFontGlyph(code: code, size: size);
}

String navigationFolderIconLabel(AppLocalizations l, String key) => switch (key) {
  'server' => l.navigationIconServer,
  'terminal' => l.navigationIconTerminal,
  'code' => l.navigationIconCode,
  'network' => l.navigationIconNetwork,
  'database' => l.navigationIconDatabase,
  'shield' => l.navigationIconShield,
  'tools' => l.navigationIconTools,
  'star' => l.navigationIconStar,
  'cloud' => l.navigationIconCloud,
  'containers' => l.kubeContainers,
  'docker' => l.dockerTitle,
  'kubernetes' => l.kubeTitle,
  'queues' => l.queuesTitle,
  'automation' => l.automationTitle,
  'monitoring' => l.hostMetricsTitle,
  'storage' => l.remoteFilesTitle,
  'key' => l.hostAuthKeyLabel,
  'tunnels' => l.navTunnels,
  'backups' => l.navBackups,
  'logs' => l.kubeLogs,
  'tasks' => l.notesTasks,
  'scheduler' => l.cronTitle,
  'devices' => l.navDevices,
  'team' => l.teamsTitle,
  'notes' => l.navNotes,
  'notifications' => l.noticesTitle,
  'rdp' => l.rdpTitle,
  'tcpdump' => l.captureTitle,
  'sync' => l.navSync,
  _ => l.navigationIconFolder,
};
