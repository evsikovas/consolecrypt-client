import 'dart:convert';

import 'package:consolecrypt/core/bridge/mapping.dart' show guard;
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/editor/ssh_project.dart';
import 'package:consolecrypt/src/rust/api/sftp.dart' as native;
import 'package:crypto/crypto.dart' show sha256;

enum GitAction {
  status,
  prefix,
  history,
  show,
  diff,
  cached,
  discardBlock,
  stage,
  unstage,
  commit,
  create,
  switchBranch,
  track,
  fetch,
  pull,
  push,
  publish,
}

enum GitGroup { conflicts, staged, working }

typedef GitFile = ({GitGroup group, String path, String code});
typedef GitCommit = ({String id, String author, String date, String subject, String refs});

class GitIssue implements Exception {
  const GitIssue(this.code);
  final String code;
}

// The index and working tree are independent resources, like RSCode SCM groups.
// Keep NUL framing: splitting on whitespace loses legal names and rename pairs.
class GitStatus {
  GitStatus.parse(this.raw) {
    final records = raw.split('\x00');
    if (records.length < 2 || records.last.isNotEmpty || !records.first.startsWith('## ')) {
      throw const GitIssue('failed');
    }
    final head = records.first.substring(3);
    // l10n-ignore: Git porcelain branch headers for an unborn branch.
    unborn = head.startsWith('No commits yet on ') || head.startsWith('Initial commit on ');
    branch = unborn ? head.split(' on ').skip(1).join(' on ') : head;
    for (final entry in records.skip(1)) {
      if (entry.isEmpty) continue;
      if (entry.length < 4 || entry[2] != ' ') throw const GitIssue('failed');
      final code = entry.substring(0, 2), path = entry.substring(3);
      if (code.contains('U') || code == 'AA' || code == 'DD') {
        files.add((group: GitGroup.conflicts, path: path, code: code));
        continue;
      }
      if (code[0] != ' ' && code != '??') files.add((group: GitGroup.staged, path: path, code: code[0]));
      if (code[1] != ' ') files.add((group: GitGroup.working, path: path, code: code[1]));
    }
  }
  final String raw;
  late final String branch;
  late final bool unborn;
  final files = <GitFile>[];
  bool get canCommit =>
      files.any((f) => f.group == GitGroup.staged) && !files.any((f) => f.group == GitGroup.conflicts);
  bool get tracking => branch.contains('...');
  bool get detached => branch.startsWith('HEAD (');
}

List<GitCommit> parseGitHistory(String text) {
  final fields = text.split('\x00');
  if (fields.last.isNotEmpty || (fields.length - 1) % 5 != 0) throw const GitIssue('failed');
  for (var i = 0; i + 4 < fields.length; i += 5) {
    if (!RegExp(r'^[a-fA-F0-9]{40}(?:[a-fA-F0-9]{24})?$').hasMatch(fields[i])) throw const GitIssue('failed');
  }
  return [
    for (var i = 0; i + 4 < fields.length; i += 5)
      (id: fields[i], author: fields[i + 1], date: fields[i + 2], subject: fields[i + 3], refs: fields[i + 4].trim()),
  ];
}

class ProjectGit {
  ProjectGit(this.project);
  final ProjectFiles project;
  Future<String> run(GitAction action, [String value = '']) async {
    final files = project;
    final id = files is SshProject ? await files.gitSession() : null;
    final raw = await guard(
      () => native.sftpEditorGitAction(
        sftpId: id,
        directory: files.root,
        action: action == GitAction.switchBranch ? 'switch' : action.name,
        value: value,
      ),
    );
    final result = jsonDecode(raw) as Map<String, dynamic>;
    if (result['error'] case final String code) throw GitIssue(code);
    return result['text'] as String;
  }

  Future<String> prefix() async => (await run(GitAction.prefix)).replaceFirst(RegExp(r'\r?\n$'), '');

  Future<void> discardBlock(GitFile file, String preview, int line) async {
    if (file.group != GitGroup.working || file.code != 'M') throw const GitIssue('changed');
    await run(
      GitAction.discardBlock,
      jsonEncode({'path': file.path, 'line': line, 'digest': sha256.convert(utf8.encode(preview)).toString()}),
    );
  }

  Future<String> preview(GitFile file) async {
    if (file.code != '?') return run(file.group == GitGroup.staged ? GitAction.cached : GitAction.diff, file.path);
    // Untracked content has no index blob. Use the normal project reader, which
    // enforces size, text and directory boundaries for local and SSH files.
    final prefix = await this.prefix();
    if (!file.path.startsWith(prefix)) throw EditorIssue.outside;
    final relative = file.path.substring(prefix.length);
    final path = project.paths.joinAll([project.root, ...relative.split('/')]);
    project.checkChild(path);
    final source = await project.read(path);
    return source.text.split('\n').map((line) => '+$line').join('\n');
  }
}
