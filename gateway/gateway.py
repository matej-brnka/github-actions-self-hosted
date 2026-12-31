"""Docker gateway between isolated CI machines and OrbStack's Docker engine.

Runs as one container on the engine. For each CI machine it serves two unix
sockets inside that machine's file system:

  docker.sock  the Docker API, limited to objects created by the same machine
  ports.sock   tells the machine which ports are published, and tunnels to them

It exists so that CI can share the engine with local development without being
able to list, change or delete development containers, networks or volumes.
It protects against accidents and ordinary misuse. It is not a sandbox for
hostile code: see docs/SECURITY-MODEL.md.
"""
import http.client
import json
import os
import re
import socket
import sys
import threading
import time
from urllib.parse import parse_qs, urlencode

MACHINES = os.environ.get("CI_RUNNER_MACHINES", "/mnt/machines")
ENGINE = os.environ.get("CI_RUNNER_ENGINE", "/var/run/docker.sock")
PREFIX = "ci-runner-"
BASE = "ci-runner-base"
RUN_DIR = "opt/ci-runner/run"
LABEL = "ci-runner.machine"
PORTS_LABEL = "ci-runner.ports"
BUILTIN_NETWORKS = {"bridge", "default", "none"}
DENIED_CAPS = {"ALL", "SYS_ADMIN", "SYS_MODULE", "SYS_RAWIO", "SYS_BOOT", "DAC_READ_SEARCH", "BPF"}
BUILDKIT = re.compile(r"^(docker\.io/)?moby/buildkit(:[\w.-]+)?(@sha256:[0-9a-f]{64})?$")
MAX_BODY = 16 * 1024 * 1024


class Denied(Exception):
    def __init__(self, message, status=403):
        super().__init__(message)
        self.status = status


def log(*args):
    print(*args, file=sys.stderr, flush=True)


# --- engine access ---------------------------------------------------------

class EngineConnection(http.client.HTTPConnection):
    def __init__(self, timeout=60):
        super().__init__("docker", timeout=timeout)

    def connect(self):
        self.sock = engine_socket()
        self.sock.settimeout(self.timeout)


def engine_socket():
    sock = socket.socket(socket.AF_UNIX)
    sock.connect(ENGINE)
    return sock


def api(method, path, body=None, timeout=60):
    conn = EngineConnection(timeout)
    try:
        data = None if body is None else json.dumps(body).encode()
        headers = {"Content-Type": "application/json"} if data is not None else {}
        conn.request(method, path, data, headers)
        response = conn.getresponse()
        return response.status, response.read()
    finally:
        conn.close()


# --- policy ----------------------------------------------------------------

def check_keys(obj, known):
    """The engine matches JSON keys case-insensitively, so refuse odd spellings."""
    lowered = {k.lower(): k for k in known}
    for key in obj:
        if lowered.get(key.lower(), key) != key:
            raise Denied(f"unexpected spelling of field {key!r}", 400)


def add_label_filter(query, machine):
    params = parse_qs(query, keep_blank_values=True)
    try:
        filters = json.loads(params.get("filters", ["{}"])[0] or "{}")
        labels = filters.get("label", [])
        labels = [k for k, v in labels.items() if v] if isinstance(labels, dict) else list(labels)
    except (ValueError, AttributeError, TypeError) as error:
        raise Denied("invalid filters", 400) from error
    filters["label"] = labels + [f"{LABEL}={machine}"]
    params["filters"] = [json.dumps(filters)]
    return urlencode(params, doseq=True)


def with_label(labels, machine):
    if isinstance(labels, list):  # not used by the API, but cheap to accept
        labels = dict(item.partition("=")[::2] for item in labels)
    labels = {k: v for k, v in (labels or {}).items() if not k.startswith("ci-runner.")}
    labels[LABEL] = machine
    return labels


