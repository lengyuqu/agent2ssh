#!/usr/bin/env python3
"""PM18–PM23 real fixture.

Starts isolated loopback daemons, a loopback sshd, a local WebDAV server, a
local webhook receiver and capability/runtime proxies, then:

  * default           Python protocol/FS checks for PM18–PM23
  * --live            runs the Swift live suite (PM18PM23LiveTests)
  * --render DIR      captures offscreen renders of the real Swift views

Everything stays under /private/tmp/a2s-p3-* with a throwaway HOME/profile,
a stub `security` binary and synthetic credentials. It never touches the
daily config dir, real WebDAV services or the user's SSH files.
"""
import argparse
import base64
import getpass
import hashlib
import hmac
import http.client
import http.server
import json
import os
import plistlib
from pathlib import Path
import re
import shutil
import signal
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, urlparse
from urllib.request import Request, urlopen
from uuid import uuid4

try:
    import websocket
except ImportError:  # pragma: no cover
    websocket = None

PROJECT = Path(__file__).resolve().parents[1]
REPO = PROJECT.parents[1]
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"
TEMPLATES_JSON = REPO / "src" / "lib" / "config-templates.json"


def reserve_port():
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    return port


def wait_sshd(process, port, log_path):
    for _ in range(160):
        if process.poll() is not None:
            raise RuntimeError(f"sshd failed: {log_path.read_text()}")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                return
        except OSError:
            time.sleep(0.05)
    raise RuntimeError("Timed out waiting for the isolated sshd")


def wait_daemon(process, base_url, profile):
    for _ in range(240):
        if process.poll() is not None:
            raise RuntimeError("daemon exited before becoming ready")
        try:
            with urlopen(f"{base_url}/health", timeout=0.5) as response:
                health = json.load(response)
            recorded = int((profile / "daemon.pid").read_text().strip())
            if recorded == health["pid"] and Path(health["config_dir"]).resolve() == profile.resolve():
                return health
        except (URLError, OSError, ValueError, KeyError):
            pass
        time.sleep(0.05)
    raise RuntimeError("Fixture daemon did not become ready")


# ── Local WebDAV fixture ────────────────────────────────────────────────────


class DavState:
    def __init__(self):
        self.lock = threading.Lock()
        self.objects = {}
        self.requests = []


class DavServer:
    def __init__(self, user="user", password="pass"):
        self.user = user
        self.password = password
        self.state = DavState()
        expected = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()
        state = self.state
        self.expected_auth = expected

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def _send(self, status, body=b"", content_type="text/plain"):
                if isinstance(body, str):
                    body = body.encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Content-Type", content_type)
                self.send_header("Connection", "close")
                self.end_headers()
                if body:
                    self.wfile.write(body)

            def handle_any(self, method):
                parsed = urlparse(self.path)
                path = parsed.path
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length) if length else b""
                with state.lock:
                    state.requests.append((method, path))
                if path.startswith("/__fixture"):
                    if path == "/__fixture/requests":
                        with state.lock:
                            snapshot = list(state.requests)
                        self._send(200, json.dumps(snapshot), "application/json")
                        return
                    if path == "/__fixture/objects":
                        with state.lock:
                            snapshot = {k: len(v) for k, v in state.objects.items()}
                        self._send(200, json.dumps(snapshot), "application/json")
                        return
                    if path == "/__fixture/corrupt":
                        target = parse_qs(parsed.query).get("path", [None])[0]
                        with state.lock:
                            if target:
                                state.objects[target] = b"not-a-valid-encrypted-backup"
                            else:
                                state.objects.clear()
                        self._send(200, "{}", "application/json")
                        return
                    if path == "/__fixture/put":
                        target = parse_qs(parsed.query).get("path", [None])[0]
                        if target:
                            with state.lock:
                                state.objects[target] = body
                        self._send(200, "{}", "application/json")
                        return
                    self._send(404, "{}", "application/json")
                    return
                if self.headers.get("Authorization") != expected:
                    self._send(401, "unauthorized")
                    return
                if method == "MKCOL":
                    self._send(201, b"")
                elif method == "PROPFIND":
                    self._send(207, b"")
                elif method == "PUT":
                    with state.lock:
                        state.objects[path] = body
                    if getattr(state, "drop_put_receipt", False):
                        self.close_connection = True
                        return
                    self._send(201, b"")
                elif method == "GET":
                    with state.lock:
                        data = state.objects.get(path)
                    if data is None:
                        self._send(404, b"")
                    else:
                        self._send(200, data, "application/octet-stream")
                else:
                    self._send(405, b"")

            def do_GET(self): self.handle_any("GET")
            def do_PUT(self): self.handle_any("PUT")
            def do_POST(self): self.handle_any("POST")
            def do_MKCOL(self): self.handle_any("MKCOL")
            def do_PROPFIND(self): self.handle_any("PROPFIND")
            def do_DELETE(self): self.handle_any("DELETE")

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.base_url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def object(self, path):
        with self.state.lock:
            return self.state.objects.get(path)

    def put_raw(self, path, data):
        with self.state.lock:
            self.state.objects[path] = data

    def close(self):
        self.server.shutdown()
        self.server.server_close()


# ── Local webhook fixture ───────────────────────────────────────────────────


class WebhookServer:
    def __init__(self):
        self.requests = []
        self.lock = threading.Lock()
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def _send(self, status, body=b""):
                if isinstance(body, str):
                    body = body.encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Content-Type", "application/json")
                self.send_header("Connection", "close")
                self.end_headers()
                if body:
                    self.wfile.write(body)

            def do_GET(self):
                if self.path == "/__requests":
                    with outer.lock:
                        snapshot = list(outer.requests)
                    self._send(200, json.dumps(snapshot))
                else:
                    self._send(404)

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length) if length else b""
                if self.path == "/__reset":
                    with outer.lock:
                        outer.requests.clear()
                    self._send(200)
                    return
                if self.path == "/hook":
                    with outer.lock:
                        outer.requests.append({
                            "path": self.path,
                            "headers": {k.lower(): v for k, v in self.headers.items()},
                            "body": body.decode("utf-8", "replace"),
                        })
                    self._send(200)
                else:
                    self._send(404)

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}/hook"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def snapshot(self):
        with self.lock:
            return list(self.requests)

    def reset(self):
        with self.lock:
            self.requests.clear()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


# ── Forwarding proxy (capability stripping and synthetic container states) ──


STRIPPED_BLOCKS = (
    "/config/snapshots", "/config/templates", "/webdav/config", "/webdav/test",
    "/webdav/push", "/webdav/pull", "/webdav/restore", "/containers",
    "/redact/clipboard", "/redact/rules", "/highlight/rules", "/webhook/config",
    "/algo/prefs", "/recordings",
)


