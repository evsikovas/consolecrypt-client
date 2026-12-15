import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/editor/text_changes.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

class MergeBlock {
  MergeBlock(this.start, this.base, this.mine, this.disk);
  final int start;
  final List<String> base, mine, disk;
  bool get conflict => !listEquals(mine, disk) && !listEquals(mine, base) && !listEquals(disk, base);
  List<String> get automatic => listEquals(mine, base) ? disk : mine;
}

typedef _Edit = ({Hunk h, bool mine});

/// Combine edits in base-line coordinates. Insertions at the same boundary
/// are grouped, adjacent changes to separate lines remain independent.
List<MergeBlock> mergeBlocks(String base, String mine, String disk, List<Hunk>? left, List<Hunk>? right) {
  final a = base.split('\n'), b = mine.split('\n'), c = disk.split('\n');
  if (left == null || right == null) return [MergeBlock(0, a, b, c)];
  final edits = <_Edit>[for (final h in left) (h: h, mine: true), for (final h in right) (h: h, mine: false)]
    ..sort((x, y) => x.h.oldStart.compareTo(y.h.oldStart));
  final result = <MergeBlock>[];
  var cursor = 0, i = 0;
  void unchanged(int to) {
    if (cursor >= to) return;
    final lines = a.sublist(cursor, to);
    result.add(MergeBlock(cursor, lines, lines, lines));
  }

  while (i < edits.length) {
    final from = edits[i].h.oldStart, first = i;
    unchanged(from);
    var to = edits[i++].h.oldEnd;
    while (i < edits.length && (edits[i].h.oldStart < to || edits[i].h.oldStart == from)) {
      final end = edits[i++].h.oldEnd;
      if (end > to) to = end;
    }
    List<String> apply(bool local) {
      final lines = <String>[];
      var last = from;
      for (var j = first; j < i; j++) {
        if (edits[j].mine != local) continue;
        final e = edits[j].h;
        lines
          ..addAll(a.getRange(last, e.oldStart))
          ..addAll((local ? b : c).getRange(e.start, e.end));
        last = e.oldEnd;
      }
      return lines..addAll(a.getRange(last, to));
    }

    result.add(MergeBlock(from, a.sublist(from, to), apply(true), apply(false)));
    cursor = to;
  }
  unchanged(a.length);
  return result;
}

class MergeEditor extends StatefulWidget {
  const MergeEditor({super.key, required this.base, required this.mine, required this.disk});
  final String base, mine, disk;
  @override
  State<MergeEditor> createState() => _MergeEditorState();
}

class _MergeEditorState extends State<MergeEditor> {
  final picks = <MergeBlock, List<String>>{};
  late final pending = _prepare();
  Future<List<MergeBlock>> _prepare() async {
    final values = await Future.wait([compareLines(widget.base, widget.mine), compareLines(widget.base, widget.disk)]);
    return mergeBlocks(widget.base, widget.mine, widget.disk, values.first, values.last);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return FutureBuilder<List<MergeBlock>>(
      future: pending,
      builder: (context, snapshot) {
        final blocks = snapshot.data ?? [];
        final conflicts = blocks.where((b) => b.conflict).toList();
        final ready = snapshot.hasData && conflicts.every(picks.containsKey);
        final text = blocks.expand((b) => picks[b] ?? b.automatic).join('\n');
        return GlassDialog(
          title: l.editorMerge,
          width: 820,
          content: SizedBox(
            height: 480,
            child: !snapshot.hasData
                ? const Center(child: LinearProgressIndicator())
                : conflicts.isEmpty
                ? TextChanges(before: widget.disk, after: text, caption: l.editorMine)
                : ListView.builder(
                    itemCount: conflicts.length,
                    itemBuilder: (context, index) {
                      final block = conflicts[index];
                      final style = GlassTokens.of(context).typography.mono;
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text('${l.editorConflict} · ${block.start + 1}'),
                            for (final (label, lines) in [
                              (l.editorBase, block.base),
                              (l.editorMine, block.mine),
                              (l.editorTheirs, block.disk),
                            ])
                              Material(
                                color: identical(picks[block], lines)
                                    ? Theme.of(context).colorScheme.primary.withValues(alpha: .14)
                                    : Colors.transparent,
                                child: InkWell(
                                  onTap: () => setState(() => picks[block] = lines),
                                  child: Padding(
                                    padding: const EdgeInsets.all(8),
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.stretch,
                                      children: [
                                        Row(
                                          children: [
                                            Icon(
                                              identical(picks[block], lines)
                                                  ? Icons.check_circle_outline
                                                  : Icons.circle_outlined,
                                              size: 16,
                                            ),
                                            const SizedBox(width: 8),
                                            Text(label),
                                          ],
                                        ),
                                        if (lines.isNotEmpty) Text(lines.join('\n'), style: style),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          primaryAction: GlassButton(
            label: l.editorUseMerge,
            onPressed: ready ? () => closeDialog(context, text) : null,
          ),
          secondaryActions: [GlassButton(label: l.commonCancel, onPressed: () => closeDialog<String>(context))],
        );
      },
    );
  }
}