def resolve(root, path):
    """Resolve symlinks the way the machine would, without ever leaving root."""
    pending = [p for p in path.split("/") if p not in ("", ".")]
    done = []
    links = 0
    while pending:
        part = pending.pop(0)
        if part == "..":
            if done:
                done.pop()
            continue
        full = os.path.join(root, *done, part)
        if os.path.islink(full):
            links += 1
            if links > 40:
                raise Denied(f"too many symbolic links in {path}", 400)
            target = os.readlink(full)
            if target.startswith("/"):
                done = []
            pending = [p for p in target.split("/") if p not in ("", ".")] + pending
        else:
            done.append(part)
    return "/" + "/".join(done)


class Policy:
    """Decides what one machine may do and rewrites requests accordingly."""

    def __init__(self, machine, call=api):
        self.machine = machine
        self.root = os.path.join(MACHINES, machine)
        self.api = call

    # ownership

    def _inspect(self, kind, ref):
        if not re.fullmatch(r"[\w][\w.-]*", ref):
            raise Denied(f"invalid name {ref!r}", 400)
        path = f"/containers/{ref}/json" if kind == "container" else f"/{kind}s/{ref}"
        status, data = self.api("GET", path)
        if status == 404:
            return None
        if status != 200:
            raise Denied(f"cannot inspect {kind} {ref}", 502)
        return json.loads(data)

    def _owned(self, kind, info):
        labels = info["Config"].get("Labels") if kind == "container" else info.get("Labels")
        return (labels or {}).get(LABEL) == self.machine

    def require(self, kind, ref):
        info = self._inspect(kind, ref)
        if info is None or not self._owned(kind, info):
            raise Denied(f"No such {kind}: {ref}", 404)

    def ensure_volume(self, name):
        info = self._inspect("volume", name)
        if info is None:
            status, _ = self.api("POST", "/volumes/create",
                                 {"Name": name, "Labels": {LABEL: self.machine}})
            if status != 201:
                raise Denied(f"cannot create volume {name}", 502)
        elif not self._owned("volume", info):
            raise Denied(f"volume {name} already exists outside this CI machine", 409)

    # rewriting

    def bind_source(self, source):
        if os.path.normpath(source) in ("/var/run/docker.sock", "/run/docker.sock"):
            return f"/mnt/machines/{self.machine}/{RUN_DIR}/docker.sock"
        own = f"/mnt/machines/{self.machine}"
        if source == own or source.startswith(own + "/"):
            source = source[len(own):] or "/"
        path = resolve(self.root, source)
        if re.match(r"^/(proc|sys|dev|run)(/|$)", path):
            raise Denied(f"bind mount of {source} is not supported on the local runner")
        return own + path

    def _namespace(self, name, value):
        if value == "host":
            raise Denied(f"{name}=host is not supported on the local runner")
        if value and value.startswith("container:"):
            self.require("container", value.split(":", 1)[1])

    def _network(self, name):
        if name and name not in BUILTIN_NETWORKS and not name.startswith("container:"):
            self.require("network", name)

    def create_container(self, body):
        check_keys(body, ["HostConfig", "Labels", "Image", "NetworkingConfig"])
        host = body.get("HostConfig") or {}
        body["HostConfig"] = host
        check_keys(host, [
            "Binds", "Mounts", "Privileged", "PidMode", "IpcMode", "UTSMode", "UsernsMode",
            "CgroupnsMode", "NetworkMode", "CapAdd", "Devices", "DeviceRequests",
            "DeviceCgroupRules", "SecurityOpt", "VolumesFrom", "Links", "PortBindings",
            "VolumeDriver", "CgroupParent"])

        if host.get("Privileged") and not BUILDKIT.match(body.get("Image") or ""):
            raise Denied("privileged containers are not allowed on the local runner")
        for field in ("Devices", "DeviceRequests", "DeviceCgroupRules"):
            if host.get(field):
                raise Denied(f"{field} is not allowed on the local runner")
        caps = {c.upper().removeprefix("CAP_") for c in host.get("CapAdd") or []}
        if caps & DENIED_CAPS:
            raise Denied(f"capability {sorted(caps & DENIED_CAPS)[0]} is not allowed")
        if any("systempaths" in o for o in host.get("SecurityOpt") or []):
            raise Denied("systempaths option is not allowed")
        if host.get("CgroupParent"):
            raise Denied("CgroupParent is not allowed")
        for field in ("PidMode", "IpcMode", "UTSMode", "UsernsMode", "NetworkMode"):
            self._namespace(field, host.get(field))

        self._network(host.get("NetworkMode"))
        for name in ((body.get("NetworkingConfig") or {}).get("EndpointsConfig") or {}):
            self._network(name)
        for ref in (host.get("VolumesFrom") or []) + (host.get("Links") or []):
            self.require("container", ref.split(":", 1)[0].lstrip("/"))

        binds = []
        for bind in host.get("Binds") or []:
            source, sep, rest = bind.partition(":")
            if source.startswith("/"):
                source = self.bind_source(source)
            elif sep:
                self.ensure_volume(source)
            binds.append(source + sep + rest)
        if binds:
            host["Binds"] = binds
        for mount in host.get("Mounts") or []:
            check_keys(mount, ["Type", "Source", "VolumeOptions"])
            kind = mount.get("Type")
            if kind == "bind":
                mount["Source"] = self.bind_source(mount.get("Source") or "")
            elif kind == "volume":
                options = mount.get("VolumeOptions") or {}
                check_keys(options, ["DriverConfig"])
                if (options.get("DriverConfig") or {}).get("Options"):
                    raise Denied("volume driver options are not allowed")
                if mount.get("Source"):
                    self.ensure_volume(mount["Source"])
            elif kind not in ("tmpfs", "image"):
                raise Denied(f"mount type {kind} is not allowed")

        # Publish on a free loopback port and remember the requested one. The
        # machine forwards its own localhost:<requested>, so jobs never collide
        # with ports used by development containers or other jobs.
        requested = {}
        bindings = host.get("PortBindings") or {}
        for port, entries in bindings.items():
            wanted = [e.get("HostPort") for e in entries or [] if e.get("HostPort")]
            requested[port] = sorted({p for p in wanted if p.isdigit()})
            bindings[port] = [{"HostIp": "127.0.0.1", "HostPort": ""}]
        body["Labels"] = with_label(body.get("Labels"), self.machine)
        body["Labels"][PORTS_LABEL] = json.dumps(requested)
        return body

    def create_network(self, body):
        check_keys(body, ["Driver", "Labels", "ConfigFrom"])
        if body.get("Driver") not in (None, "", "bridge", "default"):
            raise Denied(f"network driver {body['Driver']} is not allowed")
        body["Labels"] = with_label(body.get("Labels"), self.machine)
        return body

    def create_volume(self, body):
        check_keys(body, ["Name", "Driver", "DriverOpts", "Labels"])
        if body.get("DriverOpts") and body["DriverOpts"].get("type") != "tmpfs":
            raise Denied("volume driver options are not allowed")
        if body.get("Name"):
            info = self._inspect("volume", body["Name"])
            if info is not None and not self._owned("volume", info):
                raise Denied(f"volume {body['Name']} already exists outside this CI machine", 409)
        body["Labels"] = with_label(body.get("Labels"), self.machine)
        return body

    def route(self, method, path, query):
        """Return (query, body_rewriter, canned_response) or raise Denied."""
        if ".." in path or "//" in path:
            raise Denied("invalid path", 400)
        parts = path.strip("/").split("/")
        head, tail = parts[0], parts[1:]
        read = method in ("GET", "HEAD")
        allow = (query, None, None)
        scoped = lambda: (add_label_filter(query, self.machine), None, None)  # noqa: E731

        if path in ("/_ping", "/version", "/info", "/system/df") and read:
            return allow
        if path in ("/auth", "/session", "/grpc", "/build", "/build/cancel") and method == "POST":
            return allow
        if head == "distribution" and read:
            return allow
        if path == "/events" and read:
            return scoped()

        # Images and build cache are shared with development, so CI may add to
        # them but never delete: deletions succeed without doing anything.
        if path == "/build/prune" and method == "POST":
            return query, None, {"CachesDeleted": [], "SpaceReclaimed": 0}
        if path == "/images/prune" and method == "POST":
            return query, None, {"ImagesDeleted": [], "SpaceReclaimed": 0}
        if head == "images" and method == "DELETE":
            return query, None, []
        if head == "images" and (read or method == "POST"):
            return allow

        if head == "containers":
            if tail == ["json"] and read or tail == ["prune"] and method == "POST":
                return scoped()
            if tail == ["create"] and method == "POST":
                return query, self.create_container, None
            if tail and tail[0] not in ("json", "prune", "create"):
                self.require("container", tail[0])
                return allow
        if head == "exec" and tail and re.fullmatch(r"[0-9a-f]+", tail[0]):
            status, data = self.api("GET", f"/exec/{tail[0]}/json")
            if status != 200:
                raise Denied("No such exec instance", 404)
            self.require("container", json.loads(data)["ContainerID"])
            return allow
        if path == "/commit" and method == "POST":
            self.require("container", parse_qs(query).get("container", [""])[0])
            return allow
        if head == "networks":
            if not tail and read or tail == ["prune"] and method == "POST":
                return scoped()
            if tail == ["create"] and method == "POST":
                return query, self.create_network, None
            if tail and tail[0] in BUILTIN_NETWORKS and len(tail) == 1 and read:
                return allow
            if tail and tail[0] not in ("prune", "create"):
                self.require("network", tail[0])
                if tail[1:] and tail[1] in ("connect", "disconnect"):
                    return query, self.network_member, None
                return allow
        if head == "volumes":
            if not tail and read or tail == ["prune"] and method == "POST":
                return scoped()
            if tail == ["create"] and method == "POST":
                return query, self.create_volume, None
            if len(tail) == 1 and tail[0] not in ("prune", "create"):
                self.require("volume", tail[0])
                return allow
        raise Denied(f"{method} {path} is not allowed on the local runner")

    def network_member(self, body):
        check_keys(body, ["Container"])
        self.require("container", body.get("Container") or "")
        return body


