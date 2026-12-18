#!/usr/bin/env python3
"""Drive the native app against an isolated fixture to verify PM02 and PM01.

The fixture is the same shape as `scripts/smoke.py` uses — its own sshd on a
high loopback port, its own daemon, its own config dir, a throwaway key and a
`security` stub, so no Keychain, no user daemon and no real host is touched —
plus the two things these two cards need:

* `Subsystem sftp` and a served directory, for the file panel;
* `AllowTcpForwarding yes`, so a `-L`/`-R` tunnel has somewhere to go;
* a shell that emits OSC 7, so the pane header has a working directory;
* a tiny echo service, so forwarded bytes have a real destination to come back
  from.

The script is deliberately a fixture builder rather than an assertion suite:
the assertions live in Swift (`PM02LiveTests` / `PM01LiveTests`) and in this
file's `--check` mode, which talks to the daemon over HTTP exactly as the app
does.
"""
import argparse
import getpass
import json
import os
from pathlib import Path
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

PROJECT = Path(__file__).resolve().parents[1]
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"


def reserve_port():
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    return sock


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
    for _ in range(200):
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


class EchoService(threading.Thread):
    """A real TCP echo target: whatever a tunnel carries comes back, so byte
    counts in `bytes_tx`/`bytes_rx` are earned rather than assumed."""

    def __init__(self):
        super().__init__(daemon=True)
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]

    def run(self):
        while True:
            try:
                client, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(client,), daemon=True).start()

    def _serve(self, client):
        with client:
            try:
                while True:
                    data = client.recv(4096)
                    if not data:
                        return
                    client.sendall(data)
            except OSError:
                return


def build_fixture(root, ssh_port, echo_port):
    user = getpass.getuser()
    profile = root / "profile"
    profile.mkdir(mode=0o700)
    for name in ("server", "client"):
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", root / name], check=True)

    home = root / "home"
    home.mkdir(mode=0o700)
    remote = root / "remote"
    (remote / "src").mkdir(parents=True)
    (remote / "logs").mkdir()
    (remote / "notes.md").write_text("# fixture\n")
    (remote / "server.ts").write_text("export const port = 8080\n")
    os.symlink(remote / "notes.md", remote / "notes-link")

    shell = root / "fixture-shell"
    shell.write_text(
        "#!/bin/sh\n"
        f"cd {shlex.quote(str(remote))} || exit 1\n"
        f"export HOME={shlex.quote(str(home))} LC_ALL=en_US.UTF-8 PS1='poc> '\n"
        "if [ -n \"${SSH_ORIGINAL_COMMAND:-}\" ]; then\n"
        "    exec /bin/sh -c \"$SSH_ORIGINAL_COMMAND\"\n"
        "fi\n"
        f"printf '\\033]7;file://fixture{remote}\\007'\n"
        # A per-shell marker so two panes can be told apart from the outside.
        "printf 'A2S_PANE_PID=%s\\r\\n' \"$$\"\n"
        "exec /bin/sh -i\n"
    )
    shell.chmod(0o700)

    config = root / "sshd_config"
    config.write_text(f"""Port {ssh_port}
ListenAddress 127.0.0.1
HostKey {root / 'server'}
PidFile {root / 'sshd.pid'}
AuthorizedKeysFile {root / 'client.pub'}
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PermitUserRC no
AllowUsers {user}
AllowAgentForwarding no
AllowTcpForwarding yes
GatewayPorts no
X11Forwarding no
SetEnv ZDOTDIR={root} ENV=/dev/null
Subsystem sftp /usr/libexec/sftp-server -d {remote}
ForceCommand {shell}
""")
    host = {
        "name": "poc", "host": "127.0.0.1", "port": ssh_port,
        "user": user, "key_path": str(root / "client"),
    }
    manual = dict(host, name="poc-manual", ai_allowed=False)
    (profile / "hosts.json").write_text(json.dumps(
        {"schema_version": 1, "hosts": [host, manual]}))
    public = (root / "server.pub").read_text().split()[:2]
    (root / "known_hosts").write_text(f"[127.0.0.1]:{ssh_port} {' '.join(public)}\n")
    return profile, config


