import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui show BoxWidthStyle;

import 'package:consolecrypt/automation/ansible_editor_controller.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/editor/code_decorations.dart';
import 'package:consolecrypt/editor/edit_commands.dart';
import 'package:consolecrypt/editor/editor_extensions.dart';
import 'package:consolecrypt/editor/editor_find.dart';
import 'package:consolecrypt/editor/editor_language.dart';
import 'package:consolecrypt/editor/editor_picker.dart';
import 'package:consolecrypt/editor/source_tools.dart';
import 'package:consolecrypt/editor/text_changes.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

export 'ansible_editor_controller.dart' show AnsibleEditorViewController;

/// Pass ONLY the buffer that may be displayed: the root's masked controller
/// while hidden/read-only, or raw controller while explicitly revealed.
/// `controller.text` remains complete canonical save text, never a projection.
class AnsibleCodeEditor extends StatefulWidget {
  const AnsibleCodeEditor({
    super.key,
    required this.controller,
    this.readOnly = false,
    this.path,
    this.baseline,
    this.minimap = false,
    this.sticky = true,
    this.guides = true,
    this.snippets = const {},
    this.grammar,

    this.fieldKey = const ValueKey('automation-editor'),
    this.softWrap = false,
    this.showLineNumbers = true,
    this.enableFolding = true,
    this.highlightSyntax = true,
    this.viewController,
    this.onChanged,
    this.onCopySelection,
    this.focusNode,
    this.foldTooltip,
    this.limitMessage,
    this.fontSize,
    this.fontFamily,
    this.fontFallback,
    this.onZoom,
    this.editShortcuts,
    this.maxBytes = 1024 * 1024,
  });
  final Map<ShortcutActivator, VoidCallback> Function(AnsibleCodeEditorState)? editShortcuts;
  final bool minimap, sticky, guides;
  final Map<String, String> snippets;
  final List<GrammarRule>? grammar;
  final TextEditingController controller;
  final bool softWrap;
  final bool readOnly, showLineNumbers, enableFolding, highlightSyntax;
  final String? path, limitMessage, baseline;
  final double? fontSize;
  final String? fontFamily;
  final List<String>? fontFallback;
  final ValueChanged<double>? onZoom;
  final int maxBytes;
  final Key fieldKey;
  final FocusNode? focusNode;
  final AnsibleEditorViewController? viewController;
  final ValueChanged<String>? onChanged;

  /// Host applies the app clipboard policy to canonical displayed source and
  /// reports success. Missing/failed callbacks never copy or remove selection.
  final Future<bool> Function(String text)? onCopySelection;
  final String Function(bool collapsed, int hiddenLines)? foldTooltip;
  @override
  State<AnsibleCodeEditor> createState() => AnsibleCodeEditorState();
}

class AnsibleCodeEditorState extends State<AnsibleCodeEditor> {
  GlobalKey<EditorFindState> findKey = GlobalKey<EditorFindState>();
  void replaceBuffer(String value) => document.replaceSource(0, document.source.text.length, value);
  void find([FindMode mode = FindMode.find]) => findKey.currentState?.open(mode);

  void jump(int offset, {int? end}) {
    if (offset < 0 || offset > document.source.text.length) return;
    document.selectRange(offset, end ?? offset);
    (widget.focusNode ?? ownFocus).requestFocus();
    _reveal();
  }

  bool _expandSnippet() {
    final s = document.selectedSource;
    if (!s.isCollapsed || document.secondary.isNotEmpty || document.source.value.isComposingRangeValid) return false;
    final text = document.source.text;
    final start = s.start == 0 ? 0 : text.lastIndexOf('\n', s.start - 1) + 1;
    final prefix = text.substring(start, s.start).trimLeft();
    if (prefix.isEmpty || prefix.length > 120) return false;
    final lang = document.display.language;
    final alias = switch (prefix) {
      'task' => 'Ansible · task',
      'compose' => 'Docker Compose · service',
      'k8s' => 'Kubernetes · Service',
      _ => prefix,
    };
    final body = widget.snippets[prefix] ?? templatesFor(lang)[alias];
    if (body == null) return false;
    document.insertTemplate(body, prefix: prefix.length);
    return true;
  }

