import 'package:consolecrypt/core/l10n/l10n.dart';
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
};

IconData navigationFolderIcon(String key) => navigationFolderIcons[key] ?? Icons.folder_outlined;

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
  _ => l.navigationIconFolder,
};