def request(base, token, method, path, body=None, query=""):
    url = f"{base}{path}{query}"
    data = json.dumps(body).encode() if body is not None else None
    req = Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {token}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urlopen(req, timeout=30) as response:
        raw = response.read()
        return json.loads(raw) if raw else None


def echo_through(port, payload, timeout=10):
    """Send bytes through a bound port and return what comes back."""
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as client:
        client.sendall(payload)
        return client.recv(len(payload))


def wait_listening(base, token, rid, timeout=15):
    """Wait for one rule to report a live listener and return its port."""
    deadline = time.time() + timeout
    entry = None
    while time.time() < deadline:
        entry = {s["id"]: s for s in request(base, token, "GET", "/forwards/stats")}.get(rid)
        if entry and entry["listening"] and entry["effective_port"]:
            return entry["effective_port"], entry
        time.sleep(0.1)
    raise AssertionError(f"rule {rid[:8]} never started listening: {entry}")


def assert_port_free(port, note):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1):
            raise AssertionError(f"{note}: port {port} is still accepting")
    except (ConnectionRefusedError, OSError):
        print(f"PASS {note}: port {port} released")


def occupy_port():
    """Bind a free port and keep it, so a create against it fails with a 400."""
    sock = socket.socket()
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", 0))
    sock.listen(1)
    return sock


def occupy_specific(port):
    """Take one particular port so the daemon's bind fails.

    SO_REUSEADDR is needed because the port was just released by a stop and may
    be in TIME_WAIT; on BSD it only bypasses TIME_WAIT, so a second *active*
    listener still conflicts — which is exactly the refusal being tested. The
    daemon binds without the flag, so its bind fails either way.
    """
    deadline = time.time() + 5
    while True:
        sock = socket.socket()
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("127.0.0.1", port))
        except OSError:
            sock.close()
            if time.time() > deadline:
                raise
            time.sleep(0.1)
            continue
        sock.listen(1)
        return sock


