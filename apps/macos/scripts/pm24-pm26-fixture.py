#!/usr/bin/env python3
"""PM24–PM26 real fixture: official bundled daemon + loopback sshd + proxy + tunnel.

Starts the isolated fixture from execution-fixture.py (two real loopback sshd
hosts, synthetic credentials, isolated HOME/profile), then adds:

  * an HTTP CONNECT proxy and a third host that reaches its sshd through it;
  * a jump-host relation (alpha via beta);
  * a real local port forward (echo server target) that is started, verified
    with a real TCP echo and stats, stopped, restarted;
  * a failed execution for the overview anomaly summary;
  * a pending approval created through the real policy, left for the live
    Swift suite to observe and rejected by the suite.

Default mode runs the Python checks and writes a manifest for the Swift live
suite; --live runs PM24PM26LiveTests; --render DIR captures PM24–PM26 renders.
Nothing touches the daily config directory or the user's SSH files.
"""
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import threading
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import importlib.util  # noqa: E402
_spec = importlib.util.spec_from_file_location("execution_fixture", HERE / "execution-fixture.py")
ef = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ef)

PROJECT = HERE.parent
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"


def req(fx, method, path, body=None, timeout=60):
    return ef.request(fx, method, path, body=body, timeout=timeout)


def ok(fx, method, path, body=None, label=None, timeout=60):
    status, payload = req(fx, method, path, body=body, timeout=timeout)
    return ef.assert_ok(status, payload, label or f"{method} {path}")


def wait_until(predicate, seconds=20, label=""):
    deadline = time.time() + seconds
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.1)
    raise AssertionError(f"timed out waiting for {label}")


class EchoServer(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.port = self.sock.getsockname()[1]
        self.stop = False

    def run(self):
        while not self.stop:
            try:
                client, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(client,), daemon=True).start()

    def serve(self, client):
        try:
            while True:
                data = client.recv(4096)
                if not data:
                    break
                client.sendall(data)
        except OSError:
            pass
        finally:
            client.close()


class ConnectProxy(threading.Thread):
    """Minimal HTTP CONNECT proxy so the daemon can reach sshd through it."""

    def __init__(self, target_host, target_port):
        super().__init__(daemon=True)
        self.target = (target_host, target_port)
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.port = self.sock.getsockname()[1]
        self.stop = False
        self.requests = []

    def run(self):
        while not self.stop:
            try:
                client, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(client,), daemon=True).start()

    def serve(self, client):
        try:
            header = b""
            while b"\r\n\r\n" not in header and len(header) < 65536:
                chunk = client.recv(4096)
                if not chunk:
                    return
                header += chunk
            first = header.split(b"\r\n", 1)[0].decode(errors="replace")
            self.requests.append(first)
            if not first.startswith("CONNECT "):
                client.sendall(b"HTTP/1.1 405 Method Not Allowed\r\n\r\n")
                return
            upstream = socket.create_connection(self.target, timeout=10)
            client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            def pump(src, dst):
                try:
                    while True:
                        data = src.recv(65536)
                        if not data:
                            break
                        dst.sendall(data)
                except OSError:
                    pass
                finally:
                    try:
                        dst.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass
            t = threading.Thread(target=pump, args=(client, upstream), daemon=True)
            t.start()
            pump(upstream, client)
            t.join(timeout=2)
        except OSError:
            pass
        finally:
            try:
                client.close()
            except OSError:
                pass


def wait_listening(fx, forward_id, seconds=20):
    def probe():
        entries = ok(fx, "GET", "/forwards/stats", label="forwards stats")
        for entry in entries or []:
            if entry.get("id") == forward_id and entry.get("listening") and entry.get("state") == "active":
                return entry
        return None
    return wait_until(probe, seconds, f"forward {forward_id} listening")


def echo_through(port, payload):
    with socket.create_connection(("127.0.0.1", port), timeout=5) as conn:
        conn.sendall(payload)
        received = b""
        while len(received) < len(payload):
            chunk = conn.recv(4096)
            if not chunk:
                break
            received += chunk
        return received


def restart_sshd_with_forwarding(fx):
    """The base execution fixture disables TCP forwarding; the P4 fixture
    needs direct-tcpip for the jump-host chain and the real port forward."""
    ports = {h["name"]: h["port"] for h in fx.hosts}
    for process in fx.sshds:
        if process.poll() is None:
            try:
                os.killpg(process.pid, 15)
            except OSError:
                process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
    fx.sshds = []
    log = (fx.root / "sshd.log").open("ab")
    for suffix in ("alpha", "beta"):
        directory = fx.root / suffix
        config = directory / "sshd_config"
        text = config.read_text().replace("AllowTcpForwarding no", "AllowTcpForwarding yes")
        config.write_text(text)
        process = subprocess.Popen(
            ["/usr/sbin/sshd", "-D", "-e", "-f", str(config)],
            env=fx.env, stdout=log, stderr=log, start_new_session=True)
        ef.wait_sshd(process, ports[suffix], fx.root / "sshd.log")
        fx.sshds.append(process)