def exec_create(body):
    check_keys(body, ["Privileged"])
    if body.get("Privileged"):
        raise Denied("privileged exec is not allowed on the local runner")
    return body


# --- published ports -------------------------------------------------------

class Ports:
    """Keeps the port forwarder in one machine informed."""

    def __init__(self, machine):
        self.machine = machine
        self.map = {}
        self.watcher = None
        self.seq = 0
        self.lock = threading.Lock()

    def refresh(self):
        with self.lock:
            query = urlencode({"filters": json.dumps({"label": [f"{LABEL}={self.machine}"]})})
            status, data = api("GET", f"/containers/json?{query}")
            if status != 200:
                return
            self.map = port_map(json.loads(data))
            self._push()

    def watch(self, conn):
        with self.lock:
            conn.settimeout(3)
            self.watcher = conn
        self.refresh()

    def _push(self):
        if self.watcher is None:
            return
        self.seq += 1
        try:
            message = {"seq": self.seq, "ports": sorted(self.map)}
            self.watcher.sendall(json.dumps(message).encode() + b"\n")
            # The answer means the machine is listening, so a job that connects
            # right after `docker run` returns does not race with the forwarder.
            while (line := read_line(self.watcher)):
                reply = json.loads(line)
                if reply["seq"] == self.seq:
                    if reply.get("errors"):
                        log(self.machine, "ports not forwarded:", reply["errors"])
                    return
            raise OSError("forwarder disconnected")
        except (OSError, ValueError) as error:
            log(self.machine, "port forwarder:", error)
            self.watcher.close()
            self.watcher = None