def check_edit_recovery(base, token, echo_port):
    """PM01-R1: an edit that fails must leave the tunnel the user had.

    This drives the daemon exactly as the client's edit sequence does, so the
    numbers below are the daemon's, not the app's. The client-side ordering is
    covered by `TunnelTests`; what is proven here is that the sequence the
    client now uses actually keeps the old rule alive on a real socket.
    """
    print("\n── PM01-R1: edit recovery on a real daemon ──", flush=True)

    # ── Scenario A: a free new port — create, verify, then remove ──────────
    old = request(base, token, "POST", "/forwards",
                  {"host": "poc", "direction": "local", "bind_port": 0,
                   "target_host": "127.0.0.1", "target_port": echo_port})
    old_id = old["id"]
    old_port, _ = wait_listening(base, token, old_id)
    # The original works before the edit.
    assert echo_through(old_port, b"before-edit") == b"before-edit"
    print(f"PASS A: original listening on {old_port} and echoing")

    with reserve_port() as new_socket:
        new_port = new_socket.getsockname()[1]
    # The client's order: create the replacement first, while the original is
    # still serving. This is the whole fix — the old code deleted first.
    new = request(base, token, "POST", "/forwards",
                  {"host": "poc", "direction": "local", "bind_port": new_port,
                   "target_host": "127.0.0.1", "target_port": echo_port})
    new_id = new["id"]
    bound, _ = wait_listening(base, token, new_id)
    assert bound == new_port, (bound, new_port)
    assert echo_through(new_port, b"replacement") == b"replacement"
    # The original is untouched at this moment: two working rules, which is what
    # makes the next step safe.
    assert echo_through(old_port, b"still-alive") == b"still-alive"
    print(f"PASS A: replacement on {new_port} verified while original {old_port} still serves")
    request(base, token, "DELETE", f"/forwards/{old_id}")
    ids = {s["id"] for s in request(base, token, "GET", "/forwards")}
    assert old_id not in ids and new_id in ids
    assert_port_free(old_port, "A: old port after the original was removed")
    print("PASS A: old rule removed only after the new one was proven")

    # ── Scenario B: the new port is occupied — the old rule must survive ───
    blocker = occupy_port()
    taken = blocker.getsockname()[1]
    try:
        try:
            request(base, token, "POST", "/forwards",
                    {"host": "poc", "direction": "local", "bind_port": taken,
                     "target_host": "127.0.0.1", "target_port": echo_port})
            raise AssertionError("creating on an occupied port should have failed")
        except HTTPError as failure:
            assert failure.code == 400, failure.code
            body = json.loads(failure.read() or b"{}")
            print(f"PASS B: occupied port refused with HTTP 400 ({body.get('error', '')[:60]})")
        # The fix in one line: the rule that was already working is still there.
        ids = {s["id"] for s in request(base, token, "GET", "/forwards")}
        assert new_id in ids, "the working rule disappeared when the create failed"
        assert echo_through(new_port, b"survived") == b"survived"
        print(f"PASS B: the working rule on {new_port} survived a failed create")
    finally:
        blocker.close()

    # ── Scenario C: same-port edit — stop, create, restart on failure ──────
    # The replacement needs the port the original holds, so the client stops it
    # first. A stop keeps the rule, which is what makes the recovery possible.
    request(base, token, "POST", f"/forwards/{new_id}/stop")
    entry = {s["id"]: s for s in request(base, token, "GET", "/forwards/stats")}[new_id]
    assert entry["state"] == "stopped" and entry["listening"] is False
    assert new_id in {s["id"] for s in request(base, token, "GET", "/forwards")}, \
        "a stop must keep the rule — it is the recovery anchor"
    assert_port_free(new_port, "C: the stopped original released its port")
    print("PASS C: stop keeps the rule and releases the port (recovery anchor exists)")

    # Now make the same-port create fail: the port is taken while the original
    # is stopped. This is the exact hole the old delete-first code fell into —
    # except that it had already deleted the rule, so there was nothing to
    # restart.
    blocker = occupy_specific(new_port)
    try:
        try:
            request(base, token, "POST", "/forwards",
                    {"host": "poc", "direction": "local", "bind_port": new_port,
                     "target_host": "127.0.0.1", "target_port": echo_port})
            raise AssertionError("the same-port create should have failed")
        except HTTPError as failure:
            assert failure.code == 400, failure.code
            print(f"PASS C: same-port create refused with HTTP 400 while {new_port} is taken")
        # The recovery anchor is still there and still describes the old tunnel.
        rules = {r["id"]: r for r in request(base, token, "GET", "/forwards")}
        assert new_id in rules, "the original rule was lost during the failed edit"
        assert rules[new_id]["bind_port"] == new_port
        assert rules[new_id]["target_port"] == echo_port
        print("PASS C: the original rule is intact after the failed create")
    finally:
        blocker.close()

    # With the obstruction gone, the restore the client performs works.
    request(base, token, "POST", f"/forwards/{new_id}/start")
    restored_port, _ = wait_listening(base, token, new_id)
    assert echo_through(restored_port, b"restored") == b"restored"
    print(f"PASS C: original restarted on {restored_port} and echoes after a failed create")

    # ── Scenario D: an original that was stopped stays stopped ────────────
    # Edit a stopped rule: create the replacement, stop it, then remove the old
    # one. The user must not end up with a running tunnel they had switched off.
    request(base, token, "POST", f"/forwards/{new_id}/stop")
    stopped_port, _ = None, None
    with reserve_port() as other_socket:
        other_port = other_socket.getsockname()[1]
    stopped_new = request(base, token, "POST", "/forwards",
                          {"host": "poc", "direction": "local", "bind_port": other_port,
                           "target_host": "127.0.0.1", "target_port": echo_port})
    stopped_new_id = stopped_new["id"]
    wait_listening(base, token, stopped_new_id)
    request(base, token, "POST", f"/forwards/{stopped_new_id}/stop")
    request(base, token, "DELETE", f"/forwards/{new_id}")
    entry = {s["id"]: s for s in request(base, token, "GET", "/forwards/stats")}[stopped_new_id]
    assert entry["state"] == "stopped" and entry["listening"] is False, entry
    assert entry["effective_port"] is None, entry
    assert_port_free(other_port, "D: stopped replacement holds no port")
    print("PASS D: an edit of a stopped tunnel leaves it stopped, not running")

    # ── Scenario E: dynamic port 0 — config port and effective port differ ─
    dynamic = request(base, token, "POST", "/forwards",
                      {"host": "poc", "direction": "local", "bind_port": 0,
                       "target_host": "127.0.0.1", "target_port": echo_port})
    dynamic_id = dynamic["id"]
    assert dynamic["bind_port"] == 0, "the rule must keep the requested 0"
    picked, _ = wait_listening(base, token, dynamic_id)
    assert picked > 0
    assert dynamic["bind_port"] == 0, "the rule must still say 0 after binding"
    print(f"PASS E: bind_port stays 0 while effective_port is {picked}")
    # Editing a dynamic rule to a fixed port while it is listening: the client
    # stops it first, because 0 cannot tell it what the listener holds.
    request(base, token, "POST", f"/forwards/{dynamic_id}/stop")
    request(base, token, "DELETE", f"/forwards/{dynamic_id}")
    assert_port_free(picked, "E: dynamic port after delete")

    # ── Reverse tunnel: the same sequence, the other direction ────────────
    # A remote forward binds on the server, so the target must be loopback.
    reverse = request(base, token, "POST", "/forwards",
                      {"host": "poc", "direction": "remote", "bind_port": 0,
                       "target_host": "127.0.0.1", "target_port": echo_port})
    reverse_id = reverse["id"]
    reverse_port, _ = wait_listening(base, token, reverse_id)
    print(f"PASS R: reverse tunnel listening on the server at {reverse_port}")
    request(base, token, "DELETE", f"/forwards/{reverse_id}")

    # ── Cleanup: everything this section created is gone ──────────────────
    # `new_id` was already removed in scenario D, so only delete what is still
    # listed — a second delete answers 400 and would hide a real leftover.
    listed = {r["id"] for r in request(base, token, "GET", "/forwards")}
    for rid in [new_id, stopped_new_id]:
        if rid in listed:
            request(base, token, "DELETE", f"/forwards/{rid}")
    remaining = request(base, token, "GET", "/forwards")
    assert remaining == [], f"leftover rules: {[r['id'][:8] for r in remaining]}"
    print("PASS cleanup: no rules left behind by the recovery scenarios")


