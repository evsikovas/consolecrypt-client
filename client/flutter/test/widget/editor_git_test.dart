import 'dart:convert';

import 'package:consolecrypt/app/theme.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/editor/git_diff.dart';
import 'package:consolecrypt/editor/git_panel.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/editor/project_git.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _diff =
    'diff --git a/playbook.yml b/playbook.yml\n'
    'index ab1..def 100644\n--- a/playbook.yml\n+++ b/playbook.yml\n'
    '@@ -10,3 +10,4 @@\n-old\n+new\n+extra\n middle\n-left\n+right\n';

class _Project extends LocalProjectFiles {
  _Project() : super('demo');
  @override
  Future<ProjectBranches> branches() async => const ProjectBranches('main', ['main', 'dev'], ['origin/dev']);
}

class _Git extends ProjectGit {
  _Git() : super(_Project());
  String state = '## main...origin/main\x00 M playbook.yml\x00';
  String diff = '-old\n+new';
  int reloads = 0;
  final calls = <(GitAction, String)>[];
  @override
  Future<String> run(GitAction action, [String value = '']) async {
    calls.add((action, value));
    switch (action) {
      case GitAction.status:
        return state;
      case GitAction.diff:
        return diff;
      case GitAction.discardBlock:
        diff = diff.replaceFirst('-old\n+new\n+extra\n', ' old\n');
      case GitAction.cached:
        return diff == _diff ? diff : '+staged';
      case GitAction.stage:
        state = '## main...origin/main\x00M  playbook.yml\x00';
      case GitAction.commit:
        state = '## main...origin/main\x00';
      case GitAction.history:
        return '${'a' * 40}\x00Dev\x002026-01-01\x00Change title\x00 (HEAD -> main)\x00';
      case GitAction.show:
        return '+historical';
      default:
        break;
    }
    return '';
  }
}

