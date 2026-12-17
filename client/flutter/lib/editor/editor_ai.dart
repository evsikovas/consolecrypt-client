import 'dart:async';
import 'dart:convert';

import 'package:consolecrypt/editor/project_files.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef EditorFileEdit = ({String path, String content});
typedef EditorChatMessage = ({bool user, String text, String? notice});

/// Visible turns only. Directory grants, attached buffers and generated file
/// contents never become part of a restored conversation.
class EditorChatHistory {
  final Map<String, List<EditorChatMessage>> _threads = {};
  final Map<String, String> _lastDirectory = {};

  List<EditorChatMessage> visible(String provider) =>
      _threads[jsonEncode([provider, _lastDirectory[provider]])] ?? const [];

  List<EditorChatMessage> open(String provider, String directory) {
    _lastDirectory[provider] = directory;
    return _threads.putIfAbsent(jsonEncode([provider, directory]), () => []);
  }

  Map<String, Object?> snapshot() => {
    'last': _lastDirectory,
    'threads': {
      for (final e in _threads.entries)
        e.key: [
          for (final m in e.value) [m.user, m.text, if (m.notice != null) m.notice],
        ],
    },
  };

  void restore(Map<String, dynamic> state) {
    _lastDirectory.addAll((state['last'] as Map).cast<String, String>());
    for (final entry in (state['threads'] as Map<String, dynamic>).entries) {
      _threads[entry.key] = [
        for (final m in (entry.value as List).cast<List<dynamic>>())
          (user: m[0] as bool, text: m[1] as String, notice: m.length > 2 ? m[2] as String : null),
      ];
    }
  }
}

typedef EditorAiTarget = ({
  ProjectFiles project,
  EditorChatHistory history,
  String? activePath,
  EditorAiTurn Function(bool attach, String directory) capture,
});

/// The pane captures the live buffer at send time, including unsaved edits.
class EditorAiTurn {
  const EditorAiTurn({this.path, this.text, required this.stage});
  final String? path;
  final String? text;
  final Future<void> Function(List<EditorFileEdit> files, bool Function() isCurrent) stage;

  String prompt(String request) => path == null
      ? request
      : 'Attached file: ${jsonEncode(path)}\n$request'; // l10n-ignore: AI protocol prompt, not UI copy
}

class EditorAiBinding extends ValueNotifier<EditorAiTarget?> {
  EditorAiBinding() : super(null);
  bool _disposed = false;

  void detach(EditorAiTurn Function(bool, String) capture) {
    scheduleMicrotask(() {
      if (!_disposed && value?.capture == capture) value = null;
    });
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

final editorAiTargetProvider = Provider<EditorAiBinding>((ref) {
  final target = EditorAiBinding();
  ref.onDispose(target.dispose);
  return target;
});

({String message, List<EditorFileEdit> files}) parseEditorReply(String reply) {
  var body = reply.trim();
  if (body.startsWith('~~~') || body.startsWith('\x60\x60\x60')) {
    final fence = RegExp(r'^(\x60{3}|~{3})(?:json)?\s*\n([\s\S]*)\n\1$').firstMatch(body);
    if (fence != null) body = fence.group(2)!.trim();
  }
  if (!body.startsWith('{')) throw const FormatException();
  final decoded = jsonDecode(body);
  if (decoded is! Map || decoded['files'] is! List) throw const FormatException();
  final entries = decoded['files'] as List;
  if (entries.length > 32) throw const FormatException();
  final files = <EditorFileEdit>[];
  final names = <String>{};
  var bytes = 0;
  for (final entry in entries) {
    if (entry is! Map || entry['path'] is! String || entry['content'] is! String) throw const FormatException();
    final path = entry['path'] as String, content = entry['content'] as String;
    final parts = path.split('/');
    if (path.length > 512 ||
        parts.length > 16 ||
        parts.any(
          (p) =>
              p.isEmpty ||
              p.trim() != p ||
              p == '.' ||
              p == '..' ||
              p.toLowerCase() == '.git' ||
              p.endsWith('.') ||
              RegExp(r'[\\:<>"|?*\x00-\x1f]').hasMatch(p) ||
              RegExp(r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)', caseSensitive: false).hasMatch(p),
        )) {
      throw EditorIssue.invalidName;
    }
    final key = path.toLowerCase();
    if (!names.add(key) || content.contains('\x00')) throw const FormatException();
    bytes += utf8.encode(content).length;
    if (bytes > editorFileLimit) throw EditorIssue.unsupported;
    files.add((path: path, content: content));
  }
  for (final path in names) {
    if (names.any((other) => other.startsWith('$path/'))) throw EditorIssue.invalidName;
  }
  final message = decoded['message'] as String? ?? '';
  if (message.isEmpty && files.isEmpty) throw const FormatException();
  return (message: message, files: files);
}

/// Checks before staging, and again on save. Creation uses the project's
/// exclusive create so a file that appears between the two cannot be replaced.
Future<String> editorDraftPath(
  ProjectFiles project,
  String relative, {
  bool createParents = false,
  void Function()? verifyAccess,
}) async {
  final parts = relative.split('/');
  var parent = project.root;
  var parentExists = true;
  for (var index = 0; index < parts.length; index++) {
    final path = project.namedChild(parent, parts[index]);
    project.checkChild(path);
    final entry = parentExists
        ? (await project.children(parent)).where((e) => project.paths.equals(e.path, path)).firstOrNull
        : null;
    if (index == parts.length - 1) {
      if (entry != null) throw EditorIssue.changed;
      return path;
    }
    if (entry != null && !entry.directory) throw EditorIssue.changed;
    if (entry == null && createParents) {
      verifyAccess?.call();
      await project.createDirectory(path);
    }
    parentExists = entry != null || createParents;
    parent = path;
  }
  throw EditorIssue.invalidName;
}
