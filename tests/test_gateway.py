"""Unit tests of the gateway's policy. Run: python3 -m unittest discover tests"""
import importlib.util
import json
import os
import socket
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import parse_qs

spec = importlib.util.spec_from_file_location(
    "gateway", Path(__file__).parent.parent / "gateway" / "gateway.py")
gateway = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gateway)

ME = "ci-runner-a"
MINE = {gateway.LABEL: ME}
OBJECTS = {
    "/containers/mine/json": {"Config": {"Labels": MINE}},
    "/containers/dev/json": {"Config": {"Labels": {"com.docker.compose.project": "app"}}},
    "/containers/other/json": {"Config": {"Labels": {gateway.LABEL: "ci-runner-b"}}},
    "/volumes/mine": {"Labels": MINE},
    "/volumes/app_pgdata": {"Labels": None},
    "/networks/mine": {"Labels": MINE},
    "/networks/app_default": {"Labels": {}},
    "/exec/aa/json": {"ContainerID": "mine"},
    "/exec/bb/json": {"ContainerID": "dev"},
}


class PolicyTest(unittest.TestCase):
    def setUp(self):
        self.created = []

        def api(method, path, body=None):
            if method == "POST":
                self.created.append((path, body))
                return 201, b"{}"
            if path in OBJECTS:
                return 200, json.dumps(OBJECTS[path]).encode()
            return 404, b"{}"

        self.policy = gateway.Policy(ME, api)

    def denied(self, call, *args, status=None):
        with self.assertRaises(gateway.Denied) as caught:
            call(*args)
        if status:
            self.assertEqual(caught.exception.status, status)

    def create(self, host=None, **body):
        return self.policy.create_container({"Image": "alpine", "HostConfig": host or {}, **body})

    def test_lists_and_prunes_are_limited_to_own_objects(self):
        for method, path in (("GET", "/containers/json"), ("POST", "/containers/prune"),
                             ("GET", "/volumes"), ("POST", "/volumes/prune"),
                             ("GET", "/networks"), ("POST", "/networks/prune"), ("GET", "/events")):
            query, _, _ = self.policy.route(method, path, 'filters={"label":{"x=1":true}}')
            labels = json.loads(parse_qs(query)["filters"][0])["label"]
            self.assertEqual(labels, ["x=1", f"{gateway.LABEL}={ME}"], path)

    def test_foreign_objects_look_missing(self):
        for method, path in (("DELETE", "/containers/dev"), ("DELETE", "/containers/other"),
                             ("POST", "/containers/dev/stop"), ("POST", "/containers/dev/exec"),
                             ("GET", "/containers/dev/json"), ("DELETE", "/volumes/app_pgdata"),
                             ("DELETE", "/networks/app_default"), ("POST", "/exec/bb/start")):
            self.denied(self.policy.route, method, path, "", status=404)
        self.denied(self.policy.route, "POST", "/commit", "container=dev", status=404)

    def test_own_objects_are_usable(self):
        for method, path in (("DELETE", "/containers/mine"), ("POST", "/containers/mine/start"),
                             ("DELETE", "/volumes/mine"), ("DELETE", "/networks/mine"),
                             ("POST", "/exec/aa/start"), ("GET", "/networks/bridge")):
            self.policy.route(method, path, "")

    def test_images_and_cache_are_never_deleted(self):
        for method, path in (("DELETE", "/images/app:dev"), ("POST", "/images/prune"),
                             ("POST", "/build/prune")):
            self.assertIsNotNone(self.policy.route(method, path, "")[2], path)

    def test_unknown_endpoints_are_denied(self):
        for method, path in (("POST", "/swarm/init"), ("GET", "/secrets"), ("POST", "/plugins/pull"),
                             ("GET", "/containers/../volumes"), ("DELETE", "/networks/bridge")):
            self.denied(self.policy.route, method, path, "")

    def test_foreign_volume_cannot_be_mounted(self):
        self.denied(self.create, {"Binds": ["app_pgdata:/data"]}, status=409)
        self.denied(self.create, {"Mounts": [{"Type": "volume", "Source": "app_pgdata"}]}, status=409)
        self.denied(self.policy.create_volume, {"Name": "app_pgdata"}, status=409)

    def test_new_named_volume_is_labelled(self):
        self.create({"Binds": ["fresh:/data:ro"]})
        self.assertEqual(self.created, [("/volumes/create", {"Name": "fresh", "Labels": MINE})])

    def test_foreign_network_and_namespaces_are_denied(self):
        for host in ({"NetworkMode": "app_default"}, {"NetworkMode": "container:dev"},
                     {"NetworkMode": "host"}, {"PidMode": "host"}, {"PidMode": "container:dev"},
                     {"VolumesFrom": ["dev:ro"]}, {"Links": ["dev:db"]}):
            self.denied(self.create, host)
        self.denied(lambda: self.create(NetworkingConfig={"EndpointsConfig": {"app_default": {}}}))
        self.create({"NetworkMode": "mine"})

    def test_dangerous_options_are_denied(self):
        for host in ({"Privileged": True}, {"CapAdd": ["SYS_ADMIN"]}, {"CapAdd": ["cap_sys_admin"]},
                     {"Devices": [{"PathOnHost": "/dev/vda"}]}, {"privileged": True},
                     {"SecurityOpt": ["systempaths=unconfined"]},
                     {"Mounts": [{"Type": "volume", "Source": "x", "VolumeOptions": {
                         "DriverConfig": {"Options": {"device": "/Users", "o": "bind"}}}}]}):
            self.denied(self.create, host)
        self.denied(self.policy.create_volume, {"Name": "x", "DriverOpts": {"device": "/Users"}})
        self.denied(gateway.exec_create, {"Privileged": True})

    def test_buildkit_may_be_privileged(self):
        self.policy.create_container({"Image": "moby/buildkit:buildx-stable-1",
                                      "HostConfig": {"Privileged": True}})
        self.denied(self.policy.create_container,
                    {"Image": "evil/moby/buildkit", "HostConfig": {"Privileged": True}})

    def test_ports_are_remapped(self):
        body = self.create({"PortBindings": {"5432/tcp": [{"HostIp": "", "HostPort": "5432"}],
                                             "80/tcp": [{"HostPort": ""}]}},
                           Labels={gateway.LABEL: "forged", "keep": "1"})
        self.assertEqual(body["HostConfig"]["PortBindings"]["5432/tcp"],
                         [{"HostIp": "127.0.0.1", "HostPort": ""}])
        self.assertEqual(body["Labels"][gateway.LABEL], ME)
        self.assertEqual(body["Labels"]["keep"], "1")
        ports = gateway.port_map([{"Labels": body["Labels"], "Ports": [
            {"PrivatePort": 5432, "PublicPort": 32001, "Type": "tcp"},
            {"PrivatePort": 80, "PublicPort": 32002, "Type": "tcp"}, {"PrivatePort": 9, "Type": "tcp"}]}])
        self.assertEqual(ports, {32001: 32001, 5432: 32001, 32002: 32002})

    def test_bind_mounts_stay_in_the_machine(self):
        with tempfile.TemporaryDirectory() as root:
            root = os.path.realpath(root)
            os.makedirs(f"{root}/work")
            os.symlink("/Users", f"{root}/work/users")
            os.symlink("../../../../etc", f"{root}/work/up")
            self.policy.root = root
            own = f"/mnt/machines/{ME}"
            for source, expected in (("/work", "/work"), ("/Users/me", "/Users/me"),
                                     ("/work/users/me", "/Users/me"), ("/work/up/passwd", "/etc/passwd"),
                                     ("/../../x", "/x"), (f"{own}/work", "/work"),
                                     ("/var/run/docker.sock", "/opt/ci-runner/run/docker.sock")):
                self.assertEqual(self.policy.bind_source(source), own + expected, source)
            self.denied(self.policy.bind_source, "/proc/1/root")


