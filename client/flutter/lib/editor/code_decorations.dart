import 'package:consolecrypt/automation/ansible_editor_controller.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

RenderEditable? _editable(RenderObject root) {
  RenderEditable? result;
  void visit(RenderObject child) {
    if (result != null) return;
    if (child is RenderEditable) {
      result = child;
    } else {
      child.visitChildren(visit);
    }
  }

  root.visitChildren(visit);
  return result;
}

class CodeDecorations extends StatefulWidget {
  const CodeDecorations({
    super.key,
    required this.doc,
    required this.child,
    required this.guides,
    required this.unit,
    required this.scroll,
    required this.viewport,
  });
  final AnsibleEditorDocument doc;
  final Widget child;
  final bool guides;
  final int unit;
  final ScrollController scroll;
  final double viewport;
  @override
  State<CodeDecorations> createState() => _CodeDecorationsState();
}

class _CodeDecorationsState extends State<CodeDecorations> {
  final surface = GlobalKey();
  TextSelection? main;
  List<TextSelection> extra = [];
  @override
  Widget build(BuildContext context) {
    final doc = widget.doc;
    // Capture the primary selection before the desktop TextField handles pointer down.
    return Stack(
      children: [
        CustomPaint(
          key: surface,
          foregroundPainter: _DecorationPainter(
            surface,
            doc,
            Theme.of(context).colorScheme.primary,
            widget.guides,
            widget.unit,
            widget.scroll,
            widget.viewport,
          ),
          child: widget.child,
        ),
        Positioned.fill(
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (e) {
              main = null;
              if (HardwareKeyboard.instance.isAltPressed && !doc.readOnly) {
                main = doc.selectedSource;
                extra = doc.secondary.toList();
              } else if (doc.secondary.isNotEmpty || doc.stops.isNotEmpty) {
                doc.clearExtras();
              }
            },
            onPointerUp: (e) {
              final selection = main;
              main = null;
              if (selection == null) return;
              final root = surface.currentContext?.findRenderObject();
              if (root == null) return;
              final render = _editable(root);
              if (render == null) return;
              final at = doc.projection.toSource(render.getPositionForPoint(e.position).offset);
              final revision = doc.revision;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted || doc.disposed || revision != doc.revision) return;
                doc.secondary
                  ..clear()
                  ..addAll(extra);
                doc.addCaret(selection, TextSelection.collapsed(offset: at));
              });
            },
          ),
        ),
      ],
    );
  }
}