def port_map(containers):
    """Map ports on the machine's localhost to ports published on the engine."""
    result = {}
    for container in containers:
        try:
            requested = json.loads(container["Labels"].get(PORTS_LABEL, "{}"))
        except ValueError:
            requested = {}
        for port in container.get("Ports") or []:
            public = port.get("PublicPort")
            if not public or port.get("Type") != "tcp":
                continue
            result[public] = public
            for wanted in requested.get(f"{port['PrivatePort']}/tcp", []):
                result[int(wanted)] = public
    return result


# --- plumbing --------------------------------------------------------------

def read_line(sock, limit=65536):
    data = b""
    while not data.endswith(b"\n") and len(data) < limit:
        chunk = sock.recv(1)
        if not chunk:
            return b""
        data += chunk
    return data


def relay(a, b):
    """Copy both ways, passing on half-closes. Ends when b (the server) is done."""
    def copy(src, dst):
        try:
            while chunk := src.recv(65536):
                dst.sendall(chunk)
        except OSError:
            pass
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    threading.Thread(target=copy, args=(a, b), daemon=True).start()
    copy(b, a)


def respond(sock, status, payload):
    data = json.dumps(payload).encode()
    reason = http.client.responses.get(status, "")
    sock.sendall(f"HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\n"
                 f"Content-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode() + data)


def read_head(sock):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = sock.recv(65536)
        if not chunk:
            return None, None, None, b""
        data += chunk
        if len(data) > 1024 * 1024:
            raise Denied("request header too large", 431)
    head, rest = data.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    method, target, _ = lines[0].split(" ", 2)
    headers = []
    for line in lines[1:]:
        name, _, value = line.partition(":")
        headers.append((name.strip().lower(), value.strip()))
    return method, target, headers, rest


def read_body(sock, headers, rest):
    names = dict(headers)
    reader = sock.makefile("rb")

    def take(count):
        nonlocal rest
        data, rest = rest[:count], rest[count:]
        return data + (reader.read(count - len(data)) if len(data) < count else b"")

    if "chunked" in names.get("transfer-encoding", "").lower():
        body = b""
        while True:
            line = b""
            while not line.endswith(b"\r\n"):
                char = take(1)
                if not char or len(line) > 100:
                    raise Denied("invalid chunk", 400)
                line += char
            size = int(line.split(b";")[0], 16)
            if size < 0 or len(body) + size > MAX_BODY:
                raise Denied("request body too large", 413)
            body += take(size)
            take(2)
            if size == 0:
                return body
    size = int(names.get("content-length") or 0)
    if not 0 <= size <= MAX_BODY:
        raise Denied("request body too large", 413)
    return take(size)


UPGRADES = re.compile(r"^/(session|grpc|containers/[^/]+/attach|exec/[^/]+/start)$")


def handle_docker(sock, machine):
    policy = Policy(machine.name)
    method, target, headers, rest = read_head(sock)
    if method is None:
        return
    raw_path, _, query = target.partition("?")
    match = re.match(r"^(/v[\d.]+)?(/.*)$", raw_path)
    if not match:
        raise Denied("invalid path", 400)
    version, path = match.group(1) or "", match.group(2)

    query, rewrite, canned = policy.route(method, path, query)
    if canned is not None:
        respond(sock, 200, canned)
        return
    if re.fullmatch(r"/containers/[^/]+/exec", path):
        rewrite = exec_create

    upgrade = "upgrade" in dict(headers)
    if upgrade and not UPGRADES.match(path):
        raise Denied("connection upgrade is not allowed here", 400)
    original = headers
    drop = {"content-length", "transfer-encoding"} if rewrite else set()
    if not upgrade:
        # One request per connection: nothing can follow an approved request.
        drop.add("connection")
    headers = [(k, v) for k, v in headers if k not in drop]
    if not upgrade:
        headers.append(("connection", "close"))
    if rewrite:
        try:
            body = json.loads(read_body(sock, original, rest) or b"{}")
        except ValueError as error:
            raise Denied("invalid JSON", 400) from error
        rest = json.dumps(rewrite(body)).encode()
        headers.append(("content-length", str(len(rest))))

    target = version + path + (f"?{query}" if query else "")
    head = f"{method} {target} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in headers)
    with engine_socket() as engine:
        engine.sendall(head.encode("latin-1") + b"\r\n" + rest)
        if re.fullmatch(r"/containers/[^/]+/(start|restart)", path) and method == "POST":
            reply = b""
            while chunk := engine.recv(65536):
                reply += chunk
            machine.ports.refresh()
            sock.sendall(reply)
            return
        relay(sock, engine)


def handle_ports(sock, machine):
    command = read_line(sock).split()
    if command == [b"WATCH"]:
        machine.ports.watch(sock)
        return True  # the connection now belongs to Ports
    if len(command) == 2 and command[0] == b"CONNECT" and command[1].isdigit():
        public = machine.ports.map.get(int(command[1]))
        if public:
            with socket.create_connection(("127.0.0.1", public), timeout=10) as target:
                target.settimeout(None)
                relay(sock, target)
    return False


class Machine:
    def __init__(self, name):
        self.name = name
        self.run_dir = os.path.join(MACHINES, name, RUN_DIR)
        self.ports = Ports(name)
        self.listeners = {}

    def ensure_listening(self):
        """(Re)create sockets; a restarted machine has a new mount without them."""
        for file, handler in (("docker.sock", handle_docker), ("ports.sock", handle_ports)):
            path = os.path.join(self.run_dir, file)
            try:
                current = os.stat(path).st_ino
            except OSError:
                current = None
            if file in self.listeners:
                listener, inode = self.listeners[file]
                if inode == current:
                    continue
                listener.close()
            if current is not None:
                os.unlink(path)
            listener = socket.socket(socket.AF_UNIX)
            listener.bind(path)
            os.chmod(path, 0o666)
            listener.listen(128)
            self.listeners[file] = (listener, os.stat(path).st_ino)
            threading.Thread(target=self._accept, args=(listener, handler), daemon=True).start()
            log(self.name, "serving", file)

    def _accept(self, listener, handler):
        while True:
            try:
                conn, _ = listener.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(conn, handler), daemon=True).start()

    def _serve(self, conn, handler):
        keep = False
        try:
            keep = handler(conn, self)
        except Denied as error:
            log(self.name, error.status, error)
            try:
                respond(conn, error.status, {"message": f"ci-runner: {error}"})
            except OSError:
                pass
        except Exception as error:  # a broken request must not stop the gateway
            log(self.name, "error:", repr(error))
            try:
                respond(conn, 502, {"message": "ci-runner: gateway error"})
            except OSError:
                pass
        finally:
            if not keep:
                conn.close()

    def close(self):
        for listener, _ in self.listeners.values():
            listener.close()


