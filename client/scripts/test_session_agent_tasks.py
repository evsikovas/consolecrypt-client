"""Linux integration test against the shipped supervisor under a private temporary HOME."""
import base64
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest

CLIENT = Path(__file__).resolve().parents[1]
SOURCE = CLIENT / "rust/app-core/src"
WORKER = (SOURCE / "session_agent_rebind.py").read_text()
CLI = (CLIENT / "session-agent/cc_session.py").read_text(encoding="utf-8")
HELPER = ("SESSION_CLI = " + json.dumps(CLI) + "\nDOCKER_REBIND = " + repr(WORKER) + "\n").encode() + (SOURCE / "session_agent_tasks.py").read_bytes() + b"\n" + (SOURCE / "session_agent_host.py").read_bytes()


class ProfileOperationTests(unittest.TestCase):
    def setUp(self):
        import re
        def fail(reason):
            raise ValueError(reason)
        from types import SimpleNamespace
        self.helpers = {"re": re, "json": json, "sys": sys, "DOCKER_REBIND": WORKER, "fail": fail, "Path": Path, "os": SimpleNamespace(getuid=lambda: 1000)}
        exec((SOURCE / "session_agent_tasks.py").read_text(), self.helpers)

    def test_select_diagnostic_from_service_or_container_name(self):
        argv = self.helpers["profile_diagnostic_argv"]
        self.assertIn("--failed", argv("failed_services", "-"))
        self.assertIn("--unit=worker@a.service", argv("service_logs", b"worker@a.service".hex()))
        self.assertEqual(argv("container_logs", b"web-2".hex())[-2:], ["--", "web-2"])
        for target in ["--all", "*.service", "../db.service", "x.service ; echo"]:
            with self.assertRaises(ValueError):
                argv("service_status", target.encode().hex())

    @unittest.skipUnless(sys.platform.startswith("linux"), "uses Linux procfs")
    def test_resource_usage_reads_cpu_memory_and_root_without_arguments(self):
        argv = self.helpers["profile_diagnostic_argv"]
        with self.assertRaises(ValueError):
            argv("resource_usage", "ff")
        output = subprocess.check_output(argv("resource_usage", "-"), text=True)
        for label in ["CPU:", "RAM:", "Disk /:", "Load average (1/5/15 min):"]:
            self.assertIn(label, output)

    def test_file_info_and_exact_attachment_worker(self):
        argv = self.helpers["profile_diagnostic_argv"]
        with tempfile.TemporaryDirectory(prefix="cc-file-task-") as directory:
            root = Path(directory)
            source = root / "server_info.sh"
            content = "#!/bin/sh\nprintf 'проверка\\n'\n"
            source.write_text(content, encoding="utf-8")
            source.chmod(0o700)
            missing = root / "missing.sh"
            self.assertEqual(json.loads(subprocess.check_output(
                argv("file_info", str(source).encode().hex()), text=True)), {"state": "present"})
            self.assertEqual(json.loads(subprocess.check_output(
                argv("file_info", str(missing).encode().hex()), text=True)), {"state": "missing"})

            def worker(run, operation, expected=0, **spec):
                task = root / run
                task.mkdir()
                definition = {"argv": [sys.executable], "cwd": directory, "operation": operation, **spec}
                (task / "spec.json").write_text(json.dumps(definition), encoding="utf-8")
                (task / "launch").touch()
                result = subprocess.run([sys.executable, "-I", "-c", self.helpers["TASK_WORKER"], str(task)],
                                        capture_output=True, timeout=15)
                self.assertEqual(result.returncode, expected, result.stderr)
                return json.loads((task / "result.json").read_text())

            read = worker("read", "read_file", path=str(source))
            self.assertEqual(read["state"], "finished")
            attachment = read["attachment"]
            raw = base64.b64decode(attachment["data"])
            self.assertEqual(raw, content.encode())
            self.assertEqual(hashlib.sha256(raw).hexdigest(), attachment["sha256"])
            self.assertEqual(attachment["mode"], 0o700)
            excerpt = json.loads(base64.b64decode(read["tail"]))
            self.assertIn(content, excerpt["content"])
            self.assertFalse(excerpt["content_truncated"])
            created = worker("write", "write_file", path=str(missing), content=content, mode=attachment["mode"])
            self.assertEqual(created["state"], "finished")
            self.assertEqual(missing.read_bytes(), raw)
            self.assertEqual(missing.stat().st_mode & 0o700, 0o700)
            duplicate = worker("duplicate", "write_file", expected=1, path=str(missing), content="changed", mode=0o600)
            self.assertEqual(duplicate["state"], "failed")
            self.assertEqual(missing.read_bytes(), raw)
            source.chmod(0o600)
            read = worker("read-private", "read_file", path=str(source))
            self.assertEqual(read["attachment"]["mode"], 0o600)

    def test_docker_plan_only_starts_a_new_restricted_container(self):
        argv = self.helpers["profile_deploy_argv"]
        image = "registry.example:5000/org/demo@sha256:" + "d" * 64
        plan = dict(name="demo-1", image=image, host_port=8080, container_port=80)
        encode = lambda spec: json.dumps(spec).encode().hex()
        flags = argv(encode(plan))
        self.assertEqual(flags[:2], ["/usr/bin/docker", "--host"])
        self.assertIn(flags[2], ("unix:///var/run/docker.sock", "unix:///run/user/1000/docker.sock"))
        self.assertEqual(flags[3:7], ["run", "--detach", "--name", "demo-1"])
        self.assertIn("--cap-drop=ALL", flags)
        self.assertIn("--security-opt=no-new-privileges", flags)
        self.assertEqual(flags[-4:], ["--publish", "127.0.0.1:8080:80", "--", image])
        for address, binding in [("0.0.0.0", "0.0.0.0:8080:80"), ("::1", "[::1]:8080:80")]:
            self.assertIn(binding, argv(encode(dict(plan, bind_address=address))))
        self.assertNotIn("--publish", argv(encode(dict(plan, host_port=None, container_port=None))))
        for change in [dict(image="demo:latest"), dict(name="-v"), dict(host_port=True), dict(host_port=0),
                       dict(container_port=None), dict(mount="/"), dict(entrypoint="sh"), dict(cap_add="ALL")]:
            with self.assertRaises(ValueError):
                argv(encode(dict(plan, **change)))

    def test_exact_container_identity_and_action(self):
        argv = self.helpers["profile_deploy_argv"]
        plan = dict(name="web", container_id="a"*64, host_port=None, container_port=None, container_action="stop_remove")
        def command(**changes):
            return argv(json.dumps(dict(plan, **changes)).encode().hex())
        self.assertIn("stop_remove", command())
        for changes in [dict(container_id="web"), dict(container_id="a"*12), dict(container_action="prune"),
                        dict(container_action="rebind"), dict(bind_address="0.0.0.0"), dict(host_port=True)]:
            with self.assertRaises(ValueError):
                command(**changes)
        self.assertEqual(command(container_action="rebind", bind_address="0.0.0.0", host_port=14328, container_port=8000)[-3:],
                         ["0.0.0.0", "14328", "8000"])

    def test_maintenance_has_fixed_targets(self):
        argv = self.helpers["maintenance_argv"]
        def plan(action, image=None, **extra):
            return json.dumps(dict(maintenance_action=action, image_id=image, **extra)).encode().hex()
        self.assertEqual(argv(plan("rotate_logs")), ["/usr/sbin/logrotate", "/etc/logrotate.conf"])
        image = "sha256:" + "d"*64
        self.assertEqual(argv(plan("remove_image", image))[-2:], ["remove_image", image])
        for invalid in [plan("remove_image", "latest"), plan("rotate_logs", "/tmp/file"), plan("rotate_logs", force=True)]:
            with self.assertRaises(ValueError):
                argv(invalid)


