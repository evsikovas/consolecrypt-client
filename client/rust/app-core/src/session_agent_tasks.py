"""Task helpers sent over the selected SSH channel with session_agent_host.py."""
import base64

# Run by the existing per-user session supervisor. Only this process writes
# result.json. The launch marker is one-shot and survives lost acknowledgements.
TASK_WORKER = r'''
import base64, json, os, subprocess, sys, tempfile, time
from pathlib import Path
os.umask(0o077)
task = Path(sys.argv[1])
tail = bytearray()
total = 0

def publish(state, code=None):
    with tempfile.NamedTemporaryFile(mode="w", dir=task, delete=False) as out:
        json.dump({"state":state, "exit_code":code, "bytes":total,
                   "tail":base64.b64encode(tail).decode("ascii")}, out)
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, task / "result.json")

try:
    spec = json.loads((task / "spec.json").read_text())
    publish("waiting")
    deadline = time.monotonic() + 900
    while not (task / "launch").exists():
        if (task / "cancel").exists() or time.monotonic() >= deadline:
            publish("expired")
            sys.exit(0)
        time.sleep(0.15)
    publish("running")
    with subprocess.Popen(spec["argv"], cwd=spec["cwd"], stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
        last = time.monotonic()
        while True:
            data = os.read(proc.stdout.fileno(), 16384)
            if not data:
                break
            total += len(data)
            tail.extend(data)
            del tail[:-4096]
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
            if time.monotonic() - last >= 1:
                publish("running")
                last = time.monotonic()
        status = proc.wait()
        publish("finished", status if status >= 0 else 128 - status)
except Exception:
    publish("failed")
    sys.exit(1)
'''


def task_root():
    parent = STATE / "tasks"
    private_dir(parent)
    return parent


def task_path(run):
    if not re.fullmatch(r"[a-f0-9]{32}", run):
        fail("invalid_task_id")
    return task_root() / run


def task_write(path, data):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as out:
        json.dump(data, out)
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, path)


def task_state(path):
    result = path / "result.json"
    if result.exists():
        return json.loads(result.read_text())
    return {"state": "waiting", "exit_code": None, "bytes": 0}


def task_list():
    root = STATE / "tasks"
    if not root.is_dir():
        return []
    entries = []
    for path in root.iterdir():
        if not re.fullmatch(r"[a-f0-9]{32}", path.name) or path.is_symlink():
            continue
        spec = path / "spec.json"
        if spec.is_file():
            entries.append((spec.stat().st_mtime, path.name, spec))
    recent = []
    budget = 8192
    for created, run, spec in sorted(entries, reverse=True)[:64]:
        definition = json.loads(spec.read_text())
        item = {"id": run, "label": definition.get("operation") or Path(definition["argv"][0]).name[:80]}
        if definition.get("operation"):
            item["operation"] = definition["operation"]
        item["created_at"] = int(created)
        state = task_state(spec.parent)
        item["state"] = "queued" if state["state"] == "waiting" and (spec.parent / "launch").exists() else state["state"]
        item["exit_code"] = state.get("exit_code")
        budget -= len(json.dumps(item)) + 2
        if budget < 0:
            break
        recent.append(item)
    return recent


def task_prepare(run, spec, operation=None):
    path = task_path(run)
    argv, cwd = spec["argv"], spec["cwd"] or str(HOME)
    if (not isinstance(argv, list) or not 1 <= len(argv) <= 64
            or not all(isinstance(s, str) and "\0" not in s for s in argv)
            or not os.path.isabs(argv[0]) or not os.path.isabs(cwd)):
        fail("invalid_task_command")
    # Retire completed task daemons before allocating another supervisor slot.
    # Durable results stay readable without a PTY. Never retire a user shell.
    for row in manager_call("session.list"):
        previous = task_root() / row["session"]
        if (previous / "spec.json").is_file() and task_state(previous)["state"] in ("finished", "failed", "expired"):
            manager_call("session.close", {"session": row["session"]})
    path.mkdir(mode=0o700)
    definition = {"argv": argv, "cwd": cwd}
    if operation:
        definition["operation"] = operation
    task_write(path / "spec.json", definition)
    try:
        manager_call("session.create", {
            "session": run,
            "mode": "vt",
            "cwd": str(HOME),
            "command": [sys.executable, "-I", "-c", TASK_WORKER, str(path)],
        })
    except Exception:
        # Keep the ID reserved even if the manager lost its reply.
        if not (path / "result.json").exists():
            task_write(path / "result.json", {"state": "failed", "exit_code": None, "bytes": 0})
        raise
    return {"id": run}