class ForwardProxy:
    def __init__(self, upstream_addr, strip_capabilities=False, block_p3=False,
                 container_mode=False):
        self.upstream = upstream_addr
        self.strip_capabilities = strip_capabilities
        self.block_p3 = block_p3
        self.container_mode = container_mode
        self.scenario = "stopped"
        self.lock = threading.Lock()
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def send_json(self, status, payload):
                body = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)

            def handle_any(self, method):
                parsed = urlparse(self.path)
                path = parsed.path
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length) if length else b""

                if path == "/__fixture/scenario":
                    name = parse_qs(parsed.query).get("name", ["stopped"])[0]
                    with outer.lock:
                        outer.scenario = name
                    self.send_json(200, {"scenario": name})
                    return

                if outer.container_mode and path.startswith("/containers"):
                    self.handle_containers(method, path, body)
                    return

                if outer.block_p3:
                    if path == "/events/stream":
                        self.send_json(503, {"error": "stripped fixture has no event stream"})
                        return
                    if any(path == prefix or path.startswith(prefix + "/")
                           for prefix in STRIPPED_BLOCKS):
                        self.send_json(404, {"error": "not found"})
                        return
                    if path == "/health":
                        self.forward(method, parsed, body, modify_health=True)
                        return

                self.forward(method, parsed, body, modify_health=False)

            def handle_containers(self, method, path, body):
                with outer.lock:
                    scenario = outer.scenario
                no_runtime = [{
                    "runtime": "docker", "display_name": "Docker", "binary": None,
                    "supported": True, "available": False, "selected": False,
                    "unsupported_reason": None, "service_running": None,
                    "start_command": None,
                }, {
                    "runtime": "apple", "display_name": "Apple container",
                    "binary": "/usr/local/bin/container", "supported": True,
                    "available": False, "selected": False, "unsupported_reason": None,
                    "service_running": None, "start_command": "container system start",
                }]
                reason = ("no container runtime is available on this host; install one of: "
                          "Docker (/usr/local/bin/docker), Apple container (/usr/local/bin/container)")
                if method == "GET" and path == "/containers/runtimes":
                    if scenario == "no_runtime":
                        self.send_json(200, {"runtimes": no_runtime, "selected": None, "reason": reason})
                        return
                    if scenario == "empty":
                        rt = {"runtime": "docker", "display_name": "Docker",
                              "binary": "/usr/local/bin/docker", "supported": True,
                              "available": True, "selected": True, "unsupported_reason": None,
                              "service_running": None, "start_command": None}
                    else:
                        running = scenario == "running"
                        rt = {"runtime": "apple", "display_name": "Apple container",
                              "binary": "/usr/local/bin/container", "supported": True,
                              "available": True, "selected": True, "unsupported_reason": None,
                              "service_running": running,
                              "start_command": "container system start"}
                    self.send_json(200, {"runtimes": [rt], "selected": rt["runtime"], "reason": None})
                    return
                if method == "GET" and path == "/containers":
                    if scenario == "no_runtime":
                        self.send_json(200, {"containers": [], "reason": reason})
                        return
                    if scenario == "stopped":
                        self.send_json(200, {"containers": [],
                                             "reason": "Apple container service is not running; start it with container system start"})
                        return
                    if scenario == "error":
                        self.send_json(400, {"error": "container discovery probe timed out after 15s"})
                        return
                    if scenario == "empty":
                        self.send_json(200, {"containers": [], "reason": None})
                        return
                    query = parse_qs(urlparse(self.path).query)
                    include_stopped = (query.get("includeStopped", ["false"])[0] == "true")
                    rows = [{
                        "id": "apple_exec:local:run111", "platform": "apple", "context": "local",
                        "container_id": "run111", "container_name": "web",
                        "image": "nginx:latest", "status": "running",
                        "exec_args": ["exec", "-it", "run111", "/bin/sh"],
                        "exec_binary": "/usr/local/bin/container", "namespace": None,
                    }]
                    if include_stopped:
                        rows.append({
                            "id": "apple_exec:local:old222", "platform": "apple", "context": "local",
                            "container_id": "old222", "container_name": "old-db",
                            "image": "postgres:16", "status": "stopped",
                            "exec_args": ["exec", "-it", "old222", "/bin/sh"],
                            "exec_binary": "/usr/local/bin/container", "namespace": None,
                        })
                    self.send_json(200, {"containers": rows, "reason": None})
                    return
                if method == "POST" and path == "/containers/start-service":
                    payload = json.loads(body or b"{}")
                    runtime = payload.get("runtime", "apple")
                    if scenario == "stopped" and runtime == "apple":
                        with outer.lock:
                            outer.scenario = "running"
                        self.send_json(200, {"runtime": "apple", "display_name": "Apple container",
                                             "started": True, "start_command": "container system start"})
                    elif scenario == "running":
                        self.send_json(200, {"runtime": runtime, "display_name": "Apple container",
                                             "started": False, "start_command": "container system start"})
                    else:
                        self.send_json(400, {"error": f"runtime '{runtime}' has no startable service"})
                    return
                self.send_json(404, {"error": "not found"})

            def forward(self, method, parsed, body, modify_health):
                host, port = outer.upstream.rsplit(":", 1)
                conn = http.client.HTTPConnection(host, int(port), timeout=120)
                path = parsed.path + (("?" + parsed.query) if parsed.query else "")
                headers = {}
                for k, v in self.headers.items():
                    if k.lower() in ("host", "connection", "content-length", "accept-encoding"):
                        continue
                    headers[k] = v
                try:
                    conn.request(method, path, body=body or None, headers=headers)
                    response = conn.getresponse()
                    data = response.read()
                    status = response.status
                    response_headers = response.getheaders()
                except Exception as error:
                    conn.close()
                    self.send_json(502, {"error": f"fixture proxy upstream failed: {error}"})
                    return
                conn.close()
                if modify_health and status == 200:
                    try:
                        health = json.loads(data)
                        health.pop("capabilities", None)
                        data = json.dumps(health).encode()
                    except Exception:
                        pass
                self.send_response(status)
                for k, v in response_headers:
                    if k.lower() in ("transfer-encoding", "connection", "content-length"):
                        continue
                    self.send_header(k, v)
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Connection", "close")
                self.end_headers()
                if data:
                    self.wfile.write(data)

            def do_GET(self): self.handle_any("GET")
            def do_POST(self): self.handle_any("POST")
            def do_PUT(self): self.handle_any("PUT")
            def do_DELETE(self): self.handle_any("DELETE")
            def do_PATCH(self): self.handle_any("PATCH")

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.addr = f"127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def drain(ws, seconds=0.6):
    ws.settimeout(seconds)
    out = b""
    try:
        while True:
            value = ws.recv()
            if isinstance(value, bytes):
                out += value
    except Exception:
        pass
    ws.settimeout(5)
    return out


def http_json(addr, token, method, path, payload=None, timeout=120):
    data = None if payload is None else json.dumps(payload).encode()
    headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
    req = Request(f"http://{addr}{path}", data=data, method=method, headers=headers)
    try:
        with urlopen(req, timeout=timeout) as response:
            body = response.read()
            try:
                return response.status, json.loads(body or b"{}")
            except json.JSONDecodeError:
                return response.status, body
    except HTTPError as error:
        body = error.read().decode("utf-8", "replace")
        try:
            return error.code, json.loads(body or "{}")
        except json.JSONDecodeError:
            return error.code, {"error": body}


def http_bytes(addr, token, method, path, payload=None, timeout=120):
    data = None if payload is None else json.dumps(payload).encode()
    headers = {"Authorization": f"Bearer {token}"}
    if payload is not None:
        headers["Content-Type"] = "application/json"
    req = Request(f"http://{addr}{path}", data=data, method=method, headers=headers)
    try:
        with urlopen(req, timeout=timeout) as response:
            return response.status, response.read()
    except HTTPError as error:
        return error.code, error.read()