class WireTest(unittest.TestCase):
    """Whole requests through the gateway to a fake engine that records them."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.addCleanup(setattr, gateway, "ENGINE", gateway.ENGINE)
        gateway.ENGINE = f"{folder.name}/engine.sock"
        self.requests = []
        self.server = socket.socket(socket.AF_UNIX)
        self.server.bind(gateway.ENGINE)
        self.server.listen()
        self.addCleanup(self.server.close)
        threading.Thread(target=self.engine, daemon=True).start()

    def engine(self):
        while True:
            try:
                conn, _ = self.server.accept()
            except OSError:
                return
            with conn:
                method, target, headers, rest = gateway.read_head(conn)
                body = gateway.read_body(conn, headers, rest)
                self.requests.append((method, target, dict(headers), body))
                conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")

    def send(self, raw):
        client, server = socket.socketpair()
        with client, server:
            client.settimeout(5)
            client.sendall(raw)
            gateway.handle_docker(server, SimpleNamespace(name=ME))
            server.close()
            return client.recv(65536)

    def test_system_prune_reaches_the_engine_only_with_the_label(self):
        for kind in ("containers", "volumes", "networks"):
            self.send(f"POST /v1.52/{kind}/prune?filters=%7B%22all%22%3A%7B%22true%22%3Atrue%7D%7D "
                      "HTTP/1.1\r\nHost: d\r\nContent-Length: 0\r\n\r\n".encode())
        for path in ("images/prune", "build/prune"):
            self.assertIn(b"200 OK", self.send(
                f"POST /v1.52/{path} HTTP/1.1\r\nHost: d\r\n\r\n".encode()))
        self.assertEqual(len(self.requests), 3)
        for _, target, _, _ in self.requests:
            filters = json.loads(parse_qs(target.partition("?")[2])["filters"][0])
            self.assertEqual(filters["label"], [f"{gateway.LABEL}={ME}"], target)

    def test_a_second_request_cannot_be_smuggled(self):
        first = b"GET /_ping HTTP/1.1\r\nHost: d\r\nConnection: keep-alive\r\n\r\n"
        self.send(first + b"DELETE /volumes/app_pgdata HTTP/1.1\r\nHost: d\r\n\r\n")
        self.assertEqual([r[:2] for r in self.requests], [("GET", "/_ping")])
        self.assertEqual(self.requests[0][2]["connection"], "close")
        with self.assertRaises(gateway.Denied):
            self.send(b"GET /_ping HTTP/1.1\r\nHost: d\r\nUpgrade: tcp\r\n\r\n")

    def test_chunked_bodies_are_rewritten(self):
        body = b'{"Name":"n"}'
        self.send(b"POST /networks/create HTTP/1.1\r\nHost: d\r\nTransfer-Encoding: chunked\r\n\r\n"
                  + b"%x\r\n%s\r\n0\r\n\r\n" % (len(body), body))
        self.assertEqual(json.loads(self.requests[0][3]), {"Name": "n", "Labels": MINE})


if __name__ == "__main__":
    unittest.main()
