import 'package:consolecrypt/app/theme.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/editor/git_panel.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:consolecrypt/editor/project_git.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Project extends LocalProjectFiles {
  _Project() : super('demo');
  @override
  Future<ProjectBranches> branches() async => const ProjectBranches('main', ['main', 'dev'], ['origin/dev']);
}

class _Git extends ProjectGit {
  _Git() : super(_Project());
  String state = '## main...origin/main\x00 M playbook.yml\x00';
  final calls = <(GitAction, String)>[];
  @override
  Future<String> run(GitAction action, [String value = '']) async {
    calls.add((action, value));
    switch (action) {
      case GitAction.status:
        return state;
      case GitAction.diff:
        return '-old\n+new';
      case GitAction.cached:
        return '+staged';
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
              onWorktreeChanged: () async => true,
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
