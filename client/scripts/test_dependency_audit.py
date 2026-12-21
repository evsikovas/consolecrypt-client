"""Dependency audit parsing, own-crate rule and issue lifecycle without network."""
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import patch
import tempfile


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), Path(__file__).with_name(name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


audit = load('dependency-audit')


def diagnostic(severity, code, advisory=None, krate=None):
    fields = {'severity': severity, 'code': code, 'message': f'{code} message'}
    if advisory:
        fields['advisory'] = advisory
    if krate:
        fields['graphs'] = [{'Krate': krate}]
    return json.dumps({'type': 'diagnostic', 'fields': fields})


def package(name, publish=None, license='MIT', source='registry+https://github.com/rust-lang/crates.io-index'):
    return {'name': name, 'version': '0.1.0', 'publish': publish, 'license': license, 'source': source}


class DenyTests(unittest.TestCase):
    def test_vendored_editor_requires_exact_source_and_bundled_notices(self):
        manifest = 'client/rust/Cargo.toml'
        editor = package('rscode-editor', [], 'Apache-2.0 AND MIT', None)
        editor['manifest_path'] = str(audit.ROOT / 'client/rust/editor-core/vendor/rscode/Cargo.toml')
        def findings(**changes):
            return audit.own_crate_findings({'packages': [dict(editor, **changes)]}, manifest)
        self.assertEqual(findings(), [])
        for change in [dict(license='MIT'), dict(version='0.2.0'), dict(source='registry+other'),
                       dict(manifest_path='other/Cargo.toml'), dict(publish=None)]:
            self.assertEqual(findings(**change)[0]['id'], 'vendored-editor-license')
        original = Path.read_text
        for missing in ['NOTICE.txt', 'LICENSE.txt', 'RSCODE.txt']:
            with patch.object(Path, 'read_text', lambda p, **kw: '' if p.name == missing else original(p, **kw)):
                self.assertEqual(findings()[0]['id'], 'vendored-editor-license')

    def test_only_errors_become_findings(self):
        lines = [
            diagnostic('error', 'vulnerability', {'id': 'RUSTSEC-2026-0346', 'title': 'TLS secret in Debug'},
                       {'name': 'rustls', 'version': '0.23.45'}),
            diagnostic('warning', 'duplicate', krate={'name': 'syn', 'version': '1.0.0'}),
            diagnostic('error', 'yanked', krate={'name': 'yoke-derive', 'version': '0.8.3'}),
            'not json',
            json.dumps({'type': 'summary', 'fields': {}}),
        ]
        found = audit.deny_findings(lines, 'client/rust/Cargo.toml')
        self.assertEqual([(f['id'], f['package']) for f in found],
                         [('RUSTSEC-2026-0346', 'rustls@0.23.45'), ('yanked', 'yoke-derive@0.8.3')])
        self.assertEqual(found[0]['title'], 'TLS secret in Debug')


class OwnCrateTests(unittest.TestCase):
    def test_namespace_rule(self):
        git = 'git+https://github.com/evsikovas/consolecrypt-server.git?rev=abc#abc'
        ok = [package('cc-new-core', [], 'AGPL-3.0-only'), package('cc-protocol', None, 'AGPL-3.0-only', git),
              package('serde'), package('portable-pty', None, 'MIT', None)]
        self.assertEqual(audit.own_crate_findings({'packages': ok}, 'm'), [])
        bad = [package('vendored', [], 'MIT'), package('cc-core', [], 'MIT'),
               package('evil', None, 'GPL-2.0-only', git), package('CC-Upper', [], 'AGPL-3.0-only')]
        self.assertEqual([f['package'] for f in audit.own_crate_findings({'packages': bad}, 'm')],
                         ['vendored@0.1.0', 'cc-core@0.1.0', 'evil@0.1.0', 'CC-Upper@0.1.0'])

    def test_lookalike_repository_is_not_own(self):
        evil = 'git+https://github.com/evsikovas/consolecrypt-server-fork?rev=abc#abc'
        self.assertIsNone(audit.OWN_GIT.match(evil))


class ClientTlsPolicyTests(unittest.TestCase):
    def test_native_tls_has_only_the_mssql_path(self):
        import tomllib
        root = audit.ROOT / 'client/rust'
        policy = tomllib.loads((root / 'deny.toml').read_text(encoding='utf-8'))
        parents = {item['crate']: set(item.get('wrappers', [])) for item in policy['bans']['deny']}
        restricted = {
            'mssql-rs': {'cc-db-core'},
            'mssql-tds': {'cc-db-core', 'mssql-rs'},
            'tokio-native-tls': {'mssql-tds'},
            'native-tls': {'mssql-tds', 'tokio-native-tls'},
            'openssl': {'mssql-tds', 'native-tls'},
            'openssl-sys': {'libsqlite3-sys', 'native-tls', 'openssl'},
        }
        for crate, approved in restricted.items():
            with self.subTest(crate=crate):
                self.assertEqual(parents[crate], approved)
        lock = tomllib.loads((root / 'Cargo.lock').read_text(encoding='utf-8'))
        for package in lock['package']:
            for dependency in package.get('dependencies', []):
                name = dependency.split()[0]
                if name in restricted:
                    self.assertIn(package['name'], restricted[name], f"{package['name']} -> {name}")


class OsvTests(unittest.TestCase):
    def test_groups_aliases(self):
        report = {'results': [{'source': {'path': str(audit.ROOT / 'client/flutter/pubspec.lock')}, 'packages': [{
            'package': {'name': 'http', 'version': '0.13.0', 'ecosystem': 'Pub'},
            'vulnerabilities': [{'id': 'GHSA-aaaa', 'summary': 'CRLF injection'}, {'id': 'CVE-2020-1'}],
            'groups': [{'ids': ['GHSA-aaaa', 'CVE-2020-1']}],
        }]}]}
        self.assertEqual(audit.osv_findings(report), [{
            'source': 'client/flutter/pubspec.lock', 'id': 'GHSA-aaaa, CVE-2020-1',
            'package': 'http@0.13.0', 'title': 'CRLF injection'}])
        self.assertEqual(audit.osv_findings({'results': []}), [])


class SummaryTests(unittest.TestCase):
    def test_clean_and_findings(self):
        self.assertIn('No vulnerable', audit.summary([], []))
        text = audit.summary([{'source': 'a', 'id': 'X-1', 'package': 'p@1', 'title': 't'}], ['osv-scanner exited with 127'])
        self.assertIn('### `a`', text)
        self.assertIn('- **X-1** `p@1`: t', text)
        self.assertIn('osv-scanner exited with 127', text)

    def test_truncates(self):
        findings = [{'source': 'a', 'id': str(i), 'package': '', 'title': 'x' * 100} for i in range(1000)]
        self.assertLess(len(audit.summary(findings, [])), audit.SUMMARY_LIMIT + 100)


class FakeGh:
    def __init__(self, open_issues):
        self.open_issues = open_issues
        self.calls = []

    def __call__(self, *args, stdin=None):
        self.calls.append((args, stdin))
        return json.dumps(self.open_issues) if args[:2] == ('issue', 'list') else ''


class IssueTests(unittest.TestCase):
    URL = 'https://github.com/o/r/actions/runs/1'

    def actions(self, gh):
        return [call[0][:2] for call in gh.calls[1:]]

    def test_failure_creates_then_updates(self):
        gh = FakeGh([{'number': 3, 'title': 'Уязвимые зависимости (old)'}])
        self.assertEqual(audit.report_issue('failure', '- **X**', self.URL, gh), 'created')
        self.assertEqual(self.actions(gh), [('issue', 'create')])
        self.assertIn('- **X**', gh.calls[1][1])
        self.assertIn(self.URL, gh.calls[1][1])
        gh = FakeGh([{'number': 7, 'title': audit.ISSUE_TITLE}])
        self.assertEqual(audit.report_issue('failure', '- **X**', self.URL, gh), 'updated #7')
        self.assertEqual(gh.calls[1][0][:3], ('issue', 'edit', '7'))

    def test_success_closes_only_open_issue(self):
        gh = FakeGh([{'number': 7, 'title': audit.ISSUE_TITLE}])
        self.assertEqual(audit.report_issue('success', '', self.URL, gh), 'closed #7')
        self.assertEqual(gh.calls[1][0][:3], ('issue', 'close', '7'))
        gh = FakeGh([])
        self.assertEqual(audit.report_issue('success', '', self.URL, gh), 'unchanged')
        self.assertEqual(self.actions(gh), [])

    def test_cancelled_run_changes_nothing(self):
        gh = FakeGh([{'number': 7, 'title': audit.ISSUE_TITLE}])
        self.assertEqual(audit.report_issue('cancelled', '', self.URL, gh), 'unchanged')
        self.assertEqual(self.actions(gh), [])


class PinTests(unittest.TestCase):
    def test_tools_are_pinned_by_version_and_digest(self):
        for name, (url, digest, _member) in audit.TOOLS.items():
            with self.subTest(name=name):
                self.assertRegex(url, r'^https://github\.com/[^/]+/[^/]+/releases/download/v?\d+\.\d+\.\d+/')
                self.assertRegex(digest, r'^[0-9a-f]{64}$')


class RunnerGateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / 'runner').mkdir()
        self.lock = self.root / 'runner/requirements-example.lock'
        self.lock.write_text('filelock==4.6.0 --hash=sha256:' + 'a' * 64)

    def test_new_build_graph_needs_registration(self):
        for lock in ('next/Cargo.lock', 'runner/next.lock', 'client/ios/Podfile.lock',
                     'android/gradle.lockfile', 'other/runner/requirements-hidden.lock'):
            with self.subTest(lock=lock), patch.object(audit.subprocess, 'check_output', return_value=lock):
                with self.assertRaisesRegex(ValueError, 'unregistered dependency lock'):
                    audit.check_lock_coverage(self.root)

    def test_known_graphs_are_registered(self):
        paths = ('client/rust/Cargo.lock', 'client/session-agent/Cargo.lock',
                 'client/flutter/pubspec.lock', 'runner/requirements-linux-x86_64-py312.lock')
        with patch.object(audit.subprocess, 'check_output', return_value=chr(0).join(paths)):
            audit.check_lock_coverage(self.root)

    def test_pypi_advisory_blocks(self):
        def query(endpoint, data):
            self.assertEqual(endpoint, 'querybatch')
            self.assertEqual(data['queries'], [{'package': {'ecosystem': 'PyPI', 'name': 'filelock'},
                                               'version': '4.6.0'}])
            return {'results': [{'vulns': [{'id': 'GHSA-example'}]}]}
        self.assertEqual(audit.runner_findings(self.root, query)[0]['id'], 'GHSA-example')

    def test_incomplete_or_truncated_response_fails_closed(self):
        for rows in ([], [{'next_page_token': 'more'}]):
            with self.assertRaises(ValueError):
                audit.runner_findings(self.root, lambda *args: {'results': rows})

    def test_unpinned_version_is_rejected_locally(self):
        self.lock.write_text('filelock>=4.6.0')
        with self.assertRaises(ValueError):
            audit.runner_findings(self.root, lambda *args: self.fail('unexpected network request'))


if __name__ == '__main__':
    unittest.main()
