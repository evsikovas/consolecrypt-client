import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:material_ui/material_ui.dart';

typedef AgentTaskApproval = ({List<String> argv, String cwd, bool output});

class AgentTaskDialog extends StatefulWidget {
  const AgentTaskDialog({required this.host, this.existingId, super.key});
  final String host;
  final String? existingId;
  @override
  State<AgentTaskDialog> createState() => _AgentTaskDialogState();
}

class _AgentTaskDialogState extends State<AgentTaskDialog> {
  final program = TextEditingController();
  final arguments = TextEditingController();
  final directory = TextEditingController();
  bool output = false;
  @override
  void dispose() {
    program.dispose();
    arguments.dispose();
    directory.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final create = widget.existingId == null;
    final valid =
        !create || (program.text.startsWith('/') && (directory.text.isEmpty || directory.text.startsWith('/')));
    return GlassDialog(
      title: create ? l.agentTaskNew : l.agentTaskRead,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.host, style: GlassTokens.of(context).typography.bodyEmph),
            if (create) ...[
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('agent-task-program'),
                controller: program,
                autofocus: true,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(labelText: l.agentTaskProgram, hintText: '/usr/bin/uptime'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: arguments,
                minLines: 1,
                maxLines: 4,
                decoration: InputDecoration(labelText: l.agentTaskArgs),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: directory,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(labelText: l.agentTaskCwd),
              ),
            ] else
              SelectableText(widget.existingId!),
            const SizedBox(height: 8),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l.agentTaskOutput),
              value: output,
              onChanged: (v) => setState(() => output = v == true),
            ),
            Text(l.agentTaskExpiry),
          ],
        ),
      ),
      secondaryActions: [GlassButton(label: l.commonCancel, onPressed: () => closeDialog<AgentTaskApproval>(context))],
      primaryAction: GlassButton.prominent(
        label: l.agentTaskAllow,
        onPressed: valid
            ? () {
                closeDialog(context, (
                  argv: [program.text, if (arguments.text.isNotEmpty) ...arguments.text.split('\n')],
                  cwd: directory.text,
                  output: output,
                ));
              }
            : null,
      ),
    );
  }
}
