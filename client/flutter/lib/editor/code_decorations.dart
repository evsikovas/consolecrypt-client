import 'dart:math' as math;

import 'package:consolecrypt/automation/ansible_editor_controller.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:flutter/gestures.dart' show DragStartBehavior;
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
    required this.mapWidth,
    required this.style,
    required this.lineAt,
    required this.lineHeight,
    required this.lineTop,
  });
  final ScrollController scroll;
  final AnsibleEditorDocument doc;
  final Widget child;
  final bool sticky;
  final double mapWidth;
  final TextStyle style;
  final int Function(double) lineAt;
  final double lineHeight;
  final double Function(int) lineTop;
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
        if (mapWidth > 0)
          SizedBox(
            width: mapWidth,
            child: _Minimap(overview: this),
          ),
      ],
    );
  }
}

// Adapted from RSCode's minimap.rs and minimap_view.rs. A short document keeps
// its natural row pitch. Only a document taller than the track is sampled.
class MinimapLayout {
  MinimapLayout(double height, double rows, this.viewport, this.extent)
    : track = math.min(math.max(0.0, height - 2 * inset), rows * 4);
  final double track, viewport, extent;
  static const inset = 4.0;
  // Use the same pane width for wrapping, hit testing and painting in split editors.
  static double widthFor(double paneWidth) => paneWidth < 320 ? 0 : math.min(180.0, paneWidth / 4);
  double get thumb => extent <= 0 ? 0 : (track * viewport / (extent + viewport)).clamp(math.min(track, 8.0), track);
  double top(double offset) => inset + (extent <= 0 ? 0 : (track - thumb) * (offset / extent).clamp(0.0, 1.0));
  double offset(double y, double anchor) =>
      track <= thumb ? 0 : extent * ((y - inset - anchor) / (track - thumb)).clamp(0.0, 1.0);
}

class _Minimap extends StatefulWidget {
  const _Minimap({required this.overview});
  final CodeOverview overview;
  @override
  State<_Minimap> createState() => _MinimapState();
}