@unittest.skipUnless(sys.platform == "linux", "the remote session agent runs on Linux")
class AgentTaskTest(unittest.TestCase):
    def test_disconnect_resume_scopes_and_idempotent_start(self):
        with tempfile.TemporaryDirectory(prefix="cct-") as directory:
            home = Path(directory)
            state = home / ".local/state/consolecrypt/ta"
            state.mkdir(parents=True, mode=0o700)
            binaries = home / ".local/share/consolecrypt/session-agent/current"
            binaries.mkdir(parents=True, mode=0o700)
            binaries.parent.chmod(0o700)
            with tarfile.open(CLIENT / "session-agent/bundle/linux-agent-7b9e9711f805.tgz") as archive:
                for name in ("cc-terminal-control", "cc-terminal-agent-pilot"):
                    file = binaries / name
                    file.write_bytes(archive.extractfile(f"linux-{platform.machine()}/{name}").read())
                    file.chmod(0o700)
            env = dict(os.environ, HOME=directory)
            manager = subprocess.Popen([binaries/"cc-terminal-control","serve",state,"--daemon",
                                        binaries/"cc-terminal-agent-pilot"], env=env, stdout=subprocess.DEVNULL)
            def call(*args, expected_error=None):
                script = b"import sys\nsys.argv[1:] = " + json.dumps(args).encode() + b"\n" + HELPER
                child = subprocess.run([sys.executable, "-I", "-"], input=script,
                                       env=env, capture_output=True, timeout=15)
                value = json.loads(child.stdout)
                if expected_error:
                    self.assertNotEqual(child.returncode, 0)
                    self.assertEqual(value["error"],expected_error)
                else:
                    self.assertEqual(child.returncode, 0, value)
                return value
            try:
                for _ in range(60):
                    if (state/"manager.sock").exists():
                        break
                    time.sleep(.05)
                run, first, second = "a"*32, "b"*32, "c"*32
                spec = {"cwd":directory, "argv":[sys.executable,"-c",
                        "import time;open('count','a').write('1');time.sleep(.4);print('a'*5000+' END');raise SystemExit(7)"]}
                call("task_prepare",run,json.dumps(spec).encode().hex())
                entry, = call("probe")["tasks"]
                self.assertGreater(entry.pop("created_at"), 0)
                self.assertEqual(entry, {"id": run, "label": Path(sys.executable).name, "state": "waiting", "exit_code": None})
                self.assertNotIn("tasks", call("probe", "connection"))
                self.assertFalse((home/"count").exists())
                call("task_delete", run, expected_error="task_running")
                call("task_delete", "../outside", expected_error="invalid_task_id")
                call("task_delete", run, run, expected_error="invalid_task_id")
                call("task_grant",run,first,"no","yes")
                call("task_result",run,first,expected_error="task_output_denied")
                call("task_start",run,first)
                call("task_start",run,first)
                # Every following RPC is a fresh client process. Lease rotation
                # simulates returning to the existing run from a new GUI.
                call("task_grant",run,second,"yes","no")
                call("task_result",run,first,expected_error="task_access_expired")
                call("task_start",run,second,expected_error="task_start_denied")
                for _ in range(50):
                    result = call("task_result",run,second)
                    if result["state"] == "finished":
                        break
                    time.sleep(.1)
                self.assertEqual((home/"count").read_text(),"1")
                self.assertEqual(result["exit_code"],7)
                self.assertTrue(result["truncated"])
                self.assertLessEqual(len(result["output"].encode()),4096)
                self.assertIn(" END",result["output"])
                self.assertNotIn("output",call("task_status",run,second))
                call("task_revoke",run)
                call("task_result",run,second,expected_error="task_access_expired")
                pending = "d" * 32
                call("task_prepare", pending, json.dumps(spec).encode().hex())
                call("task_grant", pending, first, "no", "yes")
                call("task_revoke", pending)
                call("task_grant", pending, second, "no", "no")
                for _ in range(30):
                    if call("task_status", pending, second)["state"] == "expired":
                        break
                    time.sleep(.1)
                self.assertEqual(call("task_status", pending, second)["state"], "expired")
                # Creating the next task retired the completed PTY. Its result is still available.
                call("task_grant", run, second, "yes", "no")
                self.assertEqual(call("task_result", run, second)["exit_code"], 7)
                call("task_revoke", run)
                inspected = call("task_inspect", run)
                self.assertEqual(inspected["exit_code"], 7)
                self.assertIn(" END", inspected["output"])
                self.assertNotIn("output", next(t for t in call("probe")["tasks"] if t["id"] == run))
                call("task_result", run, second, expected_error="task_access_expired")
                call("task_grant", run, second, "no", "no")
                call("task_inspect", run)
                call("task_result", run, second, expected_error="task_output_denied")
                self.assertEqual((home / "count").read_text(), "1")
                lease_path = state / "tasks" / run / "access.json"
                lease = json.loads(lease_path.read_text())
                self.assertLessEqual(lease["until"] - time.time(), 900)
                lease["until"] = time.time() - 1
                lease_path.write_text(json.dumps(lease))
                call("task_status", run, second, expected_error="task_access_expired")
                profiled = "e" * 32
                call("profile_submit", profiled, "unknown", "-", expected_error="invalid_diagnostic_target")
                call("profile_submit", profiled, "uptime", "ff", expected_error="invalid_diagnostic_target")
                note = "deploy check — $(not-a-command)"
                call("profile_submit", profiled, "save_note", note.encode().hex())
                call("profile_submit", profiled, "save_note", note.encode().hex())
                call("profile_submit", profiled, "host_info", "-", expected_error="task_conflict")
                for _ in range(40):
                    profile_result = call("task_inspect", profiled)
                    if profile_result["state"] == "finished":
                        break
                    time.sleep(.1)
                self.assertEqual(profile_result["exit_code"], 0)
                note_path = state / "tasks" / profiled / "note.txt"
                self.assertEqual(note_path.read_text(), note)
                self.assertEqual(note_path.stat().st_mode & 0o777, 0o600)
                self.assertNotIn(note, json.loads((note_path.parent / "spec.json").read_text())["argv"])
                row = next(t for t in call("probe")["tasks"] if t["id"] == profiled)
                self.assertEqual(row["label"], "save_note")
                self.assertEqual(call("profile_result", profiled)["exit_code"], 0)
                call("task_revoke", profiled)
                call("profile_result", profiled, expected_error="task_access_revoked")
                call("profile_submit", profiled, "save_note", note.encode().hex(), expected_error="task_access_revoked")
                self.assertEqual(call("task_inspect", profiled)["exit_code"], 0)
                call("task_delete", run, "0" * 32, expected_error="task_not_found")
                self.assertTrue((state / "tasks" / run / "result.json").exists())
                call("task_delete", run, profiled)
                for task in (run, profiled):
                    self.assertEqual(list((state / "tasks" / task).iterdir()), [])
                    self.assertFalse((state / task).exists())
                    call("task_inspect", task, expected_error="task_not_found")
                self.assertNotIn(profiled, {row["id"] for row in call("probe")["tasks"]})
                call("profile_submit", profiled, "save_note", note.encode().hex(), expected_error="task_conflict")
                self.assertFalse(note_path.exists())
                exact = "f" * 32
                approved = {"cwd": directory, "argv": ["/usr/bin/printf", "%s", "$(literal)"]}
                arg = json.dumps(approved).encode().hex()
                call("profile_submit", exact, "run_command", arg)
                call("profile_submit", exact, "run_command", arg)
                changed = dict(approved, argv=["/usr/bin/printf", "%s", "different"])
                call("profile_submit", exact, "run_command", json.dumps(changed).encode().hex(), expected_error="task_conflict")
                for _ in range(40):
                    receipt = call("profile_result", exact)
                    if receipt["state"] == "finished":
                        break
                    time.sleep(.1)
                self.assertEqual(receipt["exit_code"], 0)
                self.assertEqual(receipt["output"], "$(literal)")
                self.assertNotIn("output", call("profile_status", exact))
                self.assertNotIn("output", call("profile_submit", exact, "run_command", arg, "no"))
                manager.terminate()
                manager.wait(timeout=10)
                # Read and retry a completed run after the supervisor is gone.
                self.assertEqual(call("profile_result", exact)["output"], "$(literal)")
                self.assertEqual(call("profile_submit", exact, "run_command", arg)["exit_code"], 0)
                (state / "manager.sock").unlink(missing_ok=True)
                call("profile_submit", "0" * 32, "uptime", "-", expected_error="agent_offline_for_user")
                (binaries / "cc-terminal-control").unlink()
                call("profile_submit", "0" * 32, "uptime", "-", expected_error="agent_not_installed_for_user")
                self.assertEqual(call("profile_status", exact)["exit_code"], 0)
            finally:
                manager.terminate()
                manager.wait(timeout=10)


if __name__ == "__main__":
    unittest.main()