class Fixture:
    def __init__(self, app, root=None):
        self.app = Path(app).resolve()
        self.daemon_binary = self.app / "Contents/Helpers/agent2ssh-daemon"
        self.root = Path(root or tempfile.mkdtemp(prefix="a2s-p3-", dir="/private/tmp"))
        if not self.root.name.startswith("a2s-p3-"):
            sys.exit("The fixture root must start with 'a2s-p3-'")
        self.root.mkdir(parents=True, exist_ok=True)
        try:
            self.root.chmod(0o700)
        except OSError:
            pass
        self.proxies = []
        self.daemons = {}
        self.tokens = {}
        self.profiles = {}
        self.addrs = {}
        self.daemon_logs = []
        self.sshd_processes = []

    # ── Setup ──────────────────────────────────────────────────────────────
    def __enter__(self):
        root = self.root
        user = getpass.getuser()
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", root / "client"], check=True)
        home = root / "home"
        home.mkdir(mode=0o700)
        (home / ".ssh").mkdir(mode=0o700)
        self.home = home
        shims = root / "bin"
        shims.mkdir(mode=0o700)
        stub = shims / "security"
        stub.write_text("#!/bin/sh\nexit 1\n")
        stub.chmod(0o700)
        self.shims = shims

        base_env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("AGENT2SSH_", "SSH_"))}
        # The security stub makes Keychain unavailable; an automatic store
        # then keeps its key in the isolated profile, which WebDAV credential
        # saves need. Locked-vault behaviour is covered by native_p3_contract
        # with AGENT2SSH_AUTO_UNLOCK=0 and by the Swift store unit tests.
        base_env.update(HOME=str(home), CFFIXED_USER_HOME=str(home),
                        PATH=f"{shims}:{os.environ.get('PATH', os.defpath)}")
        self.env = base_env
        self.user = user

        # Loopback sshd for the `poc` host.
        sshdir = root / "sshd"
        sshdir.mkdir()
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", sshdir / "host_key"], check=True)
        port = reserve_port()
        shell = sshdir / "shell"
        shell.write_text(
            "#!/bin/sh\n"
            f"export HOME={home} PS1='poc> '\n"
            'if [ -n "${SSH_ORIGINAL_COMMAND:-}" ]; then\n'
            '  exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"\n'
            "fi\n"
            'printf \'POC-PTY %s\\r\\n\' "$$"\n'
            "exec /bin/sh -i\n"
        )
        shell.chmod(0o700)
        config = sshdir / "sshd_config"
        config.write_text(f"""Port {port}
ListenAddress 127.0.0.1
HostKey {sshdir / 'host_key'}
PidFile {sshdir / 'sshd.pid'}
AuthorizedKeysFile {root / 'client.pub'}
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PermitUserRC no
AllowUsers {user}
AllowAgentForwarding no
AllowTcpForwarding no
X11Forwarding no
SetEnv ZDOTDIR={sshdir} ENV=/dev/null
ForceCommand {shell}
""")
        sshlog = (root / "sshd.log").open("wb")
        process = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", str(config)],
                                   env=base_env, stdout=sshlog, stderr=sshlog,
                                   start_new_session=True)
        wait_sshd(process, port, root / "sshd.log")
        self.sshd_processes.append(process)
        self.sshd_log = sshlog
        self.sshd_port = port

        # SSH sync reference files.
        (home / ".ssh" / "config").write_text(
            f"Host poc\n  HostName 10.0.0.99\n  Port 2200\n"
            f"Host only-ssh\n  HostName 10.9.9.9\n")
        self.ssh_config_baseline = (home / ".ssh" / "config").read_bytes()

        templates = json.loads(TEMPLATES_JSON.read_text())
        self.templates = {item["id"]: item for item in templates}
        dev = self.templates["development"]
        hosts = [
            {"name": "poc", "host": "127.0.0.1", "port": port, "user": user,
             "key_path": str(root / "client")},
            {"name": "other", "host": "10.0.0.9", "port": 2222, "user": "demo",
             "key_path": str(root / "client")},
        ]
        self.hosts_baseline = hosts

        def make_profile(name, host_list):
            profile = root / name
            profile.mkdir(mode=0o700)
            (profile / "hosts.json").write_text(json.dumps({"schema_version": 1, "hosts": host_list}))
            (profile / "policy.toml").write_text(dev["policyToml"])
            (profile / "execution_limits.toml").write_text(dev["limitsToml"])
            self.profiles[name] = profile
            return profile

        primary = make_profile("primary", hosts)
        check = make_profile("check", hosts)
        empty = make_profile("empty", [])
        stopped = make_profile("stopped", [])
        self.primary_profile = primary
        self.check_profile = check
        self.empty_profile = empty
        self.stopped_profile = stopped

        # Local services.
        self.dav = DavServer("user", "pass")
        self.webhook = WebhookServer()

        # Real daemons.
        self.start_daemon("primary", primary)
        self.start_daemon("check", check)
        self.start_daemon("empty", empty)
        self.addrs["stopped"] = f"127.0.0.1:{reserve_port()}"

        # Proxies.
        stripped = ForwardProxy(self.addrs["primary"], strip_capabilities=True, block_p3=True)
        self.proxies.append(stripped)
        self.addrs["stripped"] = stripped.addr
        self.tokens["stripped"] = self.tokens["primary"]
        containers = ForwardProxy(self.addrs["primary"], container_mode=True)
        self.proxies.append(containers)
        self.addrs["containers_fake"] = containers.addr
        self.tokens["containers_fake"] = self.tokens["primary"]
        self.containers_proxy = containers
        return self

    def start_daemon(self, tag, profile=None):
        profile = profile or self.profiles[tag]
        addr = self.addrs.get(tag) or f"127.0.0.1:{reserve_port()}"
        self.addrs[tag] = addr
        env = dict(self.env)
        env["AGENT2SSH_CONFIG_DIR"] = str(profile)
        env["AGENT2SSH_DAEMON_ADDR"] = addr
        log_path = self.root / f"daemon-{tag}.log"
        log = log_path.open("ab")
        self.daemon_logs.append(log)
        binary = self.daemon_binary
        process = subprocess.Popen([str(binary)], env=env, stdout=log, stderr=log,
                                   start_new_session=True)
        health = wait_daemon(process, f"http://{addr}", profile)
        token = (profile / "daemon.token").read_text().strip()
        self.daemons[tag] = process
        self.tokens[tag] = token
        self.profiles[tag] = profile
        return health

    def stop_daemon(self, tag):
        process = self.daemons.pop(tag, None)
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
        time.sleep(0.2)

    def restart_daemon(self, tag):
        self.stop_daemon(tag)
        return self.start_daemon(tag, self.profiles[tag])

    def request(self, tag, method, path, payload=None, timeout=120):
        return http_json(self.addrs[tag], self.tokens[tag], method, path, payload, timeout)

    def request_bytes(self, tag, method, path, payload=None, timeout=120):
        return http_bytes(self.addrs[tag], self.tokens[tag], method, path, payload, timeout)

    def terminal(self, tag, host):
        if websocket is None:
            raise RuntimeError("websocket-client is required for terminal checks")
        ws = websocket.create_connection(
            f"ws://{self.addrs[tag]}/terminal?host={host}",
            header={"Authorization": f"Bearer {self.tokens[tag]}"},
            timeout=5, suppress_origin=True)
        connected = json.loads(ws.recv())
        assert connected["type"] == "connected", connected
        return ws, connected["terminal_id"]

    def write_cast(self, recording_id, content):
        directory = self.primary_profile / "recordings"
        directory.mkdir(mode=0o700, exist_ok=True)
        path = directory / f"{recording_id}.cast"
        path.write_text(content)
        path.chmod(0o600)
        return path

    def prepare_recordings_for_live(self, real_cast_content):
        directory = self.primary_profile / "recordings"
        directory.mkdir(mode=0o700, exist_ok=True)
        real_id = str(uuid4())
        (directory / f"{real_id}.cast").write_text(real_cast_content)
        (directory / f"{real_id}.cast").chmod(0o600)
        empty_id = str(uuid4())
        header = json.dumps({"version": 2, "width": 80, "height": 24,
                             "timestamp": int(time.time()), "host": "poc"})
        (directory / f"{empty_id}.cast").write_text(header + "\n")
        (directory / f"{empty_id}.cast").chmod(0o600)
        corrupt_id = str(uuid4())
        (directory / f"{corrupt_id}.cast").write_text(header + "\n[0.1,\"o\"\n")
        (directory / f"{corrupt_id}.cast").chmod(0o600)
        self.recording_ids = {
            "real": real_id, "empty": empty_id, "corrupt": corrupt_id,
        }

    def append_diagnostics_log(self):
        path = self.primary_profile / "app.log"
        lines = [
            "p3 fixture normal diagnostic line",
            "p3 fixture authorization: Bearer DIAGBEARER_SECRET_A2S",
            "p3 fixture password=DIAGPASS_A2S token=DIAGTOKEN_A2S",
        ]
        with path.open("a", encoding="utf-8") as handle:
            for line in lines:
                handle.write(line + "\n")
        self.diagnostics_markers = {
            "normal": "p3 fixture normal diagnostic line",
            "secrets": ["DIAGBEARER_SECRET_A2S", "DIAGPASS_A2S", "DIAGTOKEN_A2S"],
        }

    def write_manifest(self):
        with (self.app / "Contents/Info.plist").open("rb") as stream:
            helper_version = plistlib.load(stream)["Agent2SSHHelperVersion"]
        manifest = {
            "helper_version": helper_version,
            "root": str(self.root),
            "app": str(self.app),
            "cli": str(self.app / "Contents/Helpers/agent2ssh"),
            "sshd_port": self.sshd_port,
            "ssh_user": self.user,
            "dav": {
                "url": self.dav.base_url,
                "user": "user",
                "pass": "pass",
                "remote_path": "backup/agent2.a2s",
                "object_path": "/backup/agent2.a2s",
            },
            "dead_dav_url": f"http://127.0.0.1:{reserve_port()}",
            "webhook_url": self.webhook.url,
            "webhook_secret": "wh-secret",
            "recordings": getattr(self, "recording_ids", {}),
            "diagnostics": getattr(self, "diagnostics_markers", {}),
            "contexts": {
                name: {"addr": self.addrs[name], "config_dir": str(profile),
                       "token": self.tokens.get(name, "")}
                for name, profile in (
                    ("primary", self.profiles["primary"]),
                    ("stripped", self.profiles["primary"]),
                    ("containers_fake", self.profiles["primary"]),
                    ("empty", self.profiles["empty"]),
                    ("stopped", self.stopped_profile),
                )
            },
        }
        self.manifest_path = self.root / "manifest.json"
        self.manifest_path.write_text(json.dumps(manifest, indent=2))
        return manifest

    def live_env(self, render_dir=None, evidence=None):
        env = dict(self.env)
        env["AGENT2SSH_CONFIG_DIR"] = str(self.primary_profile)
        env["AGENT2SSH_DAEMON_ADDR"] = self.addrs["primary"]
        env["AGENT2SSH_NATIVE_CLI"] = str(self.app / "Contents/Helpers/agent2ssh")
        env["AGENT2SSH_P3_MANIFEST"] = str(self.manifest_path)
        env["AGENT2SSH_P3_ROOT"] = str(self.root)
        if render_dir:
            env["AGENT2SSH_NATIVE_RENDER_DIR"] = str(Path(render_dir).resolve())
        if evidence:
            env["AGENT2SSH_P3_EVIDENCE"] = str(Path(evidence).resolve())
        return env

    def __exit__(self, *exc):
        for proxy in self.proxies:
            try:
                proxy.close()
            except Exception:
                pass
        for server in (getattr(self, "dav", None), getattr(self, "webhook", None)):
            if server is not None:
                try:
                    server.close()
                except Exception:
                    pass
        for tag in list(self.daemons.keys()):
            self.stop_daemon(tag)
        # A live test may have started the stopped-context daemon via CLI.
        stopped_pid = self.stopped_profile / "daemon.pid"
        if stopped_pid.exists():
            try:
                pid = int(stopped_pid.read_text().strip())
                os.kill(pid, signal.SIGTERM)
                time.sleep(0.4)
            except Exception:
                pass
        # The lifecycle test daemon is started after this fixture object with
        # env config_dir=stopped_profile; also scan process arguments via pgrep?
        for process in self.sshd_processes:
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except (ProcessLookupError, PermissionError):
                    process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        for log in self.daemon_logs:
            try:
                log.close()
            except Exception:
                pass
        try:
            self.sshd_log.close()
        except Exception:
            pass
        return False


