import 'dart:async';
import 'dart:collection';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

typedef ProjectMatch = ({String path, int line, int offset, String excerpt, String matched});

class SearchBatch {
  final hits = <ProjectMatch>[];
  bool skipped = false;
  final Queue<String> dirs = Queue(), files = Queue();
  final seen = <String>{};
  ({String path, String text, int offset, int line})? continuation;
  bool get more => continuation != null || dirs.isNotEmpty || files.isNotEmpty;
  final SearchableProject project;
  final Map<String, String> drafts;
  final RegExp pattern;
  SearchBatch(this.project, this.drafts, String query)
    : pattern = RegExp(RegExp.escape(query), unicode: true, caseSensitive: false) {
    if (query.isEmpty) return;
    dirs.add(project.root);
    files.addAll(drafts.keys);
  }

  Future<void> read(bool Function() active, VoidCallback progress) async {
    var budget = 300, bytes = 0;
    final until = hits.length + 200;
    while (active() && more && budget-- > 0 && bytes < 16 * 1024 * 1024 && hits.length < until) {
      try {
        if (files.isEmpty && continuation == null) {
          final path = dirs.removeFirst();
          if (!seen.add(path)) continue;
          final entries = await project.children(path);
          if (!active()) return;
          for (final entry in entries) {
            project.checkChild(entry.path);
            if (!drafts.containsKey(entry.path)) (entry.directory ? dirs : files).add(entry.path);
          }
          continue;
        }
        final resume = continuation;
        continuation = null;
        final path = resume?.path ?? files.removeFirst();
        project.checkChild(path);
        final text = resume?.text ?? drafts[path] ?? (await project.read(path)).text;
        if (!active()) return;
        bytes += text.length * 2;
        var previous = resume?.offset ?? 0, line = resume?.line ?? 1;
        for (final m in pattern.allMatches(text, previous)) {
          line += '\n'.allMatches(text.substring(previous, m.start)).length;
          previous = m.end;
          final lower = (m.start - 60).clamp(0, m.start);
          final upper = (m.end + 96).clamp(m.end, text.length);
          final from = lower + text.substring(lower, m.start).lastIndexOf('\n') + 1;
          final right = text.substring(m.end, upper).indexOf('\n');
          final to = right < 0 ? upper : m.end + right;
          hits.add((path: path, line: line, offset: m.start, excerpt: text.substring(from, to).trim(), matched: m[0]!));
          if (hits.length >= until) {
            if (m.end < text.length) continuation = (path: path, text: text, offset: m.end, line: line);
            break;
          }
        }
      } catch (_) {
        skipped = true;
      }
      if (active() && budget % 12 == 0) progress();
    }
  }
}

class ProjectSearch extends StatefulWidget {
  const ProjectSearch({super.key, required this.project, required this.drafts});
  final SearchableProject project;
  final Map<String, String> drafts;
  @override
  State<ProjectSearch> createState() => _ProjectSearchState();
}

class _ProjectSearchState extends State<ProjectSearch> {
  final input = TextEditingController();
  SearchBatch? batch;
  bool loading = false;
  Timer? timer;
  void search(String query) {
    timer?.cancel();
    setState(() {
      loading = false;
      batch = null;
    });
    if (query.isEmpty) return;
    timer = Timer(const Duration(milliseconds: 350), () {
      batch = SearchBatch(widget.project, widget.drafts, query);
      unawaited(_more());
    });
  }

  Future<void> _more() async {
    final current = batch!;
    bool active() => mounted && current == batch && ModalRoute.of(context)?.isActive == true;
    if (!active()) return;
    setState(() => loading = true);
    await current.read(active, () => setState(() {}));
    if (active()) setState(() => loading = false);
  }

  @override
  void dispose() {
    timer?.cancel();
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, project = widget.project;
    final hits = batch?.hits ?? const <ProjectMatch>[];
    return GlassDialog(
      title: l.editorSearchFiles,
      width: 680,
      content: SizedBox(
        height: 440,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GlassField(
              fieldKey: const ValueKey('editor-project-query'),
              autofocus: true,
              controller: input,
              search: true,
              placeholder: l.editorFind,
              inputFormatters: [LengthLimitingTextInputFormatter(256)],
              onChanged: search,
              onSubmitted: (_) {
                if (hits.isNotEmpty) Navigator.pop(context, hits.first);
              },
            ),
            const SizedBox(height: 8),
            if (loading) const LinearProgressIndicator(minHeight: 2),
            if (batch?.skipped == true) Text(l.editorSearchSkipped, style: Theme.of(context).textTheme.labelSmall),
            Expanded(
              child: hits.isEmpty && !loading && batch != null
                  ? Center(child: Text(l.externalVaultNoMatches))
                  : ListView.builder(
                      itemCount: hits.length,
                      itemBuilder: (context, index) {
                        final hit = hits[index], path = project.paths.relative(hits[index].path, from: project.root);
                        return ListTile(
                          dense: true,
                          title: Text('$path:${hit.line}', maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            hit.excerpt,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: GlassTokens.of(context).typography.mono,
                          ),
                          onTap: () => Navigator.pop(context, hit),
                        );
                      },
                    ),
            ),
            if (!loading && batch?.more == true) TextButton(onPressed: _more, child: Text(l.editorSearchMore)),
          ],
        ),
      ),
    );
  }
}