void main() {
  test('NUL framing preserves paths and separates index, worktree and conflicts', () {
    final status = GitStatus.parse('## main...origin/main [behind 1]\x00MM both.txt\x00?? й ц\nу\x00UU unresolved\x00');
    expect(status.tracking, isTrue);
    expect(status.files.map((f) => f.group), [GitGroup.staged, GitGroup.working, GitGroup.working, GitGroup.conflicts]);
    expect(status.files[2].path, 'й ц\nу');
    expect(status.canCommit, isFalse);
    expect(GitStatus.parse('## No commits yet on main\x00').branch, 'main');
    expect(GitStatus.parse('## HEAD (no branch)\x00').detached, isTrue);
    expect(() => GitStatus.parse('## main\x00 M file'), throwsA(isA<GitIssue>()));
  });

  Future<_Git> open(WidgetTester tester, {bool dirty = false, double width = 1180}) async {
    final git = _Git();
    await tester.binding.setSurfaceSize(Size(width, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(platform: TargetPlatform.windows),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: Center(
            child: GitPanel(
              git: git,
              title: 'Demo',
              dirty: dirty,
              active: () => true,
              onWorktreeChanged: () async {
                git.reloads++;
                return true;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return git;
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Finder key(String name) => find.byKey(ValueKey(name));

  test('unified diff counts separate edits, CRLF, missing newline and a second hunk', () {
    final first = _diff.replaceAll('\n', '\r\n');
    final rows = parseGitDiff('$first@@ -25 +26 @@\n-a\n\\ No newline at end of file\n+b\n');
    expect(rows.where((r) => r.block != null).map((r) => r.block), [5, 9, 12]);
    expect(rows.where((r) => r.before != null).map((r) => r.before), [10, 11, 12, 25]);
    expect(rows.where((r) => r.after != null).map((r) => r.after), [10, 11, 12, 13, 26]);
    expect(parseGitDiff(_diff.replaceFirst('100644', '120000')).every((r) => r.block == null), isTrue);
    expect(parseGitDiff('+new', untracked: true).single.after, 1);
  });

  testWidgets('cancel or discard only the selected working block and keep reviewing', (tester) async {
    final git = await open(tester);
    git.diff = _diff;
    await tap(tester, find.text('playbook.yml'));
    expect(find.text('10'), findsNWidgets(2));
    expect(key('git-discard-9'), findsOneWidget);
    await tap(tester, key('git-discard-5'));
    expect(find.text('+new'), findsNWidgets(2));
    expect(find.text('+right'), findsOneWidget);
    await tap(tester, key('confirm-cancel'));
    expect(git.calls.where((c) => c.$1 == GitAction.discardBlock), isEmpty);
    await tap(tester, key('git-discard-5'));
    await tap(tester, key('confirm-ok'));
    expect(jsonDecode(git.calls.singleWhere((c) => c.$1 == GitAction.discardBlock).$2), {
      'path': 'playbook.yml',
      'line': 5,
      'digest': sha256.convert(utf8.encode(_diff)).toString(),
    });
    expect(git.reloads, 1);
    expect(find.text('+new'), findsNothing);
    expect(find.text('+right'), findsOneWidget);
    expect(git.calls.where((c) => c.$1 == GitAction.stage || c.$1 == GitAction.unstage), isEmpty);
  });

  testWidgets('no discard for drafts', (tester) async {
    final git = await open(tester, dirty: true);
    git.diff = _diff;
    await tap(tester, find.text('playbook.yml'));
    expect(key('git-discard-5'), findsNothing);
    expect(find.text('+right'), findsOneWidget);
  });

  testWidgets('staged block stays read only, changing branch cancels a pending discard', (tester) async {
    final git = await open(tester, width: 450);
    git.diff = _diff;
    await tap(tester, find.text('playbook.yml'));
    await tap(tester, key('git-discard-5'));
    git.state = '## dev\x00M  playbook.yml\x00';
    await tap(tester, key('confirm-ok'));
    expect(git.calls.where((c) => c.$1 == GitAction.discardBlock), isEmpty);
    await tap(tester, find.text('playbook.yml'));
    expect(find.text('+right'), findsOneWidget);
    expect(key('git-discard-5'), findsNothing);
  });

  testWidgets('inspect working and staged diffs and confirm a commit', (tester) async {
    final git = await open(tester);
    await tap(tester, find.text('playbook.yml'));
    expect(find.text('+new'), findsOneWidget);
    await tap(tester, find.byTooltip('Stage file'));
    expect(git.calls, contains((GitAction.stage, 'playbook.yml')));
    await tap(tester, find.text('playbook.yml'));
    expect(find.text('+staged'), findsOneWidget);
    await tester.enterText(key('git-message'), 'Demo');
    await tester.pump();
    await tap(tester, key('git-commit'));
    expect(git.calls, isNot(contains((GitAction.commit, 'Demo'))));
    await tap(tester, key('confirm-ok'));
    expect(git.calls, contains((GitAction.commit, 'Demo')));
    expect(find.text('playbook.yml'), findsNothing);
  });
  testWidgets('compact view, branch switching and push confirmation', (tester) async {
    final git = await open(tester, width: 450);
    await tap(tester, key('git-tab-history'));
    await tap(tester, find.text('Change title'));
    expect(find.text('+historical'), findsOneWidget);
    await tap(tester, key('git-tab-branches'));
    await tap(tester, find.byTooltip('Switch branch'));
    await tap(tester, key('confirm-ok'));
    expect(git.calls, contains((GitAction.switchBranch, 'dev')));
    await tap(tester, find.text('Push'));
    await tap(tester, key('confirm-cancel'));
    expect(git.calls, isNot(contains((GitAction.push, ''))));
  });
  testWidgets('never send a confirmed push after a branch change', (tester) async {
    final git = await open(tester);
    await tap(tester, find.text('Push'));
    git.state = '## dev...origin/dev\x00';
    await tap(tester, key('confirm-ok'));
    expect(git.calls, isNot(contains((GitAction.push, ''))));
    expect(find.text('dev → origin/dev'), findsOneWidget);
  });

  testWidgets('save drafts before changing the worktree', (tester) async {
    await open(tester, dirty: true);
    final pull = tester.widget<GlassButton>(find.widgetWithText(GlassButton, 'Pull'));
    expect(pull.onPressed, isNull);
    await tap(tester, key('git-tab-branches'));
    expect(find.text('dev'), findsOneWidget);
    expect(find.text('origin/dev'), findsOneWidget);
  });
}