# The group profile never accepts an executable, shell fragment, path or package name.
def profile_submit(run, operation, note):
    commands = {
        "host_info": ["/usr/bin/uname", "-srm"],
        "uptime": ["/usr/bin/uptime", "-p"],
        "disk_usage": ["/usr/bin/df", "-h", "--", "/"],
        "chrony_status": ["/usr/bin/systemctl", "is-active", "chrony.service"],
        "install_chrony": ["/usr/bin/apt-get", "-y", "--no-install-recommends", "install", "chrony"],
        "start_chrony": ["/usr/bin/systemctl", "start", "chrony.service"],
        "nginx_status": ["/usr/bin/systemctl", "is-active", "nginx.service"],
        "install_nginx": ["/usr/bin/apt-get", "-y", "--no-install-recommends", "install", "nginx"],
        "start_nginx": ["/usr/bin/systemctl", "start", "nginx.service"],
    }
    if operation == "save_note":
        text = bytes.fromhex(note).decode("utf-8") if note != "-" else ""
        if not text or len(text.encode()) > 1024 or "\0" in text:
            fail("invalid_note")
        # Save a fresh, private note with the run. The caller cannot select its path.
        argv = [sys.executable, "-I", "-c",
                "import os,sys; fd=os.open(sys.argv[1], os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW, 0o600); "
                "os.write(fd, sys.argv[2].encode()); os.close(fd); print('Note saved')",
                str(task_path(run) / "note.txt"), text]
    else:
        if operation not in commands or note != "-":
            fail("not_permitted")
        argv = commands[operation]
        if operation in ("install_nginx", "start_nginx", "install_chrony", "start_chrony") and os.geteuid() != 0:
            argv = ["/usr/bin/sudo", "-n", "--", *argv]
    path = task_path(run)
    spec = {"argv": argv, "cwd": str(HOME)}
    if (path / "profile_revoked").exists():
        fail("task_access_revoked")
    if path.exists():
        spec_file = path / "spec.json"
        if not spec_file.is_file() or json.loads(spec_file.read_text()) != dict(spec, operation=operation):
            fail("task_conflict")
    else:
        task_prepare(run, spec, operation)
    if not (path / "cancel").exists() and task_state(path)["state"] == "waiting":
        (path / "launch").touch(mode=0o600, exist_ok=True)
    return task_action("task_inspect", [run])


def task_action(op, args):
    run = args[0]
    path = task_path(run)
    if op == "task_prepare":
        return task_prepare(run, json.loads(bytes.fromhex(args[1])))
    if op == "profile_submit":
        return profile_submit(run, args[1], args[2])
    if not (path / "spec.json").is_file():
        fail("task_not_found")
    leasefile = path / "access.json"
    if op == "profile_result":
        if (path / "profile_revoked").exists() or not json.loads((path / "spec.json").read_text()).get("operation"):
            fail("task_access_revoked")
        return task_action("task_inspect", [run])
    if op == "task_revoke":
        if json.loads((path / "spec.json").read_text()).get("operation"):
            (path / "profile_revoked").touch(mode=0o600, exist_ok=True)
        leasefile.unlink(missing_ok=True)
        if not (path / "launch").exists():
            (path / "cancel").touch(mode=0o600, exist_ok=True)
        return {}
    if op == "task_grant":
        lease, output, start = args[1:]
        if not re.fullmatch(r"[a-f0-9]{32}", lease):
            fail("invalid_task_access")
        task_write(leasefile, {
            "lease": lease,
            "output": output == "yes",
            "start": start == "yes",
            "until": time.time() + 900,
        })
        return {}
    # The operator reads via their unlocked desktop SSH connection. Only the
    # scoped start/status/result RPCs can be requested by an external client.
    if op != "task_inspect":
        grant = json.loads(leasefile.read_text()) if leasefile.is_file() else {}
        if grant.get("lease") != args[1] or grant.get("until", 0) <= time.time():
            fail("task_access_expired")
        if op == "task_result" and not grant["output"]:
            fail("task_output_denied")
    state = task_state(path)
    if state["state"] in ("waiting", "running"):
        sessions = manager_call("session.list")
        alive = any(row["session"] == run and row["running"] for row in sessions)
        if not alive or manager_call("session.get", {"session": run})["state"]["eof"]:
            state = task_state(path)
            if state["state"] in ("waiting", "running"):
                state["state"] = "interrupted"
        elif state["state"] == "waiting" and (path / "launch").exists():
            state["state"] = "queued"
    if op == "task_start":
        if not grant["start"]:
            fail("task_start_denied")
        if state["state"] == "waiting":
            try:
                (path / "launch").touch(mode=0o600, exist_ok=False)
            except FileExistsError:
                pass
            state["state"] = "queued"
    reply = {"id": run, "state": state["state"], "exit_code": state["exit_code"]}
    if op in ("task_result", "task_inspect"):
        tail = base64.b64decode(state.get("tail", ""))
        reply["output"] = tail.decode("utf-8", errors="replace")
        reply["truncated"] = state.get("bytes", 0) > len(tail)
    return reply