def check(base, token, ssh_port, echo_port):
    """Assert the daemon-side half of both cards against the real fixture."""
    health = request(base, token, "GET", "/health")
    caps = set(health.get("capabilities") or [])
    assert "forwards.stats" in caps, f"forwards.stats missing: {sorted(caps)}"
    print(f"PASS health declares forwards.stats (version {health['version']})")

    # ── PM02: snippets round-trip, including Chinese, quotes and a newline ──
    name = "验证·中文 片段"
    command = "echo '你好 世界' && grep -n \"a b\" '/tmp/my app.log'"
    request(base, token, "POST", "/snippets",
            {"name": name, "command": command, "description": "中文与引号"})
    listed = {s["name"]: s for s in request(base, token, "GET", "/snippets")}
    assert listed[name]["command"] == command, listed.get(name)
    print("PASS snippet round-trips Chinese, spaces and quotes verbatim")

    request(base, token, "POST", "/snippets", {"name": name, "command": "echo replaced"})
    listed = {s["name"]: s for s in request(base, token, "GET", "/snippets")}
    assert listed[name]["command"] == "echo replaced"
    assert "description" not in listed[name], "整条替换应清掉未提供的说明"
    print("PASS same-name POST replaces the whole entry")

    assert request(base, token, "DELETE", f"/snippets/{quote(name)}") is True
    assert name not in {s["name"] for s in request(base, token, "GET", "/snippets")}
    assert request(base, token, "DELETE", f"/snippets/{quote(name)}") is False
    print("PASS delete removes by name, second delete reports false")

    # ── PM01: local forward, real echo traffic, stats, stop, restart ────────
    rule = request(base, token, "POST", "/forwards",
                   {"host": "poc", "direction": "local", "bind_port": 0,
                    "target_host": "127.0.0.1", "target_port": echo_port})
    rid = rule["id"]
    assert rule["bind_port"] == 0, "规则应保留请求里的 0，而不是被分配到的端口"
    print(f"PASS local forward created with ephemeral bind (id {rid[:8]}…)")

    stats = {s["id"]: s for s in request(base, token, "GET", "/forwards/stats")}
    entry = stats[rid]
    assert entry["listening"] is True and entry["state"] == "active", entry
    port = entry["effective_port"]
    assert isinstance(port, int) and port > 0, entry
    print(f"PASS stats join by id: state={entry['state']} listening=true port={port}")

    payload = b"tunnel-check-0123456789"
    with socket.create_connection(("127.0.0.1", port), timeout=10) as client:
        client.sendall(payload)
        echoed = client.recv(len(payload))
    assert echoed == payload, (echoed, payload)
    print("PASS forwarded bytes echo back through the tunnel")

    deadline = time.time() + 5
    while time.time() < deadline:
        entry = {s["id"]: s for s in request(base, token, "GET", "/forwards/stats")}[rid]
        if entry["connections"] >= 1 and entry["bytes_tx"] >= len(payload) and entry["bytes_rx"] >= len(payload):
            break
        time.sleep(0.1)
    assert entry["connections"] >= 1, entry
    assert entry["bytes_tx"] >= len(payload) and entry["bytes_rx"] >= len(payload), entry
    print(f"PASS counters grew: connections={entry['connections']} "
          f"tx={entry['bytes_tx']} rx={entry['bytes_rx']}")

    request(base, token, "POST", f"/forwards/{rid}/stop")
    entry = {s["id"]: s for s in request(base, token, "GET", "/forwards/stats")}[rid]
    assert entry["state"] == "stopped" and entry["listening"] is False, entry
    assert entry["effective_port"] is None, entry
    assert entry["connected"] is False
    print("PASS stop: state=stopped listening=false effective_port=null (counters kept)")

    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1):
            raise AssertionError("the bound port is still accepting after stop")
    except (ConnectionRefusedError, OSError):
        print("PASS the bound port is released after stop")

    request(base, token, "POST", f"/forwards/{rid}/start")
    deadline = time.time() + 10
    while time.time() < deadline:
        entry = {s["id"]: s for s in request(base, token, "GET", "/forwards/stats")}[rid]
        if entry["listening"] and entry["effective_port"]:
            break
        time.sleep(0.1)
    assert entry["listening"] is True and entry["effective_port"], entry
    print(f"PASS restart rebinds: port={entry['effective_port']}")

    request(base, token, "DELETE", f"/forwards/{rid}")
    assert rid not in {s["id"] for s in request(base, token, "GET", "/forwards/stats")}
    print("PASS delete removes the rule and its stats entry")
    return port


