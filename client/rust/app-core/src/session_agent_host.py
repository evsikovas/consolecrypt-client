"""ConsoleCrypt's per-account Linux session agent lifecycle helper, invoked over an open SSH channel."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import pwd
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time

if "task_action" not in globals():
    # Standalone diagnostics use the sibling module. SSH receives both sources
    # embedded in the signed client and never loads Python from the host's cwd.
    exec(Path(__file__).with_name("session_agent_tasks.py").read_bytes(), globals())


def preferred_version():
    if platform.machine() == "x86_64":
        try:
            libc = os.confstr("CS_GNU_LIBC_VERSION") or ""
        except (ValueError, OSError):
            libc = ""
        version = re.fullmatch(r"glibc (\d+)\.(\d+)(?:\.\d+)?", libc)
        if version and (2, 17) <= tuple(map(int, version.groups())) < (2, 30):
            return "1c8778bf8b0b057d"
    return "7b9e9711f805"


VERSION = preferred_version()
UNIT = "consolecrypt-session-agent.service"
MARKER = "# Managed by ConsoleCrypt Session Agent\n"
HOME = Path.home()
ROOT = HOME / ".local/share/consolecrypt/session-agent"
STATE = HOME / ".local/state/consolecrypt/ta"
# Never publish a system command pointing into an overridden HOME or another account.
SYSTEM_BIN = Path("/usr/local/bin") if os.getuid() == 0 and HOME == Path(pwd.getpwuid(0).pw_dir) else None
UNIT_FILE = HOME / ".config/systemd/user" / UNIT
PROGRAMS = ("cc-terminal-agent-pilot", "cc-terminal-control")


def fail(message):
    raise ValueError(message)


def private_dir(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    meta = path.lstat()
    if not stat.S_ISDIR(meta.st_mode) or meta.st_uid != os.getuid() or meta.st_mode & 0o077:
        fail("directory_not_private")


def systemctl(*args, check=True, timeout=15):
    env = os.environ.copy()
    # sshd's non-interactive exec channel can omit the runtime directory
    # even when logind has already started this account's manager.
    if not env.get("XDG_RUNTIME_DIR"):
        runtime = Path("/run/user") / str(os.getuid())
        try:
            meta = runtime.lstat()
        except FileNotFoundError:
            pass
        else:
            if stat.S_ISDIR(meta.st_mode) and meta.st_uid == os.getuid() and stat.S_IMODE(meta.st_mode) == 0o700:
                env["XDG_RUNTIME_DIR"] = str(runtime)
    return subprocess.run(["systemctl", "--user", *args], check=check, timeout=timeout, env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def policy_reason(linux, arch):
    if not linux or arch not in ("x86_64", "aarch64"):
        return "platform"
    if not shutil.which("systemctl") or not shutil.which("loginctl"):
        return "systemd_missing"
    try:
        linger = subprocess.run(["loginctl", "show-user", str(os.getuid()), "--property=Linger"],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return "loginctl_failed"
    value = linger.stdout.strip()
    if linger.returncode or value not in ("Linger=yes", "Linger=no"):
        return "loginctl_failed"
    if value == "Linger=no":
        return "linger_disabled"
    try:
        if systemctl("show", "--property=Version", check=False, timeout=3).returncode == 0:
            return None
    except (OSError, subprocess.TimeoutExpired):
        pass
    return "user_manager_unavailable"


def environment():
    linux = platform.system() == "Linux"
    arch = platform.machine()
    shell = pwd.getpwuid(os.getuid()).pw_shell or "/bin/sh"
    installed = (ROOT / "current/cc-terminal-control").is_file()
    version = (ROOT / "current").resolve().name if installed else None
    reason = policy_reason(linux, arch)
    prefs = STATE / "ui.json"
    settings = {}
    if prefs.is_file() and not prefs.is_symlink():
        try:
            settings = json.loads(prefs.read_text())
        except (UnicodeError, ValueError):
            pass
    if not isinstance(settings, dict) or not isinstance(settings.get("labels", {}), dict):
        settings = {}
    active = installed and shutil.which("systemctl") is not None and systemctl("is-active", UNIT, check=False).returncode == 0
    histories = sum(1 for p in STATE.glob("*/session-state/terminal.journal") if p.is_file())
    return dict(linux=linux, arch=arch, user=pwd.getpwuid(os.getuid()).pw_name, uid=os.getuid(), home=str(HOME),
                shell=shell, policy=reason is None, policy_reason=reason, installed=installed, active=active, version=version,
                large=settings.get("large", False), labels=settings.get("labels", {}),
                histories=histories,
                socket=str(STATE / "manager.sock"), state=str(STATE), available_version=VERSION)


def owned_unit():
    if UNIT_FILE.is_symlink() or (UNIT_FILE.exists() and not UNIT_FILE.read_text().startswith(MARKER)):
        fail("unit_conflict")


def manager_call(method, params=None):
    command = [str(ROOT / "current/cc-terminal-control"), "call", str(STATE / "manager.sock"), method]
    if params is not None:
        command.append(json.dumps(params))
    result = subprocess.run(command, capture_output=True, check=True, text=True, timeout=6)
    return json.loads(result.stdout)


def idle():
    if (STATE / "manager.sock").exists():
        for row in manager_call("session.list"):
            if row["running"] and not manager_call("session.get", {"session": row["session"]})["state"]["eof"]:
                fail("sessions_running")
    elif systemctl("is-active", UNIT, check=False).returncode == 0:
        fail("manager_unreachable")


def publish_link(target):
    with tempfile.TemporaryDirectory(dir=ROOT) as temp:
        link = Path(temp) / "current"
        link.symlink_to(target)
        link.replace(ROOT / "current")


# The command runs independently of the SSH helper in the same Linux account.
# Keep it outside the verified native release directory.
def cli_bytes():
    source = globals().get("SESSION_CLI")
    if source is None:  # Standalone lifecycle tests.
        source = (Path(__file__).resolve().parents[3] / "session-agent/cc_session.py").read_text(encoding="utf-8")
    return (f"#!{sys.executable} -I\n" + source.partition("\n")[2].replace("\r\n", "\n")).encode()


def cli_links():
    yield HOME / ".local/bin/cc-session"
    # Ubuntu's root login shell may omit ~/.local/bin.
    if SYSTEM_BIN is not None and SYSTEM_BIN.is_dir():
        yield SYSTEM_BIN / "cc-session"


def cli_current():
    command = ROOT / "cc-session"
    try:
        meta = command.lstat()
        expected = cli_bytes()
        # Only a free name can be repaired by a regular update. A custom
        # command (even a dangling symlink) must not trigger an update loop.
        return (stat.S_ISREG(meta.st_mode) and meta.st_uid == os.getuid()
                and stat.S_IMODE(meta.st_mode) == 0o700 and meta.st_nlink == 1
                and meta.st_size == len(expected) and command.read_bytes() == expected
                and all(os.path.lexists(link) for link in cli_links()))
    except OSError:
        return False


def publish_cli():
    command = ROOT / "cc-session"
    with tempfile.TemporaryDirectory(dir=ROOT) as tmp:
        staged = Path(tmp) / "cc-session"
        staged.write_bytes(cli_bytes())
        staged.chmod(0o700)
        staged.replace(command)
    # Never replace an existing user command or edit login scripts.
    for link in cli_links():
        try:
            if link.parent != SYSTEM_BIN:
                link.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
            link.symlink_to(command)
        except OSError:
            # An occupied name or read-only directory does not prevent
            # installation of the per-account service or the other link.
            continue


def remove_cli():
    command = ROOT / "cc-session"
    for link in cli_links():
        if link.is_symlink() and os.readlink(link) == str(command):
            link.unlink(missing_ok=True)
    command.unlink(missing_ok=True)


def install(stage, hashes, env):
    if not env["policy"]:
        fail("logout_policy")
    if len(os.fsencode(STATE / ("s" * 32) / "data.sock")) > 100:
        fail("socket_path_too_long")
    owned_unit()
    previous_unit = UNIT_FILE.read_bytes() if UNIT_FILE.exists() else None
    if env["installed"]:
        idle()
    version_dir = ROOT / VERSION
    old_target = os.readlink(ROOT / "current") if (ROOT / "current").is_symlink() else None
    for i, program in enumerate(PROGRAMS):
        path = stage / program
        meta = path.lstat()
        if not stat.S_ISREG(meta.st_mode) or meta.st_uid != os.getuid() or meta.st_nlink != 1:
            fail("invalid_staged_file")
        if hashlib.sha256(path.read_bytes()).hexdigest() != hashes[i]:
            fail("checksum_mismatch")
        path.chmod(0o700)
    existing_version = version_dir.exists()
    if existing_version:
        if version_dir.is_symlink() or any(hashlib.sha256((version_dir / p).read_bytes()).hexdigest() != h for p,h in zip(PROGRAMS, hashes)):
            fail("installed_files_changed")
    else:
        stage.rename(version_dir)
    private_dir(STATE)
    UNIT_FILE.parent.mkdir(parents=True, exist_ok=True)
    unit = (MARKER + "[Unit]\nDescription=ConsoleCrypt terminal sessions\n[Service]\n"
            "Type=simple\nUMask=0077\n"
            "ExecStart=\"%h/.local/share/consolecrypt/session-agent/current/cc-terminal-control\" "
            "serve \"%h/.local/state/consolecrypt/ta\" --daemon "
            "\"%h/.local/share/consolecrypt/session-agent/current/cc-terminal-agent-pilot\"\n")
    with tempfile.NamedTemporaryFile(mode="w", dir=UNIT_FILE.parent, delete=False) as out:
        out.write(unit)
        unit_tmp = Path(out.name)
    try:
        unit_tmp.replace(UNIT_FILE)
        publish_link(VERSION)
        systemctl("daemon-reload")
        systemctl("restart", UNIT)
        deadline = time.monotonic() + 6
        while True:
            status = subprocess.run([str(ROOT / "current/cc-terminal-control"), "call", str(STATE / "manager.sock"),
                                     "protocol.info"], capture_output=True, timeout=4)
            if status.returncode == 0 and json.loads(status.stdout).get("control") == "CCC2/1":
                publish_cli()
                break
            if time.monotonic() >= deadline:
                fail("manager_unreachable")
            time.sleep(0.1)
    except Exception:
        unit_tmp.unlink(missing_ok=True)
        systemctl("stop", UNIT, check=False)
        if old_target:
            publish_link(old_target)
        else:
            (ROOT / "current").unlink(missing_ok=True)
        if previous_unit is None:
            UNIT_FILE.unlink(missing_ok=True)
        else:
            UNIT_FILE.write_bytes(previous_unit)
        systemctl("daemon-reload", check=False)
        if old_target and env["active"]:
            systemctl("restart", UNIT, check=False)
        if not existing_version and old_target != VERSION:
            remove_version(VERSION)
        raise

    if old_target and old_target != VERSION:
        remove_version(old_target)


def remove_version(name):
    if not re.fullmatch(r"[a-f0-9]{8,64}", name):
        return
    directory = ROOT / name
    if directory.is_symlink() or not directory.is_dir():
        return
    if {entry.name for entry in directory.iterdir()} != set(PROGRAMS):
        return
    for program in PROGRAMS:
        path = directory / program
        if not stat.S_ISREG(path.lstat().st_mode) or path.stat().st_uid != os.getuid():
            return
    for program in PROGRAMS:
        (directory / program).unlink()
    directory.rmdir()


def ansible_pointers(read_digests=False, directory_path="/etc/consolecrypt-service"):
    # These are public installation hints. The Runner verifies identity over
    # its original SSH route before it accepts a job or returns a result.
    try:
        fd = os.open(directory_path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return {}
    except OSError:
        if read_digests:
            fail("service_catalog_unreadable")
        return {}
    try:
        directory = os.fstat(fd)
        if directory.st_uid != 0 or directory.st_mode & 0o022:
            if read_digests:
                fail("service_catalog_unreadable")
            return {}
        instances = {}
        with os.scandir(fd) as entries:
            for index, entry in enumerate(entries):
                if index >= 4096 or len(instances) >= 256:
                    if read_digests:
                        fail("service_catalog_unreadable")
                    break
                if not re.fullmatch(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\.json", entry.name):
                    continue
                metadata = entry.stat(follow_symlinks=False)
                if (stat.S_ISREG(metadata.st_mode) and metadata.st_uid == 0
                        and stat.S_IMODE(metadata.st_mode) == 0o444 and metadata.st_nlink == 1):
                    identity = entry.name[:-5]
                    instances[identity] = None
                    if read_digests and 0 < metadata.st_size <= 4096:
                        try:
                            pointer = os.open(entry.name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=fd)
                            with os.fdopen(pointer, "rb") as stream:
                                current = os.fstat(stream.fileno())
                                if (current.st_dev, current.st_ino) != (metadata.st_dev, metadata.st_ino):
                                    continue
                                value = json.loads(stream.read(4097))
                                if (not isinstance(value, dict) or set(value) != {"version", "bundle"} or
                                        type(value["version"]) is not int or value["version"] != 1):
                                    continue
                                digest = value["bundle"]
                            if isinstance(digest, str) and re.fullmatch(r"[a-f0-9]{64}", digest):
                                instances[identity] = digest
                        except (OSError, ValueError, AttributeError):
                            continue
                elif read_digests:
                    fail("service_catalog_unreadable")
        if read_digests and None in instances.values():
            fail("service_catalog_unreadable")
        return instances
    except OSError:
        if read_digests:
            fail("service_catalog_unreadable")
        return {}
    finally:
        os.close(fd)


def dispatch(op, args):
    if op == "runner_services" and not args:
        try:
            release = platform.freedesktop_os_release()
        except (AttributeError, OSError):
            release = {}
        try:
            libc = os.confstr("CS_GNU_LIBC_VERSION") or ""
        except (ValueError, OSError):
            libc = ""
        try:
            manager = subprocess.run(["/usr/bin/systemctl", "--version"], capture_output=True, text=True, timeout=5)
            version = int(manager.stdout.splitlines()[0].split()[1]) if Path("/run/systemd/system").is_dir() else 0
        except (OSError, ValueError, IndexError, subprocess.TimeoutExpired):
            version = 0
        session = environment()
        pointers = ansible_pointers(read_digests=True)
        stopped = {}
        running = []
        if pointers:
            units = {"consolecrypt-service@" + key + ".service": key for key in pointers}
            for key, digest in pointers.items():
                if digest and (Path("/opt/consolecrypt/service-bundles") / digest /
                               "runner/consolecrypt_runner/service/run_contexts.py").is_file():
                    units["consolecrypt-runs-" + key + ".service"] = key
            try:
                status = subprocess.run(["/usr/bin/systemctl", "show", "-p", "Id", "-p", "ActiveState", *units],
                                        check=True, capture_output=True, text=True, timeout=5)
                active_units = set()
                for block in status.stdout.strip().split("\n\n"):
                    fields = dict(line.split("=", 1) for line in block.splitlines() if "=" in line)
                    key = units.get(fields.get("Id"))
                    if key and fields.get("ActiveState") == "active":
                        active_units.add(fields["Id"])
                    if key and fields.get("ActiveState") in {"inactive", "failed"} and pointers[key]:
                        stopped[key] = pointers[key]
                inactive = {key for unit, key in units.items() if unit not in active_units}
                running = sorted(set(pointers) - inactive)
            except (OSError, subprocess.SubprocessError):
                pass
        return {"instances": sorted(pointers), "active_instances": running, "installed_packages": pointers, "stopped_packages": stopped,
                "system": platform.system(), "libc": libc,
                "systemd": version, "login_uid": os.getuid(),
                "incomplete_installation": not pointers and (os.path.lexists("/opt/cc-runtime") or
                    os.path.lexists("/opt/consolecrypt/service-bundles")),
                "session_installed": session["installed"], "session_active": session["active"],
                "session_policy": session["policy_reason"],
                "distribution": release.get("ID", ""), "version": release.get("VERSION_ID", ""),
                "machine": platform.machine(), "userspace_bits": struct.calcsize("P") * 8}
    if op == "probe":
        env = environment()
        if not args:
            if env.get("installed"):
                env["session_cli_current"] = cli_current()
            env["tasks"] = task_list()
            env["ansibleInstances"] = sorted(ansible_pointers())
        # Old labels stay with the histories. Only current sockets need a UI label.
        env["labels"] = {key: label for key, label in env["labels"].items()
                         if re.fullmatch(r"[a-z0-9]{32}", key) and isinstance(label, str)
                         and (STATE / key / "data.sock").is_socket()}
        return env
    if platform.system() != "Linux" or platform.machine() not in ("x86_64", "aarch64"):
        fail("unsupported")
    if op == "enable_linger":
        env = environment()
        if env["policy"]:
            return {}
        if env["policy_reason"] != "linger_disabled":
            fail(env["policy_reason"])
        # This operation is requested separately after the user confirms
        # the persistent account setting. Never prompt for sudo over SSH.
        result = subprocess.run(["loginctl", "--no-ask-password", "enable-linger", str(os.getuid())],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
        if result.returncode:
            fail("linger_denied")
        deadline = time.monotonic() + 3
        while True:
            reason = policy_reason(True, env["arch"])
            if reason is None:
                return {}
            if reason not in ("user_manager_unavailable", "linger_disabled") or time.monotonic() >= deadline:
                fail(reason)
            time.sleep(0.25)
    if op in ("profile_submit", "profile_result", "profile_status"):
        if not args or not re.fullmatch(r"[a-f0-9]{32}", args[0]):
            fail("invalid_task_id")
        # A completed result belongs to this user and outlives the supervisor.
        # Only a new task needs the installed and running agent.
        if not (STATE / "tasks" / args[0] / "spec.json").is_file():
            if not (ROOT / "current/cc-terminal-control").is_file():
                fail("agent_not_installed_for_user")
            if op != "profile_submit":
                fail("task_not_found")
            if not (STATE / "manager.sock").is_socket():
                fail("agent_offline_for_user")
    private_dir(ROOT)
    lock = os.open(ROOT / "lifecycle.lock", os.O_NOFOLLOW | os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if op == "task_delete":
            private_dir(STATE)
            return delete_tasks(args)
        if op in ("profile_submit", "profile_result", "profile_status", "task_prepare", "task_grant", "task_revoke", "task_start", "task_status", "task_result", "task_inspect"):
            private_dir(STATE)
            return task_action(op, args)
        env = environment()
        if op in ("create", "preference"):
            private_dir(STATE)
            settings = {"labels":env["labels"], "large":env["large"]}
            if op == "create":
                if not re.fullmatch(r"[a-z0-9]{32}", args[0]) or len(args[1]) > 256:
                    fail("invalid_label")
                settings["labels"][args[0]] = bytes.fromhex(args[1]).decode("utf-8")
            else:
                settings["large"] = args == ["large"]
            with tempfile.NamedTemporaryFile(mode="w", dir=STATE, delete=False) as out:
                json.dump(settings, out)
                staged = Path(out.name)
            staged.replace(STATE / "ui.json")
            if op == "create":
                # All GUI starts and service changes take the same account lock.
                # A session cannot start between the lifecycle idle check and stop.
                params = {"session":args[0], "command":[env["shell"]], "mode":"disk", "cwd":str(HOME)}
                command = [str(ROOT / "current/cc-terminal-control"), "call", str(STATE / "manager.sock"),
                           "session.create", json.dumps(params)]
                result = subprocess.run(command, capture_output=True, check=True, text=True, timeout=15)
                return json.loads(result.stdout)
            return {}
        if op == "start" and env["installed"]:
            owned_unit()
            if not env["policy"]:
                fail("logout_policy")
            systemctl("start", UNIT)
            return {}
        if op == "stage":
            if not env["policy"]:
                fail("logout_policy")
            return {"path":tempfile.mkdtemp(prefix="stage-", dir=ROOT)}
        if op in ("install", "discard"):
            if not re.fullmatch(r"stage-[a-zA-Z0-9_]+", args[0]):
                fail("invalid_stage")
            stage = ROOT / args[0]
            if stage.is_symlink() or not stage.is_dir():
                fail("invalid_stage")
            try:
                if op == "install":
                    if len(args) != 3 or not all(re.fullmatch(r"[a-f0-9]{64}", s) for s in args[1:]):
                        fail("invalid_checksums")
                    install(stage, args[1:], env)
            finally:
                if stage.exists():
                    shutil.rmtree(stage)
            return {}
        if op == "remove" and env["installed"]:
            owned_unit()
            idle()
            target = os.readlink(ROOT / "current")
            if not re.fullmatch(r"[a-f0-9]{8,64}", target):
                fail("unknown_installed_version")
            systemctl("stop", UNIT)
            UNIT_FILE.unlink(missing_ok=True)
            systemctl("daemon-reload")
            (ROOT / "current").unlink()
            remove_cli()
            remove_version(target)
            return {}
        fail("unknown_operation")
    finally:
        os.close(lock)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        print(json.dumps(dispatch(sys.argv[1], sys.argv[2:])))
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        print(json.dumps({"error":str(exc)[:240]}))
        sys.exit(1)
