"""Apply one reviewed container operation on the selected user's Docker socket."""
import copy
import http.client
import json
import re
import socket
import sys
from urllib.parse import quote


class OperationError(Exception):
    pass


class Engine:
    def __init__(self, path):
        self.path = path

    def call(self, method, path, body=None, allow=()):
        connection = http.client.HTTPConnection("localhost", timeout=140)
        try:
            connection.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            connection.sock.settimeout(connection.timeout)
            connection.sock.connect(self.path)
            connection.request(method, path, None if body is None else json.dumps(body),
                               {"Content-Type": "application/json"})
            response = connection.getresponse()
            if response.status in allow:
                return None
            if response.status // 100 != 2:
                # Engine messages and inspect bodies may contain environment values.
                raise OperationError("Docker %s %s returned HTTP %d" %
                                     (method, path.split("?")[0], response.status))
            raw = response.read(4 * 1024 * 1024 + 1)
            if len(raw) > 4 * 1024 * 1024:
                raise OperationError("Docker response too large")
            return json.loads(raw) if raw else None
        finally:
            connection.close()


def replacement(inspect, address, host_port, container_port):
    config = copy.deepcopy(inspect["Config"])
    host = copy.deepcopy(inspect["HostConfig"])
    networks = inspect["NetworkSettings"].get("Networks") or {}
    if (host.get("AutoRemove") or host.get("VolumesFrom") or
            host.get("NetworkMode") in ("host", "none") or
            host.get("NetworkMode", "").startswith("container:") or
            (config.get("Labels") or {}).get("com.docker.swarm.service.id")):
        raise OperationError("This container requires its original deployment configuration")
    endpoints = {}
    for network, state in networks.items():
        if state.get("IPAMConfig") or state.get("Links"):
            raise OperationError("Use the original network configuration for a static IP or link")
        endpoints[network] = {k: state[k] for k in ("Aliases", "DriverOpts", "GwPriority")
                              if state.get(k)}
    key = container_port + "/tcp"
    bindings = host.get("PortBindings") or {}
    entries = bindings.get(key) or []
    same = [i for i, entry in enumerate(entries) if entry["HostPort"] == host_port]
    new = {"HostIp": address, "HostPort": host_port}
    if len(same) == 1:
        index = same[0]
    elif len(entries) <= 1:
        index = 0
    else:
        raise OperationError("Multiple bindings match this container port")
    if entries and entries[index] == new:
        return None
    if entries:
        entries[index] = new
    else:
        entries.append(new)
    bindings[key] = entries
    host["PortBindings"] = bindings
    config["ExposedPorts"] = dict(config.get("ExposedPorts") or {}, **{key: {}})
    # Docker allocates fresh anonymous volumes unless their existing names are supplied.
    mounts = host.get("Mounts") or []
    for actual in inspect.get("Mounts", []):
        if actual["Type"] != "volume":
            continue
        dest, source = actual["Destination"], actual["Name"]
        explicit = next((m for m in mounts if m["Target"] == dest), None)
        if explicit is not None:
            explicit["Source"] = source
            continue
        binds = host.get("Binds") or []
        if any(len(b.split(":")) >= 2 and b.split(":")[1] == dest for b in binds):
            continue
        if dest in binds:
            binds[binds.index(dest)] = source + ":" + dest
            continue
        mounts.append({"Type": "volume", "Source": source, "Target": dest,
                       "ReadOnly": not actual.get("RW", True)})
    if mounts:
        host["Mounts"] = mounts
    return dict(config, Image=inspect["Image"], HostConfig=host,
                NetworkingConfig={"EndpointsConfig": endpoints})


def manage(engine, action, original, name, address, host_port, container_port):
    path = "/containers/" + original
    info = engine.call("GET", path + "/json")
    if info["Id"] != original or info["Name"] != "/" + name:
        raise OperationError("Container identity changed; inspect it again")
    status = info["State"]["Status"]
    if status not in ("running", "exited", "created"):
        raise OperationError("Container state is " + status)
    running = status == "running"
    auto = info["HostConfig"].get("AutoRemove", False)
    if action in ("stop", "remove", "stop_remove"):
        if running and action == "remove":
            raise OperationError("Container is running; select stop-and-remove")
        if auto and running:
            raise OperationError("Docker would automatically remove this container and its anonymous volumes on stop")
        if running:
            engine.call("POST", path + "/stop", allow=(304,))
        if action != "stop":
            engine.call("DELETE", path + "?force=false&v=false")
        return ("Stopped " if action == "stop" else "Removed ") + original
    if action != "rebind":
        raise OperationError("Unknown container operation")
    spec = replacement(info, address, host_port, container_port)
    if spec is None:
        return "Binding already configured for " + original
    backup = "cc-backup-" + original[:24]
    candidate = engine.call("POST", "/containers/create?name=cc-new-" + original[:24], spec)["Id"]
    if not re.fullmatch("[a-f0-9]{64}", candidate):
        raise OperationError("Invalid replacement ID from Docker")
    new = "/containers/" + candidate
    policy = info["HostConfig"].get("RestartPolicy") or {}
    restart = policy.get("Name") not in (None, "", "no")
    stopped = renamed = policy_changed = False
    try:
        if restart:
            engine.call("POST", path + "/update", {"RestartPolicy": {"Name": "no"}})
            policy_changed = True
        if running:
            engine.call("POST", path + "/stop", allow=(304,))
            stopped = True
        engine.call("POST", path + "/rename?name=" + backup)
        renamed = True
        engine.call("POST", new + "/rename?name=" + quote(name, safe=""))
        if running:
            engine.call("POST", new + "/start")
    except Exception as error:
        try:
            engine.call("DELETE", new + "?force=true&v=false", allow=(404,))
            if renamed:
                engine.call("POST", path + "/rename?name=" + quote(name, safe=""))
            if policy_changed:
                engine.call("POST", path + "/update", {"RestartPolicy": policy})
            if stopped:
                engine.call("POST", path + "/start", allow=(304,))
        except Exception:
            raise OperationError("Recovery incomplete; inspect original " + original) from None
        raise OperationError("Replacement failed; original retained. " + str(error)) from None
    return "Replacement %s; original %s retained as %s" % (candidate, original, backup)


def remove_image(engine, target):
    if not re.fullmatch("sha256:[a-f0-9]{64}", target):
        raise OperationError("Expected a full image ID")
    path = "/images/" + target
    info = engine.call("GET", path + "/json")
    if info["Id"] != target or info.get("RepoTags") or info.get("RepoDigests"):
        raise OperationError("Image is still named; inspect dangling images again")
    engine.call("DELETE", path + "?force=false&noprune=true")
    return "Removed image " + target


if __name__ == "__main__":
    try:
        engine = Engine(sys.argv[1])
        if sys.argv[2] == "remove_image":
            print(remove_image(engine, sys.argv[3]))
        else:
            print(manage(engine, *sys.argv[2:]))
    except (OperationError, OSError, http.client.HTTPException, KeyError, ValueError) as err:
        print(str(err) if isinstance(err, OperationError) else "Docker operation could not complete",
              file=sys.stderr)
        sys.exit(1)
