import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:material_ui/material_ui.dart';

typedef AgentCommand = ({List<String> argv, String cwd});
typedef AgentTaskApproval = ({List<String> argv, String cwd, bool output});

class AgentCommandFields extends StatefulWidget {
  const AgentCommandFields({super.key, required this.onChanged, this.autofocus = false});
  final ValueChanged<AgentCommand?> onChanged;
  final bool autofocus;
  @override
  State<AgentCommandFields> createState() => _AgentCommandFieldsState();
}

class _AgentCommandFieldsState extends State<AgentCommandFields> {
  String program = '';
  String arguments = '';
  String directory = '';

  void update() => widget.onChanged(
    program.startsWith('/') && (directory.isEmpty || directory.startsWith('/'))
        ? (argv: [program, if (arguments.isNotEmpty) ...arguments.replaceAll('\r\n', '\n').split('\n')], cwd: directory)
        : null,
  );

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextField(
        key: const ValueKey('agent-task-program'),
        autofocus: widget.autofocus,
        autocorrect: false,
        onChanged: (v) {
          program = v;
          update();
        },
        decoration: InputDecoration(labelText: context.l10n.agentTaskProgram, hintText: '/usr/bin/uptime'),
      ),
      const SizedBox(height: 12),
      TextField(
        minLines: 1,
        maxLines: 4,
        autocorrect: false,
        onChanged: (v) {
          arguments = v;
          update();
        },
        decoration: InputDecoration(labelText: context.l10n.agentTaskArgs),
      ),
      const SizedBox(height: 12),
      TextField(
        autocorrect: false,
        onChanged: (v) {
          directory = v;
          update();
        },
        decoration: InputDecoration(labelText: context.l10n.agentTaskCwd),
      ),
    ],
  );
}

class AgentTaskDialog extends StatefulWidget {
  const AgentTaskDialog({required this.host, this.existingId, super.key});
  final String host;
  final String? existingId;
  @override
  State<AgentTaskDialog> createState() => _AgentTaskDialogState();
}

class _AgentTaskDialogState extends State<AgentTaskDialog> {
  AgentCommand? command;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final create = widget.existingId == null;
    final valid = !create || command != null;
    void finish(bool output) => closeDialog<AgentTaskApproval>(context, (
      argv: command?.argv ?? const [],
      cwd: command?.cwd ?? '',
      output: output,
    ));
    return GlassDialog(
      title: create ? l.agentTaskNew : l.agentTaskRead,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.host, style: GlassTokens.of(context).typography.bodyEmph),
            const SizedBox(height: 12),
            if (create)
              AgentCommandFields(autofocus: true, onChanged: (v) => setState(() => command = v))
            else ...[
              SelectableText(widget.existingId!),
              const SizedBox(height: 8),
              Text(l.agentTaskExpiry),
            ],
          ],
        ),
      ),
      secondaryActions: [
        GlassButton(label: l.commonCancel, onPressed: () => closeDialog<AgentTaskApproval>(context)),
        GlassButton(
          label: create ? l.cliAccessAllowOutput : l.agentTaskShareOutput,
          onPressed: valid ? () => finish(true) : null,
        ),
      ],
      primaryAction: GlassButton.prominent(
        label: l.agentTaskStatusOnly,
        onPressed: valid ? () => finish(false) : null,
      ),
    );
  }
}