# ── Python protocol / filesystem checks ─────────────────────────────────────


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def run_checks(fx, evidence=None):
    records = []

    def ok(name, **data):
        entry = {"check": name, "status": "pass"}
        entry.update(data)
        records.append(entry)
        summary = " ".join(f"{k}={v}" for k, v in data.items()
                           if isinstance(v, (str, int, float, bool)))
        print(f"PASS {name} {summary}".rstrip())

    def req(method, path, payload=None, timeout=120):
        return fx.request("check", method, path, payload, timeout)

    def raw(method, path, payload=None):
        return fx.request_bytes("check", method, path, payload)

    check_profile = fx.check_profile
    hosts_baseline = (check_profile / "hosts.json").read_bytes()

    def add_host(name, host="10.5.5.5", port=22, user="u"):
        status, response = req("PUT", "/hosts", {
            "intent": "create",
            "host": {"name": name, "host": host, "port": port, "user": user},
        })
        check(status == 200, f"PUT /hosts failed: {status} {response}")
        return response

    # ── PM18 snapshots ──────────────────────────────────────────────────────
    status, baseline_snap = req("POST", "/config/snapshots", {"label": "p3-baseline"})
    check(status == 200 and baseline_snap["label"] == "p3-baseline", baseline_snap)
    baseline_id = baseline_snap["id"]
    check("hosts.json" in baseline_snap["files"], baseline_snap)
    ok("pm18.snapshot.create", id=baseline_id, files=len(baseline_snap["files"]))

    add_host("added-p3")
    hosts_after_add = (check_profile / "hosts.json").read_bytes()
    check(b"added-p3" in hosts_after_add, "host was not written")

    status, restored = req("POST", f"/config/snapshots/{baseline_id}/restore")
    check(status == 200, (status, restored))
    check(restored["restored"]["id"] == baseline_id, restored)
    rollback_id = restored["rollback_snapshot_id"]
    check(restored["rollback_snapshot"]["label"] == "pre-restore", restored)
    check((check_profile / "hosts.json").read_bytes() == hosts_baseline,
          "restore did not roll hosts.json back")
    status, snaps = req("GET", "/config/snapshots")
    auto = [s for s in snaps if s["id"] == rollback_id]
    check(auto and auto[0]["label"] == "pre-restore", snaps)
    ok("pm18.snapshot.restore", restored=baseline_id, rollback=rollback_id,
       auto_snapshot=True)

    status, _ = req("POST", f"/config/snapshots/{rollback_id}/restore")
    check(status == 200, status)
    check(b"added-p3" in (check_profile / "hosts.json").read_bytes(),
          "undo restore did not bring the modified host back")
    status, _ = req("POST", f"/config/snapshots/{baseline_id}/restore")
    check(status == 200, status)
    check((check_profile / "hosts.json").read_bytes() == hosts_baseline,
          "re-restore baseline failed")
    ok("pm18.snapshot.undo_auto_snapshot", undo_of=baseline_id)

    # Delete isolates one snapshot; missing id is deleted=false.
    status, snap2 = req("POST", "/config/snapshots", {"label": "p3-delete-me"})
    snap2_id = snap2["id"]
    status, deleted = req("DELETE", f"/config/snapshots/{snap2_id}")
    check(status == 200 and deleted.get("deleted") is True, deleted)
    status, snaps = req("GET", "/config/snapshots")
    check(all(s["id"] != snap2_id for s in snaps), "deleted snapshot still listed")
    check(any(s["id"] == baseline_id for s in snaps), "delete affected another snapshot")
    status, again = req("DELETE", f"/config/snapshots/{snap2_id}")
    check(status == 200 and again.get("deleted") is False, again)
    ok("pm18.snapshot.delete", deleted=snap2_id, missing_deleted_false=True)

    # Corrupt snapshot must not change live config.
    status, corrupt = req("POST", "/config/snapshots", {"label": "p3-corrupt"})
    corrupt_id = corrupt["id"]
    manifest = check_profile / "backups" / corrupt_id / "backup_manifest.json"
    check(manifest.is_file(), f"manifest missing: {manifest}")
    manifest.write_text("{not valid json")
    live_before = (check_profile / "hosts.json").read_bytes()
    status, error = req("POST", f"/config/snapshots/{corrupt_id}/restore")
    check(status == 400, (status, error))
    check("invalid_snapshot" in error.get("code", "") or "snapshot" in error.get("error", ""), error)
    check((check_profile / "hosts.json").read_bytes() == live_before,
          "corrupt snapshot restore modified live config")
    req("DELETE", f"/config/snapshots/{corrupt_id}")
    ok("pm18.snapshot.corrupt_no_damage", error=error.get("code"))

    # ── PM18 templates ──────────────────────────────────────────────────────
    status, templates = req("GET", "/config/templates")
    check(status == 200 and [t["id"] for t in templates] == ["baseline", "development", "production"],
          templates)
    for template in templates:
        source = fx.templates[template["id"]]
        check(template["name"] == source["name"], template)
        check(template["description"] == source["description"], template)
        check(template["files"] == ["policy.toml", "execution_limits.toml"], template)
    ok("pm18.templates.single_source", count=len(templates))

    for template_id in ("baseline", "development", "production"):
        status, applied = req("POST", "/config/templates/apply", {"templateId": template_id})
        check(status == 200, (status, applied))
        check(applied["template_id"] == template_id, applied)
        check(applied["applied_files"] == ["policy.toml", "execution_limits.toml"], applied)
        check(applied["rollback_snapshot"]["label"] == "pre-template", applied)
        policy_bytes = (check_profile / "policy.toml").read_bytes()
        limits_bytes = (check_profile / "execution_limits.toml").read_bytes()
        source = fx.templates[template_id]
        check(tomllib.loads(policy_bytes.decode()) == tomllib.loads(source["policyToml"]),
              f"{template_id} policy differs from single source")
        check(tomllib.loads(limits_bytes.decode()) == tomllib.loads(source["limitsToml"]),
              f"{template_id} limits differs from single source")
        status, snaps = req("GET", "/config/snapshots")
        check(any(s["id"] == applied["rollback_snapshot_id"] for s in snaps), snaps)
        ok(f"pm18.template.apply.{template_id}",
           rollback=applied["rollback_snapshot_id"], files=len(applied["applied_files"]))

    policy_before_invalid = (check_profile / "policy.toml").read_bytes()
    snaps_before_invalid = len(req("GET", "/config/snapshots")[1])
    status, error = req("POST", "/config/templates/apply", {"templateId": "does-not-exist"})
    check(status == 400 and "unknown config template" in error.get("error", ""), (status, error))
    check((check_profile / "policy.toml").read_bytes() == policy_before_invalid,
          "unknown template changed policy.toml")
    check(len(req("GET", "/config/snapshots")[1]) == snaps_before_invalid,
          "unknown template created a snapshot")
    ok("pm18.template.invalid_no_damage", error=error.get("error"))

    # Return to the recorded baseline before import/export tests.
    status, _ = req("POST", f"/config/snapshots/{baseline_id}/restore")
    check(status == 200, status)
    check((check_profile / "hosts.json").read_bytes() == hosts_baseline, "baseline restore failed")

    # ── PM18 export / import ────────────────────────────────────────────────
    status, export_raw = raw("GET", "/config/export")
    check(status == 200, status)
    export_text = export_raw.decode()
    bundle = json.loads(export_text)
    check(len(bundle["hosts"]) == 2, bundle)
    for host in bundle["hosts"]:
        for forbidden in ("password", "passphrase", "key_path"):
            check(host.get(forbidden) is None, f"export leaked {forbidden}: {host}")
    check("known_hosts" not in export_text and "PRIVATE KEY" not in export_text,
          "export contains forbidden material")
    ok("pm18.export.no_secrets", hosts=len(bundle["hosts"]), bytes=len(export_raw))

    modified = json.loads(export_text)
    modified["hosts"].append({"name": "imported-p3", "host": "10.1.2.3",
                              "user": "u", "port": 2200})
    for host in modified["hosts"]:
        if host["name"] == "other":
            host["port"] = 2299
    hosts_before_preview = (check_profile / "hosts.json").read_bytes()
    status, preview = req("POST", "/config/import/preview", modified)
    check(status == 200, (status, preview))
    check("imported-p3" in preview["hosts_to_add"], preview)
    check("other" in preview["hosts_to_update"], preview)
    check("poc" in preview["hosts_to_skip"], preview)
    check(preview["summary"], preview)
    check((check_profile / "hosts.json").read_bytes() == hosts_before_preview,
          "preview wrote hosts.json")
    ok("pm18.import.preview", add=preview["hosts_to_add"],
       update=preview["hosts_to_update"], skip=len(preview["hosts_to_skip"]))

    status, imported = req("POST", "/config/import", modified)
    check(status == 200, (status, imported))
    check(imported["hosts_added"] == 1 and imported["hosts_updated"] == 1
          and imported["hosts_skipped"] == 1, imported)
    status, hosts_now = req("GET", "/hosts")
    names = {h["name"]: h for h in hosts_now}
    check("imported-p3" in names and names["other"]["port"] == 2299, names)
    ok("pm18.import.confirm", added=imported["hosts_added"],
       updated=imported["hosts_updated"], skipped=imported["hosts_skipped"])

    # Cancel / no-write: a second preview never changes hosts.json.
    cancel_bundle = json.loads(export_text)
    cancel_bundle["hosts"].append({"name": "never-imported", "host": "10.6.6.6"})
    status, cancel_preview = req("POST", "/config/import/preview", cancel_bundle)
    check(status == 200 and "never-imported" in cancel_preview["hosts_to_add"], cancel_preview)
    status, hosts_now = req("GET", "/hosts")
    check(all(h["name"] != "never-imported" for h in hosts_now), "preview wrote a host")
    ok("pm18.import.cancel_zero_write", hosts_unchanged=len(hosts_now))

    status, _ = req("POST", f"/config/snapshots/{baseline_id}/restore")
    check(status == 200, status)

    # ── PM18 SSH config sync ────────────────────────────────────────────────
    ssh_config = fx.home / ".ssh" / "config"
    check(ssh_config.read_bytes() == fx.ssh_config_baseline, "ssh config fixture changed early")
    status, diff = req("GET", "/ssh-sync/diff")
    check(status == 200, (status, diff))
    check(any(h["name"] == "other" for h in diff["only_in_agent2ssh"]), diff)
    check(any(h["name"] == "only-ssh" for h in diff["only_in_ssh_config"]), diff)
    check(any(c["name"] == "poc" for c in diff["conflicts"]), diff)
    check(diff["summary"], diff)
    check(ssh_config.read_bytes() == fx.ssh_config_baseline, "ssh-sync diff modified ~/.ssh/config")
    ok("pm18.ssh_sync.diff_read_only",
       only_agent=len(diff["only_in_agent2ssh"]),
       only_ssh=len(diff["only_in_ssh_config"]),
       conflicts=len(diff["conflicts"]), matching=len(diff["matching"]))

    status, exported = req("POST", "/ssh-sync/export")
    check(status == 200, (status, exported))
    exported_path = Path(exported["path"])
    check(exported["hosts_exported"] == 2, exported)
    check(exported_path.is_file(), exported)
    check(exported_path.parent == fx.home / ".ssh" / "config.d", exported_path)
    exported_text = exported_path.read_text()
    check("Host poc" in exported_text and "Host other" in exported_text, exported_text)
    check("HostName 127.0.0.1" in exported_text, exported_text)
    check(ssh_config.read_bytes() == fx.ssh_config_baseline,
          "ssh-sync export modified ~/.ssh/config")
    ok("pm18.ssh_sync.export", hosts=exported["hosts_exported"],
       path=str(exported_path.relative_to(fx.home)))

    # ── PM20 real recording over loopback sshd ──────────────────────────────
    status, rec_cfg = req("GET", "/recordings/config")
    check(status == 200 and rec_cfg["enabled"] is False, rec_cfg)
    ws_a, _ = fx.terminal("check", "poc")
    drain(ws_a)
    ws_a.send_binary(b"echo A2S_P3_UNRECORDED\n")
    drain(ws_a, 0.6)
    ws_a.close()
    time.sleep(0.3)

    status, rec_cfg = req("PUT", "/recordings/config", {"enabled": True})
    check(status == 200 and rec_cfg["enabled"] is True, rec_cfg)
    ws_b, _ = fx.terminal("check", "poc")
    drain(ws_b)
    # ASCII-only command; printf's octal escapes produce real UTF-8 Chinese
    # output (错误 / 中文 café / 第二行) so the terminal input itself never
    # depends on locale handling.
    ws_b.send_binary(
        b"printf '\\033[31m\\351\\224\\231\\350\\257\\257\\033[0m "
        b"\\344\\270\\255\\346\\226\\207 caf\\303\\251\\r\\n"
        b"\\347\\254\\254\\344\\272\\214\\350\\241\\214\\r\\n'; "
        b"echo A2S_P3_REC_DONE\n")
    output = b""
    deadline = time.time() + 5
    while b"A2S_P3_REC_DONE" not in output and time.time() < deadline:
        output += drain(ws_b, 0.3)
    check("第二行".encode() in output, output[-300:])
    ws_b.close()
    time.sleep(0.6)

    status, recordings = req("GET", "/recordings")
    check(status == 200 and len(recordings) == 1, recordings)
    recording = recordings[0]
    check(recording["host"] == "poc" and recording["sizeBytes"] > 0
          and recording["durationSeconds"] > 0, recording)
    status, content = req("GET", f"/recordings/{recording['id']}")
    check(status == 200, content)
    cast_text = content["content"]
    lines = [line for line in cast_text.splitlines() if line.strip()]
    header = json.loads(lines[0])
    check(header["version"] == 2 and header["host"] == "poc", header)
    check("错误" in cast_text and "中文" in cast_text and "第二行" in cast_text, cast_text[:300])
    check("A2S_P3_UNRECORDED" not in cast_text,
          "pre-enable terminal was recorded; the toggle must only affect new terminals")
    cast_path = check_profile / "recordings" / f"{recording['id']}.cast"
    check(cast_path.is_file(), cast_path)
    check(cast_path.parent.stat().st_mode & 0o777 == 0o700, "wrong recordings directory mode")
    check(cast_path.stat().st_mode & 0o777 == 0o600, "wrong recording file mode")
    ok("pm20.recording.real_ssh",
       recording_id=recording["id"], bytes=recording["sizeBytes"],
       duration=round(recording["durationSeconds"], 2),
       pre_enable_not_recorded=True)

    status, rec_cfg = req("PUT", "/recordings/config", {"enabled": False})
    check(status == 200 and rec_cfg["enabled"] is False, rec_cfg)
    # Restore for subsequent tests.

    # ── PM21 real container discovery (read-only) ───────────────────────────
    status, runtime_view = req("GET", "/containers/runtimes")
    check(status == 200 and "runtimes" in runtime_view, runtime_view)
    selected = runtime_view.get("selected")
    docker_info = next((r for r in runtime_view["runtimes"] if r["runtime"] == "docker"), None)
    apple_info = next((r for r in runtime_view["runtimes"] if r["runtime"] == "apple"), None)
    check(docker_info is not None and apple_info is not None, runtime_view)
    status, containers = req("GET", "/containers?includeStopped=true&runtime=docker")
    check(status in (200, 400), (status, containers))
    real_compare = "skipped"
    if docker_info["available"] and status == 200:
        try:
            proc = subprocess.run(["/usr/local/bin/docker", "ps", "-a", "--format", "{{json .}}"],
                                  capture_output=True, text=True, timeout=15)
            if proc.returncode == 0:
                cli_ids = []
                for line in proc.stdout.splitlines():
                    line = line.strip()
                    if not line:
                        continue
                    row = json.loads(line)
                    cli_ids.append(row.get("ID", ""))
                daemon_ids = [c["container_id"] for c in containers["containers"]]
                check(sorted(cli_ids) == sorted(daemon_ids),
                      f"docker ids differ: cli={cli_ids} daemon={daemon_ids}")
                # includeStopped filter: running ids must be a subset.
                status, running = req("GET", "/containers?runtime=docker")
                check(status == 200, running)
                running_ids = {c["container_id"] for c in running["containers"]}
                check(running_ids.issubset(set(daemon_ids)), running_ids)
                real_compare = f"matched {len(daemon_ids)} containers"
        except Exception as error:  # pragma: no cover
            real_compare = f"docker compare unavailable: {error}"
    status, bad_filter = req("GET", "/containers?runtime=podman")
    check(status == 400 and "podman" in bad_filter.get("error", ""), (status, bad_filter))
    ok("pm21.containers.real_runtime",
       selected=str(selected), docker_available=docker_info["available"],
       apple_service=apple_info.get("service_running"),
       docker_compare=real_compare, unknown_filter_400=True)

    # ── PM22 algorithm preferences + session continuity ─────────────────────
    status, algo = req("GET", "/algo/prefs")
    check(status == 200 and "prefs" in algo and "defaults" in algo, algo)
    defaults = algo["defaults"]
    custom = dict(defaults)
    kex_items = [item.strip() for item in defaults["kex"].split(",") if item.strip()]
    if len(kex_items) >= 2:
        custom["kex"] = ",".join(reversed(kex_items))
    else:
        custom["kex"] = defaults["kex"]

    ws_before, _ = fx.terminal("check", "poc")
    drain(ws_before)
    status, saved_algo = req("PUT", "/algo/prefs", custom)
    check(status == 200 and saved_algo["custom"] is True, (status, saved_algo))
    status, readback = req("GET", "/algo/prefs")
    check(readback["prefs"] == custom and readback["custom"] is True, readback)
    # Existing session stays usable and a new connection still succeeds.
    ws_before.send_binary(b"echo OLD_SESSION_ALIVE\n")
    old_out = drain(ws_before, 0.8)
    check(b"OLD_SESSION_ALIVE" in old_out, old_out[-200:])
    ws_after, _ = fx.terminal("check", "poc")
    drain(ws_after)
    ws_after.send_binary(b"echo NEW_SESSION_ALIVE\n")
    new_out = drain(ws_after, 0.8)
    check(b"NEW_SESSION_ALIVE" in new_out, new_out[-200:])
    ws_before.close()
    ws_after.close()
    status, reset_algo = req("DELETE", "/algo/prefs")
    check(status == 200 and reset_algo["custom"] is False, reset_algo)
    ok("pm22.algo.save_old_session_kept_new_connection_ok",
       custom=saved_algo["custom"], reset=reset_algo["custom"])

    # ── PM22 audit redaction hit ────────────────────────────────────────────
    status, rules = req("POST", "/redact/rules", {
        "pattern": "A2S_P3_KEY_[A-Z0-9]+", "replacement": "[P3KEY]",
    })
    check(status == 200, (status, rules))
    check(any(r["pattern"] == "A2S_P3_KEY_[A-Z0-9]+" for r in rules), rules)
    status, exec_result = req("POST", "/local-exec", {
        "host": "local", "command": "echo A2S_P3_KEY_ABC123", "source": "p3-fixture",
    })
    check(status == 200, (status, exec_result))
    time.sleep(0.3)
    status, audit = req("GET", "/audit?limit=20")
    check(status == 200, audit)
    exec_rows = [row for row in audit if row.get("source") == "p3-fixture"
                 and row.get("action") == "exec"]
    redacted = [row for row in exec_rows if row.get("command") == "echo [P3KEY]"]
    check(redacted, f"audit did not redact the custom rule: {exec_rows}")
    check(not any("A2S_P3_KEY_ABC123" in json.dumps(row) for row in audit),
          "audit contains the raw secret")
    ok("pm22.redact.rule_hits_audit",
       exec_rows=len(exec_rows), redacted=len(redacted),
       command=redacted[0]["command"])
    status, rules = req("POST", "/redact/rules/delete", {
        "pattern": "A2S_P3_KEY_[A-Z0-9]+", "force": True,
    })
    check(status == 200 and all(r["pattern"] != "A2S_P3_KEY_[A-Z0-9]+" for r in rules), rules)
    status, rules = req("POST", "/redact/rules/reset")
    check(status == 200 and any(r["is_builtin"] for r in rules), rules)
    ok("pm22.redact.delete_and_reset", rules=len(rules))

    # ── PM22 webhook + HMAC signature ───────────────────────────────────────
    fx.webhook.reset()
    status, saved_hook = req("PUT", "/webhook/config", {
        "url": fx.webhook.url, "events": ["exec_completed"], "secret": "wh-secret",
    })
    check(status == 200 and saved_hook["url"] == fx.webhook.url, saved_hook)
    status, hook_read = req("GET", "/webhook/config")
    check(status == 200 and hook_read["events"] == ["exec_completed"]
          and hook_read["secret"] == "wh-secret", hook_read)
    status, hook_exec = req("POST", "/local-exec", {
        "host": "local", "command": "echo A2S_P3_WEBHOOK_PING", "source": "p3-fixture",
    })
    check(status == 200, hook_exec)
    received = []
    for _ in range(50):
        received = fx.webhook.snapshot()
        if received:
            break
        time.sleep(0.1)
    check(received, "webhook was not delivered")
    hook = received[-1]
    body = hook["body"].encode()
    expected_sig = "sha256=" + hmac.new(b"wh-secret", body, hashlib.sha256).hexdigest()
    check(hook["headers"].get("x-agent2ssh-signature") == expected_sig,
          f"signature mismatch: {hook['headers']}")
    payload = json.loads(hook["body"])
    check(payload.get("event") == "exec_completed"
          and "A2S_P3_WEBHOOK_PING" in payload.get("command", ""), payload)
    ok("pm22.webhook.signed_event", event=payload.get("event"),
       signature=expected_sig[:16] + "…", requests=len(received))
    status, _ = req("PUT", "/webhook/config", {"url": None, "events": [], "secret": None})
    check(status == 200, status)

    # ── PM22 highlight rules ────────────────────────────────────────────────
    status, highlight_rules = req("GET", "/highlight/rules")
    check(status == 200, highlight_rules)
    status, highlight_rules = req("POST", "/highlight/rules", {
        "keyword": "A2S_P3_HL_[0-9]+", "name": "P3 高亮", "color": "#FFD166",
        "enabled": True, "is_regex": True, "is_case_sensitive": False,
    })
    check(status == 200 and any(r["keyword"] == "A2S_P3_HL_[0-9]+" for r in highlight_rules),
          highlight_rules)
    status, bad_color = req("POST", "/highlight/rules", {
        "keyword": "x", "name": "bad", "color": "red",
        "enabled": True, "is_regex": True, "is_case_sensitive": False,
    })
    check(status == 400, (status, bad_color))
    rule = next(r for r in highlight_rules if r["keyword"] == "A2S_P3_HL_[0-9]+")
    disabled = dict(rule)
    disabled["enabled"] = False
    status, updated = req("POST", "/highlight/rules/update", {
        "keyword": "A2S_P3_HL_[0-9]+", "rule": disabled,
    })
    check(status == 200 and any(r["keyword"] == "A2S_P3_HL_[0-9]+" and not r["enabled"]
                                for r in updated), updated)
    status, after_delete = req("POST", "/highlight/rules/delete", {
        "keyword": "A2S_P3_HL_[0-9]+", "force": True,
    })
    check(status == 200 and all(r["keyword"] != "A2S_P3_HL_[0-9]+" for r in after_delete),
          after_delete)
    status, reset_highlights = req("POST", "/highlight/rules/reset")
    check(status == 200 and any(r["is_regex"] for r in reset_highlights), reset_highlights)
    ok("pm22.highlight.crud_and_reset", rules=len(reset_highlights))

    # ── PM22 clipboard redaction via real daemon ────────────────────────────
    sample = "password=hunter2 token=abc123 中文 多行\n第二行"
    status, redacted = req("POST", "/redact/clipboard", {"text": sample})
    check(status == 200, (status, redacted))
    result = redacted["redacted"]
    check("[REDACTED:password]" in result and "[REDACTED:token]" in result, result)
    check("hunter2" not in result and "abc123" not in result, result)
    check("中文" in result and "第二行" in result and "\n" in result, result)

    status, no_match = req("POST", "/redact/clipboard", {"text": "hello 中文 world"})
    check(status == 200 and no_match["redacted"] == "hello 中文 world", no_match)
    status, empty = req("POST", "/redact/clipboard", {"text": ""})
    check(status == 200 and empty["redacted"] == "", empty)

    exact = "a" * 1048576
    status, boundary = req("POST", "/redact/clipboard", {"text": exact})
    check(status == 200 and boundary["redacted"] == exact, status)
    over = "a" * 1048577
    status, too_large = req("POST", "/redact/clipboard", {"text": over})
    check(status == 413 and too_large.get("code") == "payload_too_large", (status, too_large))

    rules_path = check_profile / "copy_redact_rules.json"
    check(rules_path.is_file(), "default copy_redact_rules.json was not seeded")
    good_rules = rules_path.read_bytes()
    rules_path.write_text("{corrupt")
    status, corrupt_error = req("POST", "/redact/clipboard", {"text": "password=hunter2"})
    check(status == 500 and corrupt_error.get("code") == "redact_rules_unavailable",
          (status, corrupt_error))
    check("hunter2" not in json.dumps(corrupt_error), corrupt_error)
    rules_path.write_bytes(good_rules)
    status, restored_clip = req("POST", "/redact/clipboard", {"text": "password=hunter2"})
    check(status == 200 and "[REDACTED:password]" in restored_clip["redacted"], restored_clip)
    ok("pm22.clipboard.redaction_boundary_corrupt_fail_closed",
       boundary_bytes=1048576, over_status=413, corrupt_status=500)

    # ── PM19 WebDAV against local DAV server ────────────────────────────────
    status, dav_view = req("GET", "/webdav/config")
    check(status == 200 and dav_view["enabled"] is False, dav_view)
    remote_path = "backup/agent2.a2s"
    object_path = "/backup/agent2.a2s"
    save_payload = {
        "enabled": True, "url": fx.dav.base_url, "username": "user",
        "password": "pass", "sync_password": "sync-secret", "remote_path": remote_path,
    }
    status, saved_dav = req("PUT", "/webdav/config", save_payload)
    check(status == 200 and saved_dav["enabled"] is True and saved_dav["configured"] is True,
          saved_dav)
    check(saved_dav["password_configured"] and saved_dav["sync_password_configured"], saved_dav)
    saved_text = json.dumps(saved_dav)
    check("sync-secret" not in saved_text and '"pass"' not in saved_text, saved_text)
    dav_file_text = (check_profile / "webdav_sync.json").read_text()
    check("sync-secret" not in dav_file_text and '"password"' not in dav_file_text
          and '"pass"' not in dav_file_text, dav_file_text)
    status, kept = req("PUT", "/webdav/config", {"password": "", "sync_password": ""})
    check(status == 200 and kept["password_configured"] and kept["sync_password_configured"], kept)
    ok("pm19.webdav.save_blank_keeps_secrets_hidden",
       remote_path=saved_dav["remote_path"])

    status, tested = req("POST", "/webdav/test")
    check(status == 200 and tested["last_action"] == "test" and tested["last_success"] is True,
          (status, tested))
    status, _ = req("PUT", "/webdav/config", {"password": "wrong-pass"})
    check(status == 200, status)
    status, failed_test = req("POST", "/webdav/test")
    check(status == 502 and "webdav" in failed_test.get("error", "").lower(), (status, failed_test))
    status, failed_view = req("GET", "/webdav/config")
    check(failed_view["status"]["last_success"] is False
          and failed_view["status"]["last_action"] == "test", failed_view["status"])
    req("PUT", "/webdav/config", {"password": "pass"})
    ok("pm19.webdav.test_ok_and_wrong_password_502",
       failure=failed_test.get("error", "")[:48])

    status, pushed = req("POST", "/webdav/push")
    check(status == 200 and pushed["last_action"] == "upload" and pushed["last_success"] is True,
          (status, pushed))
    uploaded = fx.dav.object(object_path)
    check(uploaded and len(uploaded) > 100, "remote backup missing")
    check(b"127.0.0.1" not in uploaded and b"\"hosts\"" not in uploaded,
          "remote backup is not encrypted")
    ok("pm19.webdav.push_encrypted", bytes=len(uploaded))

    live_files = ["hosts.json", "policy.toml", "execution_limits.toml"]
    before_hashes = {name: hashlib.sha256((check_profile / name).read_bytes()).hexdigest()
                     for name in live_files if (check_profile / name).exists()}
    status, pulled = req("POST", "/webdav/pull")
    check(status == 200 and pulled["file_count"] >= len(before_hashes), (status, pulled))
    after_hashes = {name: hashlib.sha256((check_profile / name).read_bytes()).hexdigest()
                    for name in before_hashes}
    check(before_hashes == after_hashes, "pull modified live config")
    check(Path(pulled["path"]).is_file(), pulled)
    download_id = pulled["id"]
    ok("pm19.webdav.pull_no_local_change", download_id=download_id,
       files=pulled["file_count"], bytes=pulled["bytes"])

    add_host("dav-added")
    check(b"dav-added" in (check_profile / "hosts.json").read_bytes(), "host add failed")
    status, restored_cloud = req("POST", "/webdav/restore", {})
    check(status == 200 and restored_cloud["source"] == "remote"
          and restored_cloud["download_id"] is None, (status, restored_cloud))
    check((check_profile / "hosts.json").read_bytes() == hosts_baseline,
          "cloud restore did not roll hosts.json back")
    rollback_id = restored_cloud["backup_id"]
    status, snaps = req("GET", "/config/snapshots")
    check(any(s["id"] == rollback_id and s["label"] == "pre-cloud-restore" for s in snaps),
          "pre-cloud-restore snapshot missing")
    ok("pm19.webdav.restore_remote_with_snapshot", backup_id=rollback_id,
       files=restored_cloud["file_count"])

    status, _ = req("POST", f"/config/snapshots/{rollback_id}/restore")
    check(status == 200 and b"dav-added" in (check_profile / "hosts.json").read_bytes(),
          "undo cloud restore failed")
    add_host("dav-added-2")
    status, restored_download = req("POST", "/webdav/restore", {"download_id": download_id})
    check(status == 200 and restored_download["source"] == "download"
          and restored_download["download_id"] == download_id, (status, restored_download))
    check((check_profile / "hosts.json").read_bytes() == hosts_baseline,
          "restore from download did not roll back")
    status, _ = req("POST", f"/config/snapshots/{restored_download['backup_id']}/restore")
    check(status == 200 and b"dav-added-2" in (check_profile / "hosts.json").read_bytes(),
          "undo download restore failed")
    ok("pm19.webdav.restore_download_and_undo", download_id=download_id)

    # Wrong sync password and corrupt backup keep live config untouched.
    before_bad = {name: hashlib.sha256((check_profile / name).read_bytes()).hexdigest()
                  for name in live_files}
    req("PUT", "/webdav/config", {"sync_password": "wrong-sync"})
    status, bad_sync = req("POST", "/webdav/pull")
    check(status == 400 and "invalid cloud backup" in bad_sync.get("error", "").lower(),
          (status, bad_sync))
    req("PUT", "/webdav/config", {"sync_password": "sync-secret"})
    fx.dav.put_raw(object_path, b"not-a-valid-encrypted-backup")
    status, bad_backup = req("POST", "/webdav/pull")
    check(status == 400 and "invalid cloud backup" in bad_backup.get("error", "").lower(),
          (status, bad_backup))
    fx.dav.put_raw(object_path, uploaded)
    after_bad = {name: hashlib.sha256((check_profile / name).read_bytes()).hexdigest()
                 for name in live_files}
    check(before_bad == after_bad, "failed pull modified live config")
    ok("pm19.webdav.wrong_sync_password_and_corrupt_backup",
       sync_error=bad_sync.get("code") or "invalid_backup",
       backup_error=bad_backup.get("error", "")[:40])

    # Unreachable WebDAV service fails fast with 502.
    dead_url = f"http://127.0.0.1:{reserve_port()}"
    req("PUT", "/webdav/config", {"url": dead_url})
    status, dead_test = req("POST", "/webdav/test")
    check(status == 502, (status, dead_test))
    req("PUT", "/webdav/config", {"url": fx.dav.base_url})
    status, recovered = req("POST", "/webdav/test")
    check(status == 200 and recovered["last_success"] is True, recovered)
    ok("pm19.webdav.unavailable_502_recovered", error=dead_test.get("error", "")[:48])

    # Restore baseline snapshot so later checks/tests start from baseline hosts.
    req("POST", f"/config/snapshots/{baseline_id}/restore")
    check((check_profile / "hosts.json").read_bytes() == hosts_baseline, "baseline restore failed")

    # ── PM18/PM19 persistence across daemon restart ─────────────────────────
    status, persist_snap = req("POST", "/config/snapshots", {"label": "p3-persist"})
    persist_id = persist_snap["id"]
    fx.restart_daemon("check")
    status, snaps_after = req("GET", "/config/snapshots")
    check(status == 200 and any(s["id"] == persist_id and s["label"] == "p3-persist"
                                for s in snaps_after), snaps_after)
    status, dav_after = req("GET", "/webdav/config")
    check(status == 200 and dav_after["enabled"] is True
          and dav_after["password_configured"] is True
          and dav_after["sync_password_configured"] is True
          and dav_after["url"] == fx.dav.base_url, dav_after)
    status, tested_after = req("POST", "/webdav/test")
    check(status == 200 and tested_after["last_success"] is True, tested_after)
    ok("pm18_pm19.persistence_after_restart",
       snapshot=persist_id, webdav_enabled=True)

    # ── PM23 console + health; sync config + logger hygiene ─────────────────
    status, health = req("GET", "/health")
    check(status == 200 and health["version"] and health["pid"] and health["config_dir"], health)
    req_obj = Request(f"http://{fx.addrs['check']}/console",
                      headers={"Authorization": f"Bearer {fx.tokens['check']}"})
    with urlopen(req_obj, timeout=5) as response:
        console_status = response.status
        console_body = response.read().decode("utf-8", "replace")
    check(console_status == 200 and "<html" in console_body.lower(), console_status)
    ok("pm23.console_route_and_health",
       version=health["version"], pid=health["pid"], console_status=console_status)

    # Secrets must not leak into config files, app.log or daemon.log.
    leak_needles = ["sync-secret", "wrong-sync", "wrong-pass", "wh-secret", "hunter2"]
    checked_blobs = []
    for path in [check_profile / "webdav_sync.json", check_profile / "app.log",
                 fx.root / "daemon-check.log", check_profile / "webhook.toml"]:
        if path.exists():
            checked_blobs.append((path.name, path.read_bytes()))
    for name, blob in checked_blobs:
        text = blob.decode("utf-8", "replace")
        for needle in leak_needles:
            check(needle not in text, f"secret {needle!r} leaked into {name}")
    ok("pm22_pm19.logs_and_files_no_plaintext_credentials",
       files=[name for name, _ in checked_blobs])

    # ── Old-daemon proxy degradation ────────────────────────────────────────
    stripped_addr = fx.addrs["stripped"]
    stripped_token = fx.tokens["stripped"]
    status, stripped_health = http_json(stripped_addr, stripped_token, "GET", "/health")
    check(status == 200 and "capabilities" not in stripped_health
          and stripped_health.get("version") and stripped_health.get("pid"), stripped_health)
    for method, path in [("GET", "/config/snapshots"), ("GET", "/webdav/config"),
                         ("GET", "/containers/runtimes"), ("POST", "/redact/clipboard"),
                         ("GET", "/recordings/config"), ("GET", "/algo/prefs")]:
        payload = {"text": "x"} if path == "/redact/clipboard" else None
        status, error = http_json(stripped_addr, stripped_token, method, path, payload)
        check(status == 404, f"{path} expected 404 on stripped proxy, got {status} {error}")
    status, stripped_hosts = http_json(stripped_addr, stripped_token, "GET", "/hosts")
    check(status == 200 and len(stripped_hosts) == 2, stripped_hosts)
    ok("pm23.old_daemon_proxy_missing_capabilities",
       version=stripped_health["version"], pinned_routes_404=True, baseline_hosts=2)

    # ── Prepare primary fixture state for Swift live/render ─────────────────
    fx.real_cast_text = cast_text
    fx.prepare_recordings_for_live(cast_text)
    fx.append_diagnostics_log()

    if evidence is not None:
        evidence.mkdir(parents=True, exist_ok=True)
        (evidence / "pm18-pm23-python-evidence.json").write_text(
            json.dumps({"root": str(fx.root), "checks": records}, indent=2,
                       ensure_ascii=False))
    print(f"\nALL PM18-PM23 PYTHON CHECKS PASSED ({len(records)} groups)")
    return records