def quote(value):
    from urllib.parse import quote as q
    return q(value, safe="")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--scratch")
    parser.add_argument("--check", action="store_true", help="run the HTTP assertions and exit")
    parser.add_argument("--ui", action="store_true", help="open the app window")
    parser.add_argument("--tests", metavar="SUITE",
                        help="run the live Swift suite against this fixture, e.g. SnippetLiveSmoke")
    args = parser.parse_args()

    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    root = Path(args.scratch or tempfile.mkdtemp(prefix="a2sn-pm-", dir="/private/tmp"))
    if not root.name.startswith("a2sn-"):
        sys.exit("The fixture root must start with 'a2sn-'")
    root.mkdir(parents=True, exist_ok=True)

    echo = EchoService()
    echo.start()
    with reserve_port() as ssh_socket, reserve_port() as daemon_socket:
        ssh_port = ssh_socket.getsockname()[1]
        daemon_port = daemon_socket.getsockname()[1]
    profile, config = build_fixture(root, ssh_port, echo.port)
    # The PM01-R1 matrix makes far more forward calls per minute than a person
    # would, and the daemon rate-limits per source/host (30 and 20 a minute by
    # default). This is an isolated fixture, so its own limits file raises them
    # — the limit itself is daemon behaviour and is left alone.
    (profile / "execution_limits.toml").write_text(
        "window_secs = 60\n"
        "default_source_per_minute = 400\n"
        "default_host_per_minute = 400\n"
        "default_tag_per_minute = 400\n")
    addr = f"127.0.0.1:{daemon_port}"
    token = "pm-fixture-token"
    (profile / "daemon.token").write_text(token)
    os.chmod(profile / "daemon.token", 0o600)

    shims = root / "bin"
    shims.mkdir(mode=0o700)
    stub = shims / "security"
    stub.write_text("#!/bin/sh\nexit 1\n")
    stub.chmod(0o700)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("AGENT2SSH_", "SSH_"))} | {
        "HOME": str(root / "home"),
        "CFFIXED_USER_HOME": str(root / "home"),
        "AGENT2SSH_CONFIG_DIR": str(profile),
        "AGENT2SSH_DAEMON_ADDR": addr,
        "AGENT2SSH_AUTO_UNLOCK": "0",
        "PATH": f"{shims}:{os.environ.get('PATH', os.defpath)}",
        "AGENT2SSH_NATIVE_SMOKE_ROOT": str(root),
    }

    log_path = root / "sshd.log"
    with log_path.open("w") as log:
        sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config],
                                env=env, stdout=log, stderr=subprocess.STDOUT,
                                start_new_session=True)
    daemon = None
    daemon_log = None
    try:
        wait_sshd(sshd, ssh_port, log_path)
        subprocess.run([app / "Contents" / "Helpers" / "agent2ssh", "known-hosts", "import",
                        "--path", str(root / "known_hosts")],
                       env=env, check=True, stdout=subprocess.DEVNULL)
        daemon_log = (root / "daemon.log").open("w")
        daemon = subprocess.Popen([app / "Contents" / "Helpers" / "agent2ssh-daemon"],
                                  env=env, stdout=daemon_log, stderr=daemon_log,
                                  start_new_session=True)
        wait_daemon(daemon, f"http://{addr}", profile)
        print(f"Fixture profile {profile}", flush=True)
        print(f"Daemon {addr}  sshd 127.0.0.1:{ssh_port}  echo 127.0.0.1:{echo.port}", flush=True)

        if args.check:
            check(f"http://{addr}", token, ssh_port, echo.port)
            check_edit_recovery(f"http://{addr}", token, echo.port)
            print("ALL CHECKS PASSED")
            return
        if args.tests:
            env["AGENT2SSH_NATIVE_CLI"] = str(app / "Contents" / "Helpers" / "agent2ssh")
            result = subprocess.run(
                ["swift", "test", "--package-path", str(PROJECT), "--filter", args.tests],
                env=env)
            if result.returncode != 0:
                raise SystemExit(result.returncode)
            print(f"LIVE SUITE {args.tests} PASSED")
            return
        if not args.ui:
            print("Nothing to do; pass --check, --tests or --ui", flush=True)
            return

        fixture_app = root / "Agent2SSH Native Fixture.app"
        if fixture_app.exists():
            shutil.rmtree(fixture_app)
        shutil.copytree(app, fixture_app, symlinks=True)
        subprocess.run(["/usr/libexec/PlistBuddy", "-c",
                        "Set :CFBundleIdentifier org.agent2ssh.native-fixture",
                        fixture_app / "Contents/Info.plist"], check=True)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", fixture_app], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", fixture_app], check=True)
        result = subprocess.run([fixture_app / "Contents" / "MacOS" / "Agent2SSHNative"], env=env)
        sys.exit(result.returncode)
    finally:
        for process in (daemon, sshd):
            if process and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        if daemon_log:
            daemon_log.close()


if __name__ == "__main__":
    main()
