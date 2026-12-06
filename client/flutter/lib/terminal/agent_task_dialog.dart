import 'dart:convert';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:material_ui/material_ui.dart';

typedef AgentTaskApproval = ({List<String> argv, String cwd, bool output});
typedef AgentTaskProposal = ({String id, List<String> argv, String cwd});

// Show the exact argument boundaries, including empty arguments, control and
// bidirectional characters. The original values go to the launcher unchanged.
String literalArgument(String value) =>
    jsonEncode(value).codeUnits
        .map((unit) => unit >= 0x7f ? '\\u${unit.toRadixString(16).padLeft(4, '0')}' : String.fromCharCode(unit))
        .join();

class AgentTaskDialog extends StatefulWidget {
  const AgentTaskDialog({required this.host, this.existingId, this.proposal, super.key});
  final String host;
  final String? existingId;
  final AgentTaskProposal? proposal;
  @override
  State<AgentTaskDialog> createState() => _AgentTaskDialogState();
}

class _AgentTaskDialogState extends State<AgentTaskDialog> {
  final program = TextEditingController();
  final arguments = TextEditingController();
  final directory = TextEditingController();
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
    final proposal = widget.proposal;
    final valid =
        proposal != null ||
        !create ||
        (program.text.startsWith('/') && (directory.text.isEmpty || directory.text.startsWith('/')));
    return GlassDialog(
      title: proposal != null
          ? l.agentTaskReview
          : create
          ? l.agentTaskNew
          : l.agentTaskRead,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.host, style: GlassTokens.of(context).typography.bodyEmph),
            if (proposal != null) ...[
              const SizedBox(height: 12),
              Text(l.agentTaskProgram),
              SelectableText(literalArgument(proposal.argv.first), textDirection: TextDirection.ltr),
              if (proposal.argv.length > 1) ...[
                const SizedBox(height: 8),
                Text(l.agentTaskArgs),
                SelectableText(proposal.argv.skip(1).map(literalArgument).join('\n'), textDirection: TextDirection.ltr),
              ],
              const SizedBox(height: 8),
              Text(l.agentTaskCwd),
              SelectableText(proposal.cwd.isEmpty ? l.agentTaskHome : literalArgument(proposal.cwd)),
            ] else if (create) ...[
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
            Text(l.agentTaskExpiry),
          ],
        ),
      ),
      secondaryActions: [
        GlassButton(label: l.commonCancel, onPressed: () => closeDialog<AgentTaskApproval>(context)),
        if (!create)
          GlassButton(
            label: l.agentTaskShareOutput,
            onPressed: () => closeDialog<AgentTaskApproval>(context, (argv: const [], cwd: '', output: true)),
          ),
      ],
      primaryAction: GlassButton.prominent(
        label: !create
            ? l.agentTaskStatusOnly
            : proposal == null
            ? l.agentTaskAllow
            : l.agentTaskApproveRun,
        onPressed: valid
            ? () {
                closeDialog(context, (
                  argv: proposal?.argv ?? [program.text, if (arguments.text.isNotEmpty) ...arguments.text.split('\n')],
                  cwd: proposal?.cwd ?? directory.text,
                  output: false,
                ));
              }
            : null,
      ),
    );
  }
}
