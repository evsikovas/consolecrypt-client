import 'dart:async';
import 'dart:convert';

import 'package:consolecrypt/automation/ansible_code_editor.dart';
import 'package:consolecrypt/core/l10n/error_messages.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/core/util/formatting.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/editor/editor_toolbar_button.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/editor/workspace_code_editor.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

const logPageSize = 32 * 1024;

/// Adjacent pages choose the same boundary, even inside a UTF-8 sequence
/// or CRLF. Each read is independent of the total length of the file.
Future<({String text, int size})> readLogPage(ProjectFiles files, String path, int offset) async {
  // Look one byte behind and a short distance ahead to avoid cutting
  // typical log entries. Very long lines still have a bounded fallback.
  const lookAhead = 1024;
  final prefix = offset == 0 ? 0 : 1;
  final part = await files.readWindow(path, offset - prefix, prefix + logPageSize + lookAhead);
  final bytes = part.bytes;
  int boundary(int position) {
    if (position >= bytes.length) return bytes.length;
    if (position == 0 || bytes[position - 1] == 10) return position;
    final limit = (position + lookAhead).clamp(0, bytes.length);
    for (var i = position; i < limit; i++) {
      if (bytes[i] == 10) return i + 1;
    }
    var index = position;
    while (index < bytes.length && (bytes[index] & 0xc0) == 0x80) {
      if (++index - position > 3) throw const FormatException();
    }
    return index;
  }

  final start = boundary(prefix);
  final end = boundary(prefix + logPageSize);
  final text = utf8.decode(bytes.sublist(start, end));
  if (text.contains('\x00')) throw const FormatException();
  return (text: text, size: part.size);
}

class LargeFileViewer extends ConsumerStatefulWidget {
  const LargeFileViewer({
    required this.files,
    required this.path,
    required this.initialSize,
    required this.active,
    super.key,
  });
  final ProjectFiles files;
  final String path;
  final int initialSize;
  final bool active;

  @override
  ConsumerState<LargeFileViewer> createState() => _LargeFileViewerState();
}

class _LargeFileViewerState extends ConsumerState<LargeFileViewer> {
  final buffer = TextEditingController();
  final editor = GlobalKey<AnsibleCodeEditorState>();
  final view = EditorViewOptions()
    ..sticky = false
    ..guides = false;
  late int size = widget.initialSize;
  int offset = 0;
  bool loading = false, follow = false;
  Object? failure;
  bool get failed => failure != null;
  double? dragging;
  Timer? timer;

  int get last => (size - logPageSize).clamp(0, size);

  @override
  void initState() {
    super.initState();
    if (widget.active) unawaited(load(0));
  }

  @override
  void didUpdateWidget(LargeFileViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active == oldWidget.active) return;
    if (widget.active) {
      unawaited(load(offset, tail: follow, refresh: true));
    }
    schedule();
  }

  void schedule() {
    timer?.cancel();
    if (widget.active && follow && !loading && dragging == null) {
      timer = Timer(const Duration(seconds: 2), () => load(last, tail: true, refresh: true));
    }
  }

  Future<void> load(int position, {bool tail = false, bool refresh = false}) async {
    if (loading || !widget.active) return;
    timer?.cancel();
    setState(() => loading = true);
    try {
      if (refresh || tail) {
        final current = await widget.files.fileSize(widget.path);
        if (!mounted || !widget.active) return;
        size = current;
      }
      var target = tail ? last : position.clamp(0, last);
      var page = await readLogPage(widget.files, widget.path, target);
      if (!mounted || !widget.active) return;
      size = page.size;
      if (target > last) {
        // A rotated or truncated log can shrink between stat and read.
        target = last;
        page = await readLogPage(widget.files, widget.path, target);
        if (!mounted || !widget.active) return;
        size = page.size;
      }
      final moved = target != offset;
      offset = target;
      failure = null;
      if (buffer.text != page.text) buffer.text = page.text;
      if (moved || tail || !refresh) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final scroll = editor.currentState?.vertical;
          if (mounted && widget.active && scroll != null && scroll.hasClients) {
            scroll.jumpTo(tail ? scroll.position.maxScrollExtent : 0);
          }
        });
      }
    } catch (error) {
      if (mounted) {
        failure = error;
        offset = position.clamp(0, last);
        follow = false;
        buffer.clear();
      }
    } finally {
      if (mounted) {
        setState(() => loading = false);
        schedule();
      }
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    buffer.dispose();
    super.dispose();
  }

  void seek(int target, {bool tail = false}) {
    follow = false;
    unawaited(load(target, tail: tail));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final position = dragging ?? offset.toDouble();
    final canGoBack = offset > 0 && !loading;
    final canGoForward = offset < last && !loading;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.center,
            spacing: 8,
            children: [
              Text('${l.editorViewOnly} · ${formatBytes(l, size)}', style: Theme.of(context).textTheme.bodySmall),
              Wrap(
                children: [
                  EditorToolbarButton(
                    icon: Icons.first_page,
                    tooltip: l.editorViewFirst,
                    onPressed: loading ? null : () => seek(0),
                  ),
                  EditorToolbarButton(
                    icon: Icons.chevron_left,
                    tooltip: l.editorViewPrev,
                    onPressed: canGoBack ? () => seek(offset - logPageSize) : null,
                  ),
                  EditorToolbarButton(
                    icon: Icons.chevron_right,
                    tooltip: l.editorViewNext,
                    onPressed: canGoForward ? () => seek(offset + logPageSize) : null,
                  ),
                  EditorToolbarButton(
                    icon: Icons.last_page,
                    tooltip: l.editorViewLast,
                    onPressed: loading ? null : () => seek(last, tail: true),
                  ),
                  EditorToolbarButton(
                    icon: Icons.search,
                    tooltip: l.editorViewFind,
                    onPressed: failed ? null : () => editor.currentState?.find(),
                  ),
                  EditorToolbarButton(
                    icon: Icons.vertical_align_bottom,
                    tooltip: l.editorViewFollow,
                    selected: follow,
                    onPressed: loading
                        ? null
                        : () {
                            setState(() => follow = !follow);
                            schedule();
                            if (follow) unawaited(load(last, tail: true));
                          },
                  ),
                ],
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 12),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 28,
                  child: Slider(
                    semanticFormatterCallback: (v) => '${l.editorViewPosition} ${formatBytes(l, v.round())}',
                    value: position.clamp(0, last).toDouble(),
                    max: last.toDouble(),
                    onChangeStart: (_) => timer?.cancel(),
                    onChanged: loading || last == 0 ? null : (v) => setState(() => dragging = v),
                    onChangeEnd: (v) {
                      dragging = null;
                      seek(v.round());
                    },
                  ),
                ),
              ),
              Text(formatBytes(l, position.round()), style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        ),
        if (loading) const LinearProgressIndicator(minHeight: 2) else const Divider(height: 2),
        Expanded(
          child: failed
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(switch (failure) {
                        final AppException e => errorMessage(l, e),
                        EditorIssue.outside => l.editorOutside,
                        _ => l.editorViewError,
                      }),
                      TextButton(onPressed: () => load(offset, refresh: true), child: Text(l.commonRetry)),
                    ],
                  ),
                )
              : WorkspaceCodeEditor(
                  controller: buffer,
                  editorKey: editor,
                  fieldKey: const ValueKey('log-page'),
                  path: 'plain.log',
                  view: view,
                  readOnly: true,
                  maxBytes: maxWindowBytes,
                  onCopySelection: (value) => copyPrivateWithNotice(context, ref, value, notify: false),
                ),
        ),
      ],
    );
  }
}
