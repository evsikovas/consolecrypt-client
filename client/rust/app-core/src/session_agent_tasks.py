"""Task helpers sent over the selected SSH channel with session_agent_host.py."""
import base64
import ipaddress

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
    if spec.get("operation") == "save_note" and "note" in spec:
        # Keep the text off /proc/<pid>/cmdline on shared SSH hosts.
        fd = os.open(task / "note.txt", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "wb") as saved:
            saved.write(spec["note"].encode("utf-8"))
        tail[:] = b"Note saved"
        total = len(tail)
        publish("finished", 0)
        sys.exit(0)
    env = os.environ.copy()
    if spec.get("operation") in ("list_containers", "container_status", "container_logs", "deploy_container", "manage_container", "docker_disk_usage", "dangling_images"):
        for key in ("DOCKER_CONTEXT", "DOCKER_HOST", "DOCKER_TLS", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH"):
            env.pop(key, None)
    if spec.get("operation") in ("failed_services", "service_status", "service_logs"):
        for key in ("DBUS_SYSTEM_BUS_ADDRESS", "SYSTEMD_BUS_ADDRESS", "SYSTEMD_HOST"):
            env.pop(key, None)
    with subprocess.Popen(spec["argv"], cwd=spec["cwd"], env=env, stdin=subprocess.DEVNULL,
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
except (FileNotFoundError, PermissionError) as error:
    tail[:] = (b"Executable or working directory not found" if isinstance(error, FileNotFoundError)
               else b"Permission denied for the SSH account")
    total = len(tail)
    publish("failed", 127 if isinstance(error, FileNotFoundError) else 126)
    sys.exit(1)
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
    if operation == "save_note":
        definition["note"] = spec["note"]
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


def profile_target(encoded, limit):
    if encoded == "-":
        return ""
    if len(encoded) > limit * 2 or not re.fullmatch(r"(?:[a-f0-9]{2})+", encoded):
        fail("invalid_diagnostic_target")
    try:
        return bytes.fromhex(encoded).decode("ascii")
    except UnicodeError:
        fail("invalid_diagnostic_target")


def profile_docker():
    # Ignore the SSH user's active Docker context, which may target another host.
    rootless = Path("/run/user") / str(os.getuid()) / "docker.sock"
    socket = rootless if rootless.is_socket() else Path("/var/run/docker.sock")
    return ["/usr/bin/docker", "--host", "unix://" + socket.as_posix()]


RESOURCE_USAGE = r'''
import os
import shutil
import time
from pathlib import Path

def cpu_sample():
    with open("/proc/stat", encoding="ascii") as stats:
        ticks = [int(x) for x in stats.readline().split()[1:9]]
    return sum(ticks), sum(ticks[3:5])

first, idle_before = cpu_sample()
time.sleep(0.35)
last, idle_after = cpu_sample()
if last > first:
    busy = max(0, min(last - first, last - first - (idle_after - idle_before)))
    print(f"CPU: {100 * busy / (last - first):.1f}%")
print("Load average (1/5/15 min):", " / ".join(f"{n:.2f}" for n in os.getloadavg()))
mem = {}
for line in Path("/proc/meminfo").read_text(encoding="ascii").splitlines():
    key, value = line.split(":", 1)
    if key in ("MemTotal", "MemAvailable"):
        mem[key] = int(value.split()[0])
if "MemAvailable" in mem and mem.get("MemTotal", 0):
    used = mem["MemTotal"] - mem["MemAvailable"]
    print(f"RAM: {used / 1024:.0f} / {mem['MemTotal'] / 1024:.0f} MiB ({100 * used / mem['MemTotal']:.1f}%)")
disk = shutil.disk_usage("/")
print(f"Disk /: {disk.used / 2**30:.1f} / {disk.total / 2**30:.1f} GiB ({disk.free / 2**30:.1f} GiB free)")
'''


def profile_diagnostic_argv(operation, argument):
    target = profile_target(argument, 255)
    summary = {
        "resource_usage": [sys.executable, "-I", "-c", RESOURCE_USAGE],
        "host_info": ["/usr/bin/uname", "-nsrm"],
        "uptime": ["/usr/bin/uptime", "-p"],
        "disk_usage": ["/usr/bin/df", "-h", "--", "/"],
        "docker_disk_usage": profile_docker() + ["system", "df"],
        "dangling_images": profile_docker() + ["image", "ls", "--filter", "dangling=true", "--no-trunc", "--format", "{{.ID}}  {{.Size}}"],
        "journal_disk_usage": ["/usr/bin/journalctl", "--disk-usage"],
        "failed_services": ["/usr/bin/systemctl", "--failed", "--type=service", "--no-legend", "--no-pager", "--plain"],
        "list_containers": profile_docker() + ["ps", "-a", "--format", "{{.Names}}  {{.Image}}  {{.Status}}"],
    }
    if operation in summary and not target:
        return summary[operation]
    if operation in ("service_status", "service_logs") and target.endswith(".service") and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.@:-]{0,254}", target):
        if operation == "service_status":
            return ["/usr/bin/systemctl", "show", "--no-pager", "--property=Id,ActiveState,SubState,Result,ExecMainStatus", "--", target]
        return ["/usr/bin/journalctl", "--no-pager", "--lines=40", "--since=-15min", "--output=cat", "--unit=" + target]
    if operation in ("container_status", "container_logs") and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}", target):
        if operation == "container_status":
            return profile_docker() + ["inspect", "--type", "container", "--format", "{{.Name}} {{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} id={{.Id}} ports={{json .NetworkSettings.Ports}}", "--", target]
        return profile_docker() + ["logs", "--since", "15m", "--tail", "40", "--", target]
    fail("invalid_diagnostic_target")


