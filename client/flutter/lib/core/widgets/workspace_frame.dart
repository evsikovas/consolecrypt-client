import 'package:consolecrypt/core/models/settings.dart';
import 'package:material_ui/material_ui.dart';

/// Keep routed pages mounted while changing the desktop frame.
class WorkspaceFrame extends InheritedWidget {
  const WorkspaceFrame({required this.preset, required this.sessionHeader, required super.child, super.key});
  final WorkspacePreset preset;
  final bool sessionHeader;

  static WorkspaceFrame? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<WorkspaceFrame>();
  static bool flat(BuildContext context) => (of(context)?.preset ?? WorkspacePreset.classic) != WorkspacePreset.classic;

  @override
  bool updateShouldNotify(WorkspaceFrame oldWidget) =>
      preset != oldWidget.preset || sessionHeader != oldWidget.sessionHeader;
}