def configure(fx):
    restart_sshd_with_forwarding(fx)
    hosts = ok(fx, "GET", "/hosts", label="hosts")
    by_name = {h["name"]: h for h in hosts}
    alpha, beta = by_name["alpha"], by_name["beta"]
    alpha_port = alpha["port"]
    beta_port = beta["port"]

    # Third host reaches sshd through a real HTTP CONNECT proxy.
    proxy = ConnectProxy("127.0.0.1", beta_port)
    proxy.start()
    proxy_body = {"id": "p4-proxy", "name": "p4-http-proxy", "protocol": "http",
                  "host": "127.0.0.1", "port": proxy.port}
    ok(fx, "POST", "/proxies", proxy_body, label="create proxy")
    proxies = ok(fx, "GET", "/proxies", label="list proxies")
    assert any(p["id"] == "p4-proxy" for p in proxies), proxies
    gamma_body = {"name": "gamma", "host": "127.0.0.1", "port": beta_port,
                  "user": fx.hosts[0]["user"], "key_path": fx.hosts[0]["key_path"],
                  "proxy_id": "p4-proxy"}
    ok(fx, "PUT", "/hosts", {"intent": "create", "host": gamma_body}, label="create gamma")

    # Jump relation: alpha connects through beta.
    updated_alpha = dict(alpha)
    updated_alpha["jump_host"] = "beta"
    ok(fx, "PUT", "/hosts", {"intent": "update", "original_name": "alpha",
                             "expected": alpha, "host": updated_alpha}, label="alpha jump beta")

    # Real tunnel: local forward on alpha to a local echo server.
    echo = EchoServer()
    echo.start()
    status, rule = req(fx, "POST", "/forwards", {
        "host": "alpha", "direction": "local", "bind_port": 0,
        "target_host": "127.0.0.1", "target_port": echo.port})
    if status != 200:
        raise AssertionError(f"tunnel create failed: {status} {rule}")
    rule_id = rule["id"]
    # Start/stop/start with real echo and listening-port evidence.
    entry = wait_listening(fx, rule_id)
    listen_port = entry["effective_port"]
    assert echo_through(listen_port, b"p4-echo-start") == b"p4-echo-start"
    ok(fx, "POST", f"/forwards/{rule_id}/stop", label="stop tunnel")
    stopped = wait_until(lambda: next((e for e in ok(fx, "GET", "/forwards/stats")
                                       if e["id"] == rule_id and e["state"] == "stopped"
                                       and not e["listening"]), None), 10, "tunnel stopped")
    # Port must be released after stop.
    released = False
    for _ in range(40):
        try:
            with socket.create_connection(("127.0.0.1", listen_port), timeout=0.2):
                time.sleep(0.05)
        except OSError:
            released = True
            break
    assert released, "stopped tunnel must release its port"
    ok(fx, "POST", f"/forwards/{rule_id}/start", label="restart tunnel")
    entry2 = wait_listening(fx, rule_id)
    port2 = entry2["effective_port"]
    assert echo_through(port2, b"p4-echo-restarted") == b"p4-echo-restarted"
    # A failed execution for the anomaly summary.
    status, result = req(fx, "POST", "/exec", {"host": "alpha", "command": "false", "source": "p4-fixture"})
    assert status == 200 and result.get("exit_code") not in (0, None), (status, result)

    manifest = {
        "root": str(fx.root), "addr": fx.addr, "config_dir": str(fx.profile),
        "cli": str(fx.app / "Contents/Helpers/agent2ssh"),
        "alpha": {"name": "alpha", "port": alpha_port},
        "beta": {"name": "beta", "port": beta_port},
        "gamma": {"name": "gamma", "port": beta_port},
        "proxy_port": proxy.port,
        "tunnel": {"id": rule_id, "port": port2, "echo_port": echo.port},
        "failed_command": "false",
    }
    (fx.root / "p4-manifest.json").write_text(json.dumps(manifest, indent=2))
    fx.p4_manifest = manifest
    return manifest, echo, proxy


def run_swift(fx, suite, extra_env=None):
    env = dict(fx.env)
    env["AGENT2SSH_NATIVE_CLI"] = str(fx.app / "Contents/Helpers/agent2ssh")
    env["AGENT2SSH_CONFIG_DIR"] = str(fx.profile)
    env["AGENT2SSH_DAEMON_ADDR"] = fx.addr
    env["AGENT2SSH_P4_MANIFEST"] = str(fx.root / "p4-manifest.json")
    if extra_env:
        env.update(extra_env)
    command = ["swift", "test", "--package-path", str(PROJECT),
               "--disable-automatic-resolution", "--filter", suite]
    print("Running:", " ".join(command))
    return subprocess.run(command, env=env).returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--render", type=Path)
    args = parser.parse_args()
    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    if args.render:
        args.render.mkdir(parents=True, exist_ok=True)
    with ef.Fixture(app) as fx:
        manifest, echo, proxy = configure(fx)
        print(f"Fixture {fx.root}")
        print(f"Manifest {fx.root / 'p4-manifest.json'}")
        print(f"Tunnel {manifest['tunnel']} proxy requests so far: {len(proxy.requests)}")
        if args.live:
            code = run_swift(fx, "PM24PM26LiveTests")
            if code != 0:
                sys.exit(code)
        if args.render:
            env = {"AGENT2SSH_NATIVE_RENDER_DIR": str(args.render.resolve())}
            code = run_swift(fx, "PM24PM26Render", env)
            if code != 0:
                sys.exit(code)
        print("Fixture complete:", fx.root)


if __name__ == "__main__":
    main()