  Future<void> suggest({bool snippetsOnly = false}) async {
    final doc = document;
    if (doc.readOnly) return;
    final selected = doc.selectedSource;
    final prefix = !snippetsOnly && selected.isCollapsed
        ? RegExp(r'[\w.-]+$').firstMatch(doc.source.text.substring(0, selected.start))?.group(0) ?? ''
        : '';
    final lang = doc.display.language;
    final items = <EditorChoice<String>>[
      if (!snippetsOnly)
        for (final word in suggestWords(doc.source.text, lang, prefix)) (name: word, detail: '', value: word),
      for (final entry in {...templatesFor(lang), ...widget.snippets}.entries)
        if (snippetsOnly || entry.key.toLowerCase().contains(prefix.toLowerCase()))
          (name: entry.key, detail: context.l10n.navSnippets, value: entry.value),
    ];
    final rev = doc.revision;
    final value = await pickEditorItem(
      context,
      snippetsOnly ? context.l10n.editorSnippet : context.l10n.editorComplete,
      items,
    );
    if (!mounted || doc.disposed || value == null || doc.revision != rev || doc.selectedSource != selected) return;
    doc.insertTemplate(value, prefix: prefix.length);
    (widget.focusNode ?? ownFocus).requestFocus();
    _reveal();
  }

  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !vertical.hasClients) return;
      final selection = document.display.selection;
      if (!selection.isValid) return;
      final text = document.display.text;
      final index = '\n'.allMatches(text.substring(0, selection.start)).length;
      final height = MediaQuery.textScalerOf(context).scale(fontSize) * 1.5;
      final y = widget.softWrap && index < _lineTops.length ? _lineTops[index] : index * height;
      vertical.jumpTo((y - vertical.position.viewportDimension * .35).clamp(0.0, vertical.position.maxScrollExtent));
      if (horizontal.hasClients) {
        final start = selection.start == 0 ? 0 : text.lastIndexOf('\n', selection.start - 1) + 1;
        final painter = TextPainter(
          text: TextSpan(
            text: text.substring(start, selection.start),
            style: GlassTokens.of(context).typography.mono
                .copyWith(fontSize: fontSize, fontFamily: widget.fontFamily, fontFamilyFallback: widget.fontFallback),
          ),
          textDirection: TextDirection.ltr,
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        horizontal.jumpTo(
          (painter.width - horizontal.position.viewportDimension * .35).clamp(0.0, horizontal.position.maxScrollExtent),
        );
        painter.dispose();
      }
    });
  }

  double standaloneSize = 13;
  double get fontSize => widget.fontSize ?? standaloneSize;
  late AnsibleEditorDocument document;
  final vertical = ScrollController(), horizontal = ScrollController();
  final ownFocus = FocusNode();
  @override
  void initState() {
    super.initState();
    _create();
  }

  void _create() {
    findKey = GlobalKey<EditorFindState>();
    document = AnsibleEditorDocument(
      widget.controller,
      language: widget.path == null ? 'yaml' : editorLanguage(widget.path!) ?? 'plain',
      maxBytes: widget.maxBytes,
      readOnly: widget.readOnly,
      onChanged: widget.onChanged,
    )..addListener(_changed);
    widget.viewController?.attach(document);
    _refreshMarks();
  }

  Timer? _compareTimer;
  int _revision = -1;
  Map<int, GlassTone> _marks = {};
  void _changed() {
    if (mounted) {
      if (document.revision != _revision) _refreshMarks();
      setState(() {});
    }
  }

  void _refreshMarks() {
    _compareTimer?.cancel();
    _marks = {};
    final doc = document, before = widget.baseline;
    final revision = _revision = doc.revision;
    if (before == null || before == doc.source.text) return;
    _compareTimer = Timer(const Duration(milliseconds: 450), () async {
      final changes = await compareLines(before, doc.source.text);
      if (!mounted || doc.disposed || doc.revision != revision || widget.baseline != before || changes == null) return;
      final marks = <int, GlassTone>{};
      for (final change in changes) {
        if (change.start == change.end) {
          marks[(change.start + 1).clamp(1, doc.projection.sourceLines.length)] = GlassTone.danger;
        } else {
          for (var line = change.start; line < change.end; line++) {
            marks[line + 1] = change.oldStart == change.oldEnd ? GlassTone.success : GlassTone.accent;
          }
        }
      }
      setState(() => _marks = marks);
    });
  }

  void _destroy() {
    widget.viewController?.attach(null);
    document.removeListener(_changed);
    document.dispose();
  }

  @override
  void didUpdateWidget(covariant AnsibleCodeEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.controller, oldWidget.controller)) {
      oldWidget.viewController?.attach(null);
      document.removeListener(_changed);
      document.dispose();
      _create();
    } else {
      if (oldWidget.viewController != widget.viewController) {
        oldWidget.viewController?.attach(null);
        widget.viewController?.attach(document);
      }
      document
        ..readOnly = widget.readOnly
        ..onChanged = widget.onChanged;
      if (widget.baseline != oldWidget.baseline) _refreshMarks();
      if (widget.path != oldWidget.path) {
        document.language = widget.path == null ? 'yaml' : editorLanguage(widget.path!) ?? 'plain';
        document.reset();
      }
      if (!widget.enableFolding && oldWidget.enableFolding) document.expandAll();
    }
  }

  @override
  void dispose() {
    _compareTimer?.cancel();
    _destroy();
    vertical.dispose();
    horizontal.dispose();
    ownFocus.dispose();
    super.dispose();
  }

  Future<void> _copy({bool cut = false}) async {
    final doc = document;
    if (doc.disposed || cut && widget.readOnly) return;
    final selection = doc.selectedSource;
    if (selection.isCollapsed) return;
    final revision = doc.revision;
    final copy = widget.onCopySelection;
    if (copy == null) return;
    bool copied;
    try {
      copied = await copy(doc.selectedText);
    } catch (_) {
      // The host owns copy failure feedback. A failed write must not cut data.
      return;
    }
    if (copied &&
        cut &&
        mounted &&
        identical(doc, document) &&
        !doc.disposed &&
        revision == doc.revision &&
        selection == doc.selectedSource &&
        !widget.readOnly) {
      doc.replaceSelection('');
    }
  }

  Future<void> _paste() async {
    if (widget.readOnly) return;
    final doc = document, revision = document.revision, selection = document.selectedSource;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted ||
        !identical(doc, document) ||
        doc.disposed ||
        widget.readOnly ||
        doc.revision != revision ||
        selection != doc.selectedSource) {
      return;
    }
    if (data?.text case final String text) doc.replaceSelection(text);
  }

  Widget _toolbar(BuildContext context, EditableTextState state) {
    final items = <ContextMenuButtonItem>[];
    for (final item in state.contextMenuButtonItems) {
      final VoidCallback? callback = switch (item.type) {
        ContextMenuButtonType.copy when widget.onCopySelection != null => () => unawaited(_copy()),
        ContextMenuButtonType.cut when !widget.readOnly && widget.onCopySelection != null => () => unawaited(
          _copy(cut: true),
        ),
        ContextMenuButtonType.paste when !widget.readOnly => () => unawaited(_paste()),
        ContextMenuButtonType.selectAll => document.selectAll,
        ContextMenuButtonType.delete when !widget.readOnly => () => document.replaceSelection(''),
        _ => null,
      };
      // Share/search/look-up must not export the synthetic projection or bypass
      // canonical/masked copy policy through a platform-specific action.
      if (callback != null) {
        items.add(
          ContextMenuButtonItem(
            type: item.type,
            label: item.label,
            onPressed: () {
              state.hideToolbar();
              callback();
            },
          ),
        );
      }
    }
    return AdaptiveTextSelectionToolbar.buttonItems(anchors: state.contextMenuAnchors, buttonItems: items);
  }

  (String, TextStyle, TextScaler)? _measured;
  double _width = 0;

  double _textWidth(TextStyle style, TextScaler scaler) {
    final text = document.display.text;
    final measurement = (text, style, scaler);
    if (measurement == _measured) return _width;
    final double contentWidth;
    if (text.length > 200000) {
      // Avoid a second paragraph layout for the large-file plain-text path.
      // Conservative width prevents wrapping; EditableText owns actual layout.
      final longest = document.projection.sourceLines.fold<int>(0, (max, line) => math.max(max, line.text.length));
      contentWidth = longest * scaler.scale(fontSize) * 1.2 + 32;
    } else {
      final metrics = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
      )..layout();
      contentWidth = metrics.width + 32;
      metrics.dispose();
    }
    _measured = measurement;
    return _width = contentWidth;
  }

  (String, TextStyle, TextScaler, double, String?, bool)? _wrapMeasurement;
  List<double> _lineTops = const [];

  List<double> _wrappedTops(BuildContext context, TextStyle style, double width) {
    final display = document.display, scaler = MediaQuery.textScalerOf(context);
    final key = (display.text, style, scaler, width, display.language, display.highlight);
    if (key == _wrapMeasurement) return _lineTops;
    final painter = TextPainter(
      text: display.buildTextSpan(context: context, style: style, withComposing: false),
      strutStyle: StrutStyle.fromTextStyle(style, forceStrutHeight: true),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      textWidthBasis: TextWidthBasis.parent,
    )..layout(maxWidth: math.max(0, width - 24 - 3)); // Field padding and caret margin.
    try {
      final tops = <double>[0];
      final lines = painter.computeLineMetrics();
      for (var i = 1; i < lines.length; i++) {
        if (lines[i - 1].hardBreak) tops.add(lines[i].baseline - lines[i].ascent);
      }
      tops.add(painter.height);
      _wrapMeasurement = key;
      return _lineTops = tops;
    } finally {
      painter.dispose();
    }
  }

  int _firstVisible(double top, int count, double Function(int) lineTop) {
    int low = 0, high = count;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (lineTop(mid + 1) <= top) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = GlassTokens.of(context);
    final style = tokens.typography.mono.copyWith(
      fontSize: fontSize,
      fontFamily: widget.fontFamily,
      fontFamilyFallback: widget.fontFallback,
      height: 1.5,
    );
    final lineHeight = MediaQuery.textScalerOf(context).scale(fontSize) * 1.5;
    document.display
      ..highlight = widget.highlightSyntax
      ..grammar = widget.grammar
      ..language = widget.path == null ? 'yaml' : editorLanguage(widget.path!);
    final contentWidth = widget.softWrap ? 0.0 : _textWidth(style, MediaQuery.textScalerOf(context));
    final digits = math.max(2, '${document.projection.sourceLines.length}'.length);
    final gutterWidth =
        (widget.showLineNumbers ? digits * MediaQuery.textScalerOf(context).scale(fontSize) * .75 + 12 : 0) +
        (widget.enableFolding ? 24 : 0);
    final language = document.display.language;
    final unit = indentUnit(document.source.text, widget.path == null ? null : language);
    final marker = commentMarker(language);
    final actions = <Type, Action<Intent>>{
      if (!widget.readOnly)
        _IndentIntent: CallbackAction<_IndentIntent>(
          onInvoke: (intent) {
            if (!intent.outdent && (document.advanceStop() || _expandSnippet())) {
              _reveal();
              return null;
            }
            document.indent(outdent: intent.outdent, width: unit == '\t' ? 4 : unit.length, tabs: unit == '\t');
            return null;
          },
        ),
      _EditorZoomIntent: CallbackAction<_EditorZoomIntent>(
        onInvoke: (intent) {
          final next = (fontSize + intent.delta).clamp(8.0, 32.0);
          if (widget.onZoom case final zoom?) {
            zoom(intent.delta);
          } else if (next != fontSize) {
            setState(() => standaloneSize = next);
          }
          return null;
        },
      ),
      CopySelectionTextIntent: CallbackAction<CopySelectionTextIntent>(
        onInvoke: (intent) {
          unawaited(_copy(cut: intent.collapseSelection));
          return null;
        },
      ),
      PasteTextIntent: CallbackAction<PasteTextIntent>(
        onInvoke: (_) {
          unawaited(_paste());
          return null;
        },
      ),
      SelectAllTextIntent: CallbackAction<SelectAllTextIntent>(
        onInvoke: (_) {
          document.selectAll();
          return null;
        },
      ),
      UndoTextIntent: CallbackAction<UndoTextIntent>(
        onInvoke: (_) {
          document.undo();
          return null;
        },
      ),
      RedoTextIntent: CallbackAction<RedoTextIntent>(
        onInvoke: (_) {
          document.redo();
          return null;
        },
      ),
    };
    return CallbackShortcuts(
      bindings: {
        if (document.secondary.isNotEmpty || document.stops.isNotEmpty)
          const SingleActivator(LogicalKeyboardKey.escape): document.clearExtras,
        if (widget.editShortcuts case final shortcuts?)
          ...shortcuts(this)
        else ...{
          if (!widget.readOnly)
            for (final copy in [false, true]) ...{
              SingleActivator(LogicalKeyboardKey.arrowUp, alt: true, shift: copy): () =>
                  document.lines(-1, duplicate: copy),
              SingleActivator(LogicalKeyboardKey.arrowDown, alt: true, shift: copy): () =>
                  document.lines(1, duplicate: copy),
            },
          for (final meta in [false, true]) ...{
            SingleActivator(LogicalKeyboardKey.keyF, control: !meta, meta: meta): () => find(),
            SingleActivator(LogicalKeyboardKey.keyG, control: !meta, meta: meta): () => find(FindMode.line),
            SingleActivator(LogicalKeyboardKey.bracketLeft, control: !meta, meta: meta, shift: true):
                document.foldCurrent,
            if (!widget.readOnly) ...{
              SingleActivator(LogicalKeyboardKey.keyD, control: !meta, meta: meta): document.selectNext,
              SingleActivator(LogicalKeyboardKey.space, control: !meta, meta: meta): () => suggest(),
              SingleActivator(
                meta ? LogicalKeyboardKey.keyF : LogicalKeyboardKey.keyH,
                control: !meta,
                meta: meta,
                alt: meta,
              ): () =>
                  find(FindMode.replace),
              if (marker != null)
                SingleActivator(LogicalKeyboardKey.slash, control: !meta, meta: meta): () => document.comment(marker),
            },
          },
        },
      },
      child: Container(
        key: const ValueKey('ansible-editor-frame'),
        clipBehavior: Clip.hardEdge,
        decoration: BoxDecoration(color: tokens.surfaces.paper, borderRadius: BorderRadius.circular(8)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            EditorFind(
              key: findKey,
              document: document,
              onClose: () => (widget.focusNode ?? ownFocus).requestFocus(),
              reveal: _reveal,
            ),
            if (document.editRejected)
              Text(
                widget.limitMessage ?? context.l10n.errorPayloadTooLarge,
                style: TextStyle(color: tokens.palette.danger),
              ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, bounds) {
                  final available = math.max(
                    0.0,
                    bounds.maxWidth - gutterWidth - (widget.minimap && bounds.maxWidth >= 320 ? 60 : 0),
                  );
                  final width = widget.softWrap ? available : math.max(math.max(80.0, available), contentWidth);
                  final tops = widget.softWrap && (gutterWidth > 0 || widget.minimap)
                      ? _wrappedTops(context, style, width)
                      : null;
                  final count = document.projection.lineNumbers.length;
                  double lineTop(int i) => tops != null && i < tops.length ? tops[i] : i * lineHeight;
                  return CodeOverview(
                    doc: document,
                    scroll: vertical,
                    sticky: widget.sticky,
                    map: widget.minimap && bounds.maxWidth >= 320,
                    style: style,
                    lineAt: (y) => _firstVisible(y, count, lineTop),
                    lineHeight: lineHeight,
                    lineTop: lineTop,
                    child: Scrollbar(
                      controller: vertical,
                      child: CustomScrollView(
                        controller: vertical,
                        slivers: [
                          SliverToBoxAdapter(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (gutterWidth > 0)
                                  SizedBox(
                                    width: gutterWidth.toDouble(),
                                    height: lineTop(count) + 16,
                                    child: AnimatedBuilder(
                                      animation: vertical,
                                      builder: (context, _) {
                                        final offset = (vertical.hasClients ? vertical.offset : 0.0) - 8;
                                        final first = _firstVisible(offset, count, lineTop);
                                        return Stack(
                                          children: [
                                            for (
                                              var i = first;
                                              i < count && lineTop(i) < offset + bounds.maxHeight + lineHeight;
                                              i++
                                            )
                                              Positioned(
                                                top: 8 + lineTop(i),
                                                left: 0,
                                                right: 0,
                                                child: _gutter(context, i, lineHeight, style),
                                              ),
                                          ],
                                        );
                                      },
                                    ),
                                  ),
                                Expanded(
                                  child: SingleChildScrollView(
                                    controller: horizontal,
                                    scrollDirection: Axis.horizontal,
                                    child: SizedBox(
                                      width: width,
                                      child: Shortcuts(
                                        shortcuts: {
                                          if (!widget.readOnly) ...const {
                                            SingleActivator(LogicalKeyboardKey.tab): _IndentIntent(false),
                                            SingleActivator(LogicalKeyboardKey.tab, shift: true): _IndentIntent(true),
                                          },
                                          ...const <ShortcutActivator, Intent>{
                                            SingleActivator(LogicalKeyboardKey.equal, control: true): _EditorZoomIntent(
                                              1,
                                            ),
                                            SingleActivator(LogicalKeyboardKey.equal, control: true, shift: true):
                                                _EditorZoomIntent(1),
                                            SingleActivator(LogicalKeyboardKey.add, control: true): _EditorZoomIntent(
                                              1,
                                            ),
                                            SingleActivator(LogicalKeyboardKey.add, control: true, shift: true):
                                                _EditorZoomIntent(1),
                                            SingleActivator(LogicalKeyboardKey.numpadAdd, control: true):
                                                _EditorZoomIntent(1),
                                            SingleActivator(LogicalKeyboardKey.minus, control: true): _EditorZoomIntent(
                                              -1,
                                            ),
                                            SingleActivator(LogicalKeyboardKey.numpadSubtract, control: true):
                                                _EditorZoomIntent(-1),
                                            SingleActivator(LogicalKeyboardKey.equal, meta: true): _EditorZoomIntent(1),
                                            SingleActivator(LogicalKeyboardKey.equal, meta: true, shift: true):
                                                _EditorZoomIntent(1),
                                            SingleActivator(LogicalKeyboardKey.add, meta: true): _EditorZoomIntent(1),
                                            SingleActivator(LogicalKeyboardKey.add, meta: true, shift: true):
                                                _EditorZoomIntent(1),
                                            SingleActivator(LogicalKeyboardKey.numpadAdd, meta: true):
                                                _EditorZoomIntent(1),
                                            SingleActivator(LogicalKeyboardKey.minus, meta: true): _EditorZoomIntent(
                                              -1,
                                            ),
                                            SingleActivator(LogicalKeyboardKey.numpadSubtract, meta: true):
                                                _EditorZoomIntent(-1),
                                          },
                                        },
                                        child: Actions(
                                          actions: actions,
                                          child: CodeDecorations(
                                            doc: document,
                                            unit: unit.length,
                                            guides: widget.guides,
                                            scroll: vertical,
                                            viewport: bounds.maxHeight,
                                            child: TextField(
                                              key: widget.fieldKey,
                                              controller: document.display,
                                              inputFormatters:
                                                  widget.readOnly ||
                                                      language == null ||
                                                      document.collapsed.isNotEmpty ||
                                                      document.secondary.isNotEmpty
                                                  ? null
                                                  : [CodePairs(unit, language)],
                                              focusNode: widget.focusNode ?? ownFocus,
                                              readOnly: widget.readOnly,
                                              selectionWidthStyle: ui.BoxWidthStyle.tight,
                                              maxLines: null,
                                              minLines: 1,
                                              style: style,
                                              strutStyle: StrutStyle.fromTextStyle(style, forceStrutHeight: true),
                                              textAlignVertical: TextAlignVertical.top,
                                              textDirection: TextDirection.ltr,
                                              autocorrect: false,
                                              enableSuggestions: false,
                                              enableIMEPersonalizedLearning: false,
                                              smartDashesType: SmartDashesType.disabled,
                                              smartQuotesType: SmartQuotesType.disabled,
                                              contextMenuBuilder: _toolbar,
                                              decoration: const InputDecoration(
                                                filled: false,
                                                border: InputBorder.none,
                                                enabledBorder: InputBorder.none,
                                                focusedBorder: InputBorder.none,
                                                disabledBorder: InputBorder.none,
                                                isDense: true,
                                                contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          SliverFillRemaining(
                            hasScrollBody: false,
                            child: MouseRegion(
                              cursor: SystemMouseCursors.text,
                              child: GestureDetector(
                                excludeFromSemantics: true,
                                behavior: HitTestBehavior.opaque,
                                onTap: () {
                                  document.display.selection = TextSelection.collapsed(
                                    offset: document.display.text.length,
                                  );
                                  (widget.focusNode ?? ownFocus).requestFocus();
                                },
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _gutter(BuildContext context, int index, double height, TextStyle style) {
    final number = document.projection.lineNumbers[index];
    final region = number == null ? null : document.regions.where((region) => region.headerLine == number).firstOrNull;
    final folded = region != null && document.collapsed.contains(region.headerOffset);
    final local = MaterialLocalizations.of(context);
    return SizedBox(
      height: height,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          if (_marks[number] case final tone?)
            SizedBox(
              width: 3,
              height: height,
              child: ColoredBox(color: GlassTokens.of(context).palette.tone(tone)),
            ),
          if (widget.showLineNumbers)
            Expanded(
              child: ExcludeSemantics(
                child: Text(
                  number?.toString() ?? '…',
                  key: ValueKey('ansible-line-$index'),
                  textAlign: TextAlign.right,
                  strutStyle: StrutStyle.fromTextStyle(style, forceStrutHeight: true),
                  style: style.copyWith(color: GlassTokens.of(context).secondaryLabel),
                ),
              ),
            ),
          if (widget.enableFolding)
            SizedBox(
              width: 24,
              height: height,
              child: region == null
                  ? null
                  : Tooltip(
                      message:
                          widget.foldTooltip?.call(folded, region.hiddenLines) ??
                          '${folded ? local.collapsedIconTapHint : local.expandedIconTapHint} (${region.hiddenLines})',
                      child: IconButton(
                        key: ValueKey('ansible-fold-$number'),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        iconSize: 16,
                        onPressed: () => document.toggleFold(number!),
                        icon: Icon(folded ? Icons.chevron_right : Icons.expand_more),
                      ),
                    ),
            ),
        ],
      ),
    );
  }
}

class _EditorZoomIntent extends Intent {
  const _EditorZoomIntent(this.delta);
  final double delta;
}

class _IndentIntent extends Intent {
  const _IndentIntent(this.outdent);
  final bool outdent;
}