def profile_deploy_argv(argument):
    if len(argument) > 2048 or not re.fullmatch(r"(?:[a-f0-9]{2})+", argument):
        fail("invalid_deployment_plan")
    try:
        plan = json.loads(bytes.fromhex(argument))
    except (ValueError, UnicodeError):
        fail("invalid_deployment_plan")
    if not isinstance(plan, dict) or set(plan) - {"image", "name", "host_port", "container_port", "bind_address", "container_id", "container_action"}:
        fail("invalid_deployment_plan")
    if not {"name", "host_port", "container_port"} <= set(plan) or ("image" in plan) == ("container_id" in plan) or ("container_action" in plan) != ("container_id" in plan):
        fail("invalid_deployment_plan")
    name = plan["name"]
    if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", name):
        fail("invalid_deployment_plan")
    ports = (plan["host_port"], plan["container_port"])
    address = plan.get("bind_address", "127.0.0.1")
    try:
        if not isinstance(address, str) or "%" in address:
            raise ValueError()
        ip = ipaddress.ip_address(address)
    except ValueError:
        fail("invalid_deployment_plan")
    if ports != (None, None):
        if not all(type(p) is int and 1 <= p <= 65535 for p in ports):
            fail("invalid_deployment_plan")
    elif "bind_address" in plan:
        fail("invalid_deployment_plan")
    if "container_id" in plan:
        old, action = plan["container_id"], plan["container_action"]
        if (not isinstance(old, str) or not re.fullmatch(r"[a-f0-9]{64}", old)
                or action not in ("stop", "remove", "stop_remove", "rebind")
                or (action == "rebind") != ("bind_address" in plan)
                or (action == "rebind") != (ports != (None, None))):
            fail("invalid_deployment_plan")
        # SSH receives the worker embedded in the signed client. Standalone
        # diagnostics load the same source from the local checkout.
        worker = docker_worker()
        socket_path = profile_docker()[2][len("unix://"):]
        return [sys.executable, "-I", "-c", worker, socket_path, action, old, name, str(ip), str(ports[0]), str(ports[1])]
    image = plan["image"]
    if not isinstance(image, str) or not re.fullmatch(r"[^@]{1,255}@sha256:[0-9a-f]{64}", image):
        fail("invalid_deployment_plan")
    registry, slash, path = image.split("@")[0].partition("/")
    domain, colon, port = registry.partition(":")
    if (not slash or (domain != "localhost" and "." not in domain and not colon)
            or (colon and (not re.fullmatch(r"[0-9]+", port) or not 1 <= int(port) <= 65535))
            or any(not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in domain.split("."))
            or any(not re.fullmatch(r"[a-z0-9](?:[a-z0-9._-]*[a-z0-9])?", part) for part in path.split("/"))):
        fail("invalid_deployment_plan")
    argv = profile_docker() + ["run", "--detach", "--name", name, "--cap-drop=ALL",
            "--security-opt=no-new-privileges", "--pids-limit=256"]
    if ports != (None, None):
        literal = "[%s]" % ip if ip.version == 6 else str(ip)
        argv.extend(["--publish", "%s:%d:%d" % (literal, *ports)])
    return argv + ["--", image]