class _DecorationPainter extends CustomPainter {
  _DecorationPainter(this.surface, this.doc, this.accent, this.guides, this.unit, this.scroll, this.viewport)
    : super(repaint: scroll);
  final GlobalKey surface;
  final AnsibleEditorDocument doc;
  final Color accent;
  final bool guides;
  final int unit;
  final ScrollController scroll;
  final double viewport;
  @override
  void paint(Canvas canvas, Size size) {
    final root = surface.currentContext?.findRenderObject();
    if (root == null || doc.disposed) return;
    final render = _editable(root);
    if (render == null || !render.hasSize) return;
    final delta = render.localToGlobal(Offset.zero, ancestor: root);
    final paint = Paint();
    Rect caret(int pos) => render.getLocalRectForCaret(TextPosition(offset: pos)).shift(delta);
    void range(int a, int b, Color color) {
      final start = doc.projection.toVisible(a), end = doc.projection.toVisible(b);
      if (start == end) {
        canvas.drawRect(caret(start), paint..color = accent);
        return;
      }
      for (final box in render.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: end))) {
        canvas.drawRect(box.toRect().shift(delta), paint..color = color);
      }
    }

    for (final s in doc.secondary) {
      range(s.start, s.end, accent.withValues(alpha: .34));
    }
    final s = doc.source.selection;
    if (s.isValid && s.isCollapsed) {
      final pairs = doc.structure.pairs;
      final a = pairs.containsKey(s.start) ? s.start : s.start - 1;
      final b = pairs[a];
      if (b != null) {
        for (final i in [a, b]) {
          range(i, i + 1, accent.withValues(alpha: .36));
        }
      }
    }
    if (!guides || !scroll.hasClients || doc.display.text.length > 200000) return;
    final top = scroll.offset;
    final projection = doc.projection;
    var lo = 0, hi = projection.lineNumbers.length;
    Rect? line(int i) {
      final n = projection.lineNumbers[i];
      if (n == null) return null;
      return caret(projection.toVisible(projection.sourceLines[n - 1].start));
    }

    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if ((line(mid)?.bottom ?? double.infinity) < top) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    paint.color = accent.withValues(alpha: .22);
    for (var i = lo; i < projection.lineNumbers.length; i++) {
      final rect = line(i);
      if (rect == null || rect.bottom < top) continue;
      if (rect.top > top + viewport) break;
      final row = projection.sourceLines[projection.lineNumbers[i]! - 1];
      for (var j = 0; j < row.indent && j < 64; j += unit) {
        final x = caret(projection.toVisible(row.start + j)).left;
        canvas.drawLine(Offset(x, rect.top), Offset(x, rect.bottom), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DecorationPainter old) => true;
}

class CodeOverview extends StatelessWidget {
  const CodeOverview({
    super.key,
    required this.scroll,
    required this.doc,
    required this.child,
    required this.sticky,
    required this.map,
    required this.style,
    required this.lineAt,
  });
  final ScrollController scroll;
  final AnsibleEditorDocument doc;
  final Widget child;
  final bool sticky, map;
  final TextStyle style;
  final int Function(double) lineAt;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              child,
              if (sticky)
                Align(
                  alignment: Alignment.topLeft,
                  child: AnimatedBuilder(
                    animation: scroll,
                    builder: (context, _) {
                      if (!scroll.hasClients || scroll.offset <= 8) return const SizedBox.shrink();
                      final n = doc.projection.lineNumbers.elementAtOrNull(lineAt(scroll.offset - 8));
                      if (n == null) return const SizedBox.shrink();
                      final r = doc.regions.where((r) => r.headerLine < n && n <= r.endLine).lastOrNull;
                      if (r == null) return const SizedBox.shrink();
                      final row = doc.projection.sourceLines[r.headerLine - 1];
                      return Material(
                        color: theme.colorScheme.surface,
                        child: InkWell(
                          onTap: () {
                            final visible = doc.projection.lineNumbers.indexOf(r.headerLine);
                            if (visible < 0) return;
                            var a = 0.0, b = scroll.offset;
                            for (var j = 0; j < 20; j++) {
                              final mid = (a + b) / 2;
                              if (lineAt(mid) < visible) {
                                a = mid;
                              } else {
                                b = mid;
                              }
                            }
                            scroll.jumpTo(a);
                          },
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              border: Border(bottom: BorderSide(color: theme.dividerColor)),
                            ),
                            child: Text(
                              '${row.number}    ${row.text.trimLeft()}',
                              style: style,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
        if (map)
          SizedBox(
            width: 60,
            child: LayoutBuilder(
              builder: (context, bounds) {
                void jump(double y) {
                  if (!scroll.hasClients) return;
                  final extent = scroll.position.maxScrollExtent;
                  scroll.jumpTo(
                    (y / bounds.maxHeight * (extent + bounds.maxHeight) - bounds.maxHeight / 2).clamp(0.0, extent),
                  );
                }

                return Semantics(
                  label: context.l10n.editorMinimap,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapDown: (d) => jump(d.localPosition.dy),
                    onVerticalDragUpdate: (d) => jump(d.localPosition.dy),
                    child: CustomPaint(painter: _MapPainter(doc, scroll, theme.colorScheme)),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}

class _MapPainter extends CustomPainter {
  static final _words = RegExp(r'\S+');
  _MapPainter(this.doc, this.scroll, this.scheme) : super(repaint: scroll);
  final AnsibleEditorDocument doc;
  final ScrollController scroll;
  final ColorScheme scheme;
  @override
  void paint(Canvas canvas, Size size) {
    if (doc.disposed || size.height <= 0) return;
    final p = Paint()..color = scheme.onSurface.withValues(alpha: .32);
    final lines = doc.projection.lineNumbers;
    for (var i = 0; i < lines.length; i += (lines.length / size.height).ceil().clamp(1, lines.length)) {
      final n = lines[i];
      if (n == null) continue;
      final line = doc.projection.sourceLines[n - 1];
      final y = i * size.height / lines.length;
      final sample = line.text.substring(0, line.text.length.clamp(0, 90));
      for (final token in _words.allMatches(sample)) {
        canvas.drawLine(Offset(3 + token.start * .6, y), Offset(3 + token.end * .6, y), p);
      }
    }
    if (!scroll.hasClients || !scroll.position.hasContentDimensions) return;
    final ratio = size.height / (scroll.position.maxScrollExtent + size.height);
    canvas.drawRect(
      Rect.fromLTWH(0, scroll.offset * ratio, size.width, size.height * ratio),
      p..color = scheme.primary.withValues(alpha: .16),
    );
  }

  @override
  bool shouldRepaint(_MapPainter old) => true;
}
