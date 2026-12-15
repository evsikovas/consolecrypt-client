import 'dart:convert';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/editor/editor_toolbar_button.dart';
import 'package:consolecrypt/src/rust/api/editor.dart' as native;
import 'package:material_ui/material_ui.dart';

typedef Hunk = ({int oldStart, int oldEnd, int start, int end});

String revertHunk(String before, String after, Hunk h) {
  final lines = after.split('\n');
  lines.replaceRange(h.start, h.end, before.split('\n').getRange(h.oldStart, h.oldEnd));
  return lines.join('\n');
}

Future<List<Hunk>?> compareLines(String before, String after) async {
  if (before == after) return [];
  if (before.length > 1048576 || after.length > 1048576) return null;
  try {
    final data = jsonDecode(await native.editorDiff(before: before, after: after));
    if (data is! List) return null;
    return [
      for (final h in data.cast<List<Object?>>())
        (oldStart: h[0] as int, oldEnd: h[1] as int, start: h[2] as int, end: h[3] as int),
    ];
  } catch (_) {
    return null;
  }
}

class TextChanges extends StatefulWidget {
  const TextChanges({super.key, required this.before, required this.after, required this.caption, this.onRevert});
  final String before, after, caption;
  final ValueChanged<Hunk>? onRevert;
  @override
  State<TextChanges> createState() => _TextChangesState();
}

class _TextChangesState extends State<TextChanges> {
  late List<String> oldLines, lines;
  late Future<List<Hunk>?> pending;
  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(TextChanges oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.before != oldWidget.before || widget.after != oldWidget.after) _load();
  }

  void _load() {
    oldLines = widget.before.split('\n');
    lines = widget.after.split('\n');
    pending = compareLines(widget.before, widget.after);
  }

  Hunk _simple() {
    var start = 0, end = lines.length, oldEnd = oldLines.length;
    while (start < oldEnd && start < end && oldLines[start] == lines[start]) {
      start++;
    }
    while (oldEnd > start && end > start && oldLines[oldEnd - 1] == lines[end - 1]) {
      oldEnd--;
      end--;
    }
    return (oldStart: start, oldEnd: oldEnd, start: start, end: end);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<Hunk>?>(
    future: pending,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) return const Center(child: LinearProgressIndicator());
      final l = context.l10n;
      final hunks = snapshot.data ?? [_simple()];
      if (hunks.isEmpty) return Center(child: Text(l.kubeNoChanges));
      final tokens = GlassTokens.of(context);
      final mono = tokens.typography.mono;
      final offsets = <int>[1];
      for (final h in hunks) {
        offsets.add(offsets.last + 1 + h.oldEnd - h.oldStart + h.end - h.start);
      }
      return ListView.builder(
        itemCount: offsets.last,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(snapshot.data == null ? '${widget.caption} · ${l.editorSimpleDiff}' : widget.caption),
            );
          }
          var low = 0, high = hunks.length;
          while (low + 1 < high) {
            final mid = (low + high) ~/ 2;
            if (offsets[mid] <= index) {
              low = mid;
            } else {
              high = mid;
            }
          }
          final h = hunks[low];
          final row = index - offsets[low] - 1;
          final removed = h.oldEnd - h.oldStart, added = h.end - h.start;
          if (row < 0) {
            final a = h.oldStart + 1, b = h.start + 1;
            return Container(
              color: tokens.surfaces.separator.withValues(alpha: .12),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              constraints: const BoxConstraints(minHeight: 32),
              child: Row(
                children: [
                  Expanded(
                    child: Text('−$a,$removed  +$b,$added', style: mono.copyWith(color: tokens.secondaryLabel)),
                  ),
                  if (widget.onRevert != null && snapshot.data != null)
                    EditorToolbarButton(
                      icon: Icons.undo,
                      tooltip: l.editorUndoBlock,
                      onPressed: () => widget.onRevert!(h),
                    ),
                ],
              ),
            );
          }
          final deleting = row < removed;
          final i = deleting ? row : row - removed;
          final number = (deleting ? h.oldStart : h.start) + i;
          final line = (deleting ? oldLines : lines)[number];
          final color = deleting ? Theme.of(context).colorScheme.error : tokens.palette.tone(GlassTone.success);
          final sign = deleting ? '−' : '+';
          final n = number + 1;
          final other = removed == added && snapshot.data != null
              ? (deleting ? lines[h.start + i] : oldLines[h.oldStart + i])
              : null;
          return ColoredBox(
            color: color.withValues(alpha: .07),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 72,
                    child: Text(
                      '$n $sign ',
                      style: mono.copyWith(color: color),
                      textAlign: TextAlign.end,
                    ),
                  ),
                  Expanded(
                    child: Text.rich(_highlight(line, other, color), style: mono, textDirection: TextDirection.ltr),
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
  );

  TextSpan _highlight(String line, String? other, Color color) {
    if (other == null || line.length > 2048 || other.length > 2048) return TextSpan(text: line);
    final a = line.characters.toList(), b = other.characters.toList();
    var prefix = 0, suffix = 0;
    while (prefix < a.length && prefix < b.length && a[prefix] == b[prefix]) {
      prefix++;
    }
    while (suffix < a.length - prefix &&
        suffix < b.length - prefix &&
        a[a.length - 1 - suffix] == b[b.length - 1 - suffix]) {
      suffix++;
    }
    return TextSpan(
      children: [
        TextSpan(text: a.take(prefix).join()),
        TextSpan(
          text: a.sublist(prefix, a.length - suffix).join(),
          style: TextStyle(backgroundColor: color.withValues(alpha: .23)),
        ),
        TextSpan(text: a.skip(a.length - suffix).join()),
      ],
    );
  }
}
