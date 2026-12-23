import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:material_ui/material_ui.dart';

class DiffLine {
  const DiffLine(this.text, {this.before, this.after, this.block});
  final String text;
  final int? before, after;
  // Zero-based line in the exact preview, including Git's file headers.
  final int? block;
}

/// Split at LF only so native selection matches even with embedded CRs.
List<DiffLine> parseGitDiff(String patch, {bool untracked = false}) {
  final lines = patch.split('\n');
  if (lines.last.isEmpty) lines.removeLast();
  final header = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');
  final regular =
      lines.length > 4 &&
      lines.first.startsWith('diff --git ') &&
      RegExp(r'^index [0-9a-f]+\.\.[0-9a-f]+ 100(644|755)$').hasMatch(lines[1].trimRight()) &&
      lines[2].startsWith('--- ') &&
      lines[3].startsWith('+++ ');
  final rows = <DiffLine>[];
  int? before, after;
  var editing = false;
  for (var i = regular ? 4 : 0; i < lines.length; i++) {
    final line = lines[i].endsWith('\r') ? lines[i].substring(0, lines[i].length - 1) : lines[i];
    if (untracked) {
      rows.add(DiffLine(line, after: i + 1));
      continue;
    }
    final match = header.firstMatch(line);
    if (match != null) {
      before = int.tryParse(match[1]!);
      after = int.tryParse(match[2]!);
      editing = false;
    } else if (before != null && after != null) {
      final minus = line.startsWith('-'), plus = line.startsWith('+');
      if (minus || plus || line.startsWith(' ')) {
        final change = minus || plus;
        rows.add(
          DiffLine(
            line,
            before: plus ? null : before++,
            after: minus ? null : after++,
            block: regular && change && !editing ? i : null,
          ),
        );
        editing = change;
        continue;
      }
      if (!line.startsWith('\\')) {
        before = after = null;
        editing = false;
      }
    }
    rows.add(DiffLine(line));
  }
  return rows;
}

class GitDiffView extends StatelessWidget {
  const GitDiffView({required this.rows, required this.discard, super.key});
  final List<DiffLine> rows;
  final ValueChanged<int>? discard;

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    final colors = Theme.of(context).colorScheme;
    final mono = TextStyle(fontFamily: AppPlatform.monospaceFamily, fontSize: 12, height: 1.5);
    final gutter = MediaQuery.textScalerOf(context).scale(44);
    Widget number(int? n) => SizedBox(
      width: gutter,
      child: Text(
        n?.toString() ?? '',
        textAlign: TextAlign.end,
        maxLines: 1,
        style: mono.copyWith(color: tokens.secondaryLabel),
      ),
    );
    return SelectionArea(
      child: ListView.builder(
        itemCount: rows.length,
        itemBuilder: (context, i) {
          final row = rows[i];
          final numbered = row.before != null || row.after != null;
          final color = !numbered
              ? null
              : row.before == null
              ? tokens.palette.success
              : row.after == null
              ? colors.error
              : null;
          final block = row.block;
          return ColoredBox(
            color: color?.withValues(alpha: .10) ?? Colors.transparent,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(end: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (numbered)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: SelectionContainer.disabled(child: Row(children: [number(row.before), number(row.after)])),
                    ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(
                        row.text,
                        textDirection: TextDirection.ltr,
                        style: mono.copyWith(color: numbered ? color : tokens.secondaryLabel),
                      ),
                    ),
                  ),
                  if (block != null && discard != null)
                    GlassIconButton(
                      key: ValueKey('git-discard-$block'),
                      icon: Icons.undo_rounded,
                      tooltip: context.l10n.editorGitDiscardBlock,
                      size: 28,
                      iconSize: 16,
                      style: GlassIconButtonStyle.plain,
                      onPressed: () => discard!(block),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
