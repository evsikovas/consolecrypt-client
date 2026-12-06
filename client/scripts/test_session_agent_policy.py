"""Verify the explicit account-policy operation sent through the SSH helper."""
import runpy
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch


@unittest.skipUnless(sys.platform.startswith("linux"), "the SSH helper runs on Linux")
class AgentPolicyTest(unittest.TestCase):
    def setUp(self):
        helper = Path(__file__).resolve().parents[1] / "rust/app-core/src/session_agent_host.py"
        self.dispatch = runpy.run_path(str(helper))["dispatch"]
        self.env = dict(linux=True, arch="x86_64", policy=False, policy_reason="linger_disabled", labels={})

    def test_probe_never_changes_policy(self):
        with patch.dict(self.dispatch.__globals__, environment=lambda: self.env), patch("subprocess.run") as run:
            self.assertFalse(self.dispatch("probe", [])["policy"])
            run.assert_not_called()

    def test_enable_only_current_uid_and_verify(self):
        with patch.dict(self.dispatch.__globals__, environment=lambda: self.env,
                        policy_reason=lambda linux, arch: None), patch("os.getuid", return_value=1234), \
                patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0)) as run:
            self.assertEqual(self.dispatch("enable_linger", []), {})
            self.assertEqual(run.call_args.args[0], ["loginctl", "--no-ask-password", "enable-linger", "1234"])

    def test_denial_stops_without_retrying_with_privileges(self):
        with patch.dict(self.dispatch.__globals__, environment=lambda: self.env), \
                patch("subprocess.run", return_value=subprocess.CompletedProcess([], 1)) as run:
            with self.assertRaisesRegex(ValueError, "^linger_denied$"):
                self.dispatch("enable_linger", [])
            run.assert_called_once()

    def test_already_enabled_or_missing_manager(self):
        with patch.dict(self.dispatch.__globals__, environment=lambda: self.env), patch("subprocess.run") as run:
            self.env.update(policy=True, policy_reason=None)
            self.assertEqual(self.dispatch("enable_linger", []), {})
            self.env.update(policy=False, policy_reason="user_manager_unavailable")
            with self.assertRaisesRegex(ValueError, "^user_manager_unavailable$"):
                self.dispatch("enable_linger", [])
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