def follow_events(machines):
    """Update forwarded ports when containers stop or restart on their own."""
    query = urlencode({"filters": json.dumps(
        {"label": [LABEL], "type": ["container"], "event": ["start", "die"]})})
    while True:
        try:
            conn = EngineConnection(timeout=None)
            conn.request("GET", f"/events?{query}")
            response = conn.getresponse()
            while line := response.readline():
                name = json.loads(line)["Actor"]["Attributes"].get(LABEL)
                if machine := machines.get(name):
                    machine.ports.refresh()
        except (OSError, ValueError, http.client.HTTPException) as error:
            log("events:", error)
        time.sleep(1)


def main():
    machines = {}
    threading.Thread(target=follow_events, args=(machines,), daemon=True).start()
    log("gateway started")
    while True:
        present = {
            name for name in os.listdir(MACHINES)
            if name.startswith(PREFIX) and name != BASE
            and os.path.isdir(os.path.join(MACHINES, name, RUN_DIR))}
        for name in present:
            machine = machines.setdefault(name, Machine(name))
            try:
                machine.ensure_listening()
            except OSError as error:
                log(name, "cannot serve:", error)
        for name in set(machines) - present:
            machines.pop(name).close()
            log(name, "stopped")
        time.sleep(1)


if __name__ == "__main__":
    main()