def docker_worker():
    return globals().get("DOCKER_REBIND") or Path(__file__).with_name("session_agent_rebind.py").read_text()


def maintenance_argv(argument):
    plan = json.loads(bytes.fromhex(argument))
    if not isinstance(plan, dict) or set(plan) != {"maintenance_action", "image_id"}:
        fail("invalid_maintenance_target")
    target = plan["image_id"]
    if plan["maintenance_action"] == "rotate_logs" and target is None:
        return ["/usr/sbin/logrotate", "/etc/logrotate.conf"]
    if plan["maintenance_action"] != "remove_image" or not isinstance(target, str) or not re.fullmatch(r"sha256:[a-f0-9]{64}", target):
        fail("invalid_maintenance_target")
    return [sys.executable, "-I", "-c", docker_worker(), profile_docker()[2][len("unix://"):], "remove_image", target]


def profile_submit(run, operation, argument, output):
    cwd = str(HOME)
    if operation == "save_note":
        text = bytes.fromhex(argument).decode("utf-8") if argument != "-" else ""
        if not text or len(text.encode()) > 1024 or "\0" in text:
            fail("invalid_note")
        # Executed internally by TASK_WORKER; no child process receives the note.
        argv = [sys.executable]
    elif operation == "run_command":
        # These exact arguments came from the unlocked desktop. The external
        # profile RPC only carries the public operation and an idempotency ID.
        encoded = bytes.fromhex(argument)
        if len(encoded) > 4096:
            fail("invalid_task_command")
        spec = json.loads(encoded)
        argv = spec["argv"]
        cwd = spec["cwd"] or cwd
    elif operation == "maintain_host":
        argv = maintenance_argv(argument)
    elif operation in ("deploy_container", "manage_container"):
        argv = profile_deploy_argv(argument)
        if (operation == "manage_container") != (argv[0] == sys.executable):
            fail("invalid_deployment_plan")
    else:
        argv = profile_diagnostic_argv(operation, argument)
    path = task_path(run)
    spec = {"argv": argv, "cwd": cwd}
    if operation == "save_note":
        spec["note"] = text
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
    return task_action("task_inspect", [run] if output else [run, "status"])


def task_action(op, args):
    run = args[0]
    path = task_path(run)
    if op == "task_prepare":
        return task_prepare(run, json.loads(bytes.fromhex(args[1])))
    if op == "profile_submit":
        if len(args) not in (3, 4) or (len(args) == 4 and args[3] not in ("yes", "no")):
            fail("invalid_profile_scope")
        return profile_submit(run, args[1], args[2], len(args) == 3 or args[3] == "yes")
    if not (path / "spec.json").is_file():
        fail("task_not_found")
    leasefile = path / "access.json"
    if op in ("profile_status", "profile_result"):
        if (path / "profile_revoked").exists() or not json.loads((path / "spec.json").read_text()).get("operation"):
            fail("task_access_revoked")
        return task_action("task_inspect", [run] if op == "profile_result" else [run, "status"])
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
        if not (STATE / "manager.sock").is_socket():
            fail("agent_offline_for_user")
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
    if op == "task_result" or (op == "task_inspect" and len(args) == 1):
        tail = base64.b64decode(state.get("tail", ""))
        reply["output"] = tail.decode("utf-8", errors="replace")
        reply["truncated"] = state.get("bytes", 0) > len(tail)
    return reply