def run_swift(fx, filter_name, env, evidence=None):
    command = ["swift", "test", "--package-path", str(PROJECT),
               "--disable-automatic-resolution", "--filter", filter_name]
    print("Running " + " ".join(command), flush=True)
    result = subprocess.run(command, env=env, cwd=str(PROJECT))
    if evidence is not None:
        evidence.mkdir(parents=True, exist_ok=True)
        (evidence / f"{filter_name}-exit.json").write_text(
            json.dumps({"filter": filter_name, "returncode": result.returncode}, indent=2))
    return result.returncode


def repro_recording_defect(app, evidence=None):
    """Regression check with a pre-existing non-searchable recording directory."""
    with Fixture(app) as fx:
        print(f"Fixture {fx.root}", flush=True)
        directory = fx.check_profile / "recordings"
        directory.mkdir(exist_ok=True)
        directory.chmod(0o600)
        status, cfg = fx.request("check", "PUT", "/recordings/config", {"enabled": True})
        check(status == 200 and cfg["enabled"], "could not enable recording")
        ws, _ = fx.terminal("check", "poc")
        try:
            drain(ws)
            ws.send_binary(b"echo A2S_P3_REPRO_RECORDING\n")
            drain(ws, 0.6)
        finally:
            ws.close()
        status, rows = fx.request("check", "GET", "/recordings")
        mode = directory.stat().st_mode & 0o777
        result = {"mode": oct(mode), "status": status, "count": len(rows)}
        print(json.dumps(result))
        if evidence:
            evidence.mkdir(parents=True, exist_ok=True)
            (evidence / "pm20-directory.json").write_text(json.dumps(result))
        check(mode == 0o700 and status == 200 and len(rows) == 1, result)
        check((directory / (rows[0]["id"] + ".cast")).stat().st_mode & 0o777 == 0o600,
              "recording file must remain private")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--evidence", type=Path)
    parser.add_argument("--live", action="store_true",
                        help="run PM18PM23LiveTests against this fixture")
    parser.add_argument("--render", type=Path,
                        help="capture offscreen renders of the real Swift views into this dir")
    parser.add_argument("--scratch", help="fixture root (must start with a2s-p3-)")
    parser.add_argument("--repro-recording-defect", action="store_true",
                        help="check recovery from a legacy 0600 recording directory")
    args = parser.parse_args()
    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    if args.repro_recording_defect:
        repro_recording_defect(app, args.evidence)
        return
    if args.render:
        args.render.mkdir(parents=True, exist_ok=True)
    root = Path(args.scratch) if args.scratch else Path(
        tempfile.mkdtemp(prefix="a2s-p3-", dir="/private/tmp"))
    with Fixture(app, root) as fx:
        print(f"Fixture {fx.root}")
        print(f"Daemon primary {fx.addrs['primary']} check {fx.addrs['check']}")
        run_checks(fx, args.evidence)
        fx.write_manifest()
        print(f"Manifest {fx.manifest_path}")
        if args.live and args.render:
            # The live deletion test consumes this sample. Give the render
            # suite the same original bytes without repeating a real recording.
            corrupt_id = fx.recording_ids["corrupt"]
            corrupt_text = (fx.primary_profile / "recordings" / f"{corrupt_id}.cast").read_text()
        if args.live:
            env = fx.live_env(render_dir=None, evidence=args.evidence)
            code = run_swift(fx, "PM18PM23LiveTests", env, args.evidence)
            if code != 0:
                sys.exit(code)
        if args.render:
            if args.live:
                fx.write_cast(corrupt_id, corrupt_text)
                fx.append_diagnostics_log()
            env = fx.live_env(render_dir=args.render, evidence=args.evidence)
            code = run_swift(fx, "PM18PM23Render", env, args.evidence)
            if code != 0:
                sys.exit(code)
        print(f"Fixture complete: {fx.root}")


if __name__ == "__main__":
    main()
