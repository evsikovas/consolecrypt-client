"""Verify reviewed plans against a disposable Linux CI Docker daemon."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.request
import uuid

SOURCE = Path(__file__).resolve().parents[1] / "rust/app-core/src"
sys.path.insert(0, str(SOURCE))
from session_agent_rebind import Engine, OperationError, manage, remove_image


@unittest.skipUnless(os.getenv("CC_TEST_DISPOSABLE_DOCKER") == "1", "requires a disposable Docker daemon")
class EngineTest(unittest.TestCase):
    def test_container_lifecycle(self):
        def docker(*args):
            return subprocess.check_output(["docker", *args], text=True).strip()

        name = "cc-smoke-" + uuid.uuid4().hex[:12]
        engine = Engine("/var/run/docker.sock")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "main.go").write_text('package main\nimport ("net/http";"fmt")\nfunc main(){http.HandleFunc("/",func(w http.ResponseWriter,r *http.Request){fmt.Fprint(w,"fixture")});panic(http.ListenAndServe(":8000",nil))}')
            subprocess.run(["go", "build", "-o", "server", "main.go"], check=True, cwd=root, env=dict(os.environ, CGO_ENABLED="0"))
            (root / "Dockerfile").write_text('FROM scratch\nCOPY server /server\nVOLUME ["/data"]\nENTRYPOINT ["/server"]\n')
            docker("build", "--network=none", "-q", "-t", name, tmp)
        self.addCleanup(lambda: subprocess.run(["docker", "image", "rm", name], capture_output=True))
        image = docker("image", "inspect", "-f", "{{.Id}}", name)
        with self.assertRaisesRegex(OperationError, "still named"):
            remove_image(engine, image)
        original = docker("run", "-d", "--name", name, "--restart=always", "-p", "127.0.0.1::8000", name)
        def inspect(id):
            return json.loads(docker("inspect", id))[0]
        volume = inspect(original)["Mounts"][0]["Name"]
        self.addCleanup(docker, "volume", "rm", volume)
        def discard(id):
            subprocess.run(["docker", "rm", "-f", id], capture_output=True)
        self.addCleanup(discard, original)
        port = inspect(original)["NetworkSettings"]["Ports"]["8000/tcp"][0]["HostPort"]
        def change(action, id=original, hp=port):
            return manage(engine, action, id, name, "0.0.0.0", hp, "8000")
        with self.assertRaises(OperationError):
            manage(engine, "stop", original, "different", "", "", "")
        with self.assertRaises(OperationError):
            change("remove")
        with socket.socket() as busy:
            busy.bind(("0.0.0.0", 0))
            busy.listen()
            with self.assertRaisesRegex(OperationError, "original retained"):
                change("rebind", hp=str(busy.getsockname()[1]))
        restored = inspect(name)
        self.assertEqual(restored["Id"], original)
        self.assertTrue(restored["State"]["Running"])
        self.assertEqual(restored["HostConfig"]["RestartPolicy"]["Name"], "always")
        change("rebind")
        current = inspect(name)
        new = current["Id"]
        self.addCleanup(discard, new)
        self.assertNotEqual(new, original)
        self.assertFalse(inspect(original)["State"]["Running"])
        self.assertEqual(current["Mounts"][0]["Name"], volume)
        self.assertEqual(current["NetworkSettings"]["Ports"]["8000/tcp"], [{"HostIp":"0.0.0.0","HostPort":port}])
        for attempt in range(25):
            try:
                with urllib.request.urlopen("http://127.0.0.1:" + port, timeout=1) as response:
                    self.assertEqual(response.read(), b"fixture")
                break
            except OSError:
                if attempt == 24:
                    raise
                time.sleep(.1)
        with self.assertRaisesRegex(OperationError, "identity changed"):
            change("stop_remove")
        change("stop", new)
        self.assertFalse(inspect(new)["State"]["Running"])
        docker("start", new)
        change("stop_remove", new)
        self.assertEqual(docker("ps", "-aq", "--filter", "id=" + new), "")
        backup_name = inspect(original)["Name"].lstrip("/")
        manage(engine, "remove", original, backup_name, "", "", "")
        self.assertEqual(docker("volume", "inspect", "-f", "{{.Name}}", volume), volume)
        # Move the tag to another image while keeping the original image dangling.
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "marker").write_text(name)
            (Path(tmp) / "Dockerfile").write_text("FROM scratch\nCOPY marker /marker\n")
            docker("build", "-q", "--network=none", "-t", name, tmp)
        self.assertIn(image, remove_image(engine, image))


if __name__ == "__main__":
    unittest.main()