class _MinimapState extends State<_Minimap> {
  double? anchor;
  @override
  Widget build(BuildContext context) {
    final view = widget.overview;
    final colors = Theme.of(context).colorScheme;
    final scroll = view.scroll;
    final lines = view.doc.projection.lineNumbers.length;
    final rows = view.lineTop(lines) / view.lineHeight;
    return LayoutBuilder(
      builder: (context, bounds) {
        MinimapLayout layout() {
          final pos = scroll.hasClients ? scroll.position : null;
          return MinimapLayout(
            bounds.maxHeight,
            rows,
            bounds.maxHeight,
            pos != null && pos.hasContentDimensions ? pos.maxScrollExtent : 0,
          );
        }

        void move(double y) {
          final metrics = layout();
          if (metrics.extent <= 0 || anchor == null) return;
          scroll.jumpTo(metrics.offset(y, anchor!));
        }

        void down(double y) {
          final metrics = layout();
          if (metrics.extent <= 0) return;
          final delta = y - metrics.top(scroll.offset);
          if (delta >= 0 && delta <= metrics.thumb) {
            anchor = delta;
          } else {
            anchor = metrics.thumb / 2;
            move(y);
          }
        }

        return Semantics(
          label: context.l10n.editorMinimap,
          child: GestureDetector(
            key: const ValueKey('editor-minimap'),
            behavior: HitTestBehavior.opaque,
            dragStartBehavior: DragStartBehavior.down,
            onTapDown: (d) => down(d.localPosition.dy),
            onVerticalDragStart: (d) => down(d.localPosition.dy),
            onVerticalDragUpdate: (d) => move(d.localPosition.dy),
            // Keep the token raster cached while only the viewport moves.
            child: Stack(
              fit: StackFit.expand,
              children: [
                RepaintBoundary(child: CustomPaint(painter: _MapPainter(view, colors, layout, rows), isComplex: true)),
                CustomPaint(painter: _MapViewport(scroll, colors, layout)),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _MapPainter extends CustomPainter {
  _MapPainter(this.view, this.scheme, this.layout, this.rows);
  final CodeOverview view;
  final ColorScheme scheme;
  final MinimapLayout Function() layout;
  final double rows;
  static final _tokens = RegExp(r'\s+|[\w]+|[^\w\s]+');
  static const _columns = 70;
  @override
  void paint(Canvas canvas, Size size) {
    final doc = view.doc;
    if (doc.disposed || size.height <= 8 || rows <= 0) return;
    final metrics = layout();
    final paint = Paint()..isAntiAlias = false;
    final pitch = metrics.track / rows;
    final columnWidth = (size.width - 2 * MinimapLayout.inset) / _columns;
    final strokeHeight = (pitch * .75).clamp(1.0, 3.0);
    final samples = math.min(rows.round(), math.max(1, metrics.track.floor()));
    final projection = doc.projection;
    final selection = doc.selectedSource;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (var i = 0; i < samples; i++) {
      final visual = samples == 1 ? 0 : (i * (rows.round() - 1) / (samples - 1)).round();
      final index = view.lineAt((visual + .5) * view.lineHeight);
      if (index >= projection.lineNumbers.length) break;
      final number = projection.lineNumbers[index];
      final y = MinimapLayout.inset + visual * pitch;
      if (number == null) {
        canvas.drawRect(
          Rect.fromLTWH(MinimapLayout.inset, y, 6 * columnWidth, strokeHeight),
          paint..color = scheme.primary,
        );
        continue;
      }
      final row = projection.sourceLines[number - 1];
      final wraps = math.max(1, ((view.lineTop(index + 1) - view.lineTop(index)) / view.lineHeight).round());
      final segment = (visual - view.lineTop(index) / view.lineHeight).round().clamp(0, wraps - 1);
      final width = (row.text.length / wraps).ceil();
      final start = segment * width;
      if (start >= row.text.length) continue;
      final sample = row.text.substring(start, math.min(row.text.length, start + math.min(width, _columns)));
      final selected =
          selection.isValid &&
          selection.start <= row.start + start + sample.length &&
          selection.end >= row.start + start;
      if (selected) {
        canvas.drawRect(
          Rect.fromLTWH(0, y, size.width, math.max(1.0, pitch)),
          paint..color = scheme.primary.withValues(alpha: .28),
        );
      }
      var column = 0;
      for (final token in _tokens.allMatches(sample)) {
        final text = token[0]!;
        final left = column;
        column += text.length + 3 * '\t'.allMatches(text).length;
        if (text.trim().isEmpty) continue;
        final key = sample.startsWith(':', token.end);
        paint.color = (key || selected ? scheme.primary : scheme.onSurface).withValues(alpha: selected ? .98 : .67);
        canvas.drawRect(
          Rect.fromLTWH(
            MinimapLayout.inset + left * columnWidth,
            y,
            math.max(1.0, (column - left - .2) * columnWidth),
            strokeHeight,
          ),
          paint,
        );
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MapPainter old) => true;
}

class _MapViewport extends CustomPainter {
  _MapViewport(this.scroll, this.scheme, this.layout) : super(repaint: scroll);
  final ScrollController scroll;
  final ColorScheme scheme;
  final MinimapLayout Function() layout;

  @override
  void paint(Canvas canvas, Size size) {
    final metrics = layout();
    final paint = Paint();
    if (metrics.extent > 0) {
      final top = metrics.top(scroll.offset);
      canvas.drawRect(
        Rect.fromLTWH(0, top, size.width, metrics.thumb),
        paint..color = scheme.onSurface.withValues(alpha: .13),
      );
      canvas.drawRect(Rect.fromLTWH(0, top, 2, metrics.thumb), paint..color = scheme.primary.withValues(alpha: .78));
    }
  }

  @override
  bool shouldRepaint(_MapViewport old) => true;
}
