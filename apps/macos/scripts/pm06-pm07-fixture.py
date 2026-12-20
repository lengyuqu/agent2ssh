#!/usr/bin/env python3
"""PM06 / PM07 isolated fixture: a real daemon, a real loopback OpenSSH with a
real SFTP subsystem, and a rate-limited relay in front of it so an interruption
is deterministic instead of a race against the user's click.

`--check` exercises the daemon contract over HTTP (a precondition, never the
acceptance itself). `--live` additionally runs `PM06PM07LiveTests`, which drives
the **real client model** (`Workspace` → `TerminalSession` → `TerminalFiles`)
against this fixture and writes the evidence JSON plus screenshots.

Nothing here touches the user's daemon, config directory, hosts or credentials:
every path lives under a `a2s-pm67-` temporary directory, the key is
throwaway, and `security` is stubbed out so no Keychain item is read.
"""
import argparse
import getpass
import hashlib
import json
import os
from pathlib import Path
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen
from uuid import uuid4

PROJECT = Path(__file__).resolve().parents[1]
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"

# 20 MiB at roughly 3–4 MiB/s through the relay: long enough to cancel at a
# non-zero offset, short enough to keep the whole matrix under a minute.
TRANSFER_BYTES = 20 * 1024 * 1024
PREVIEW_LIMIT = 1024 * 1024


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


class Relay:
    """A TCP relay that can throttle, so a cancel lands mid-copy on purpose."""

    def __init__(self, target, delay=0.004):
        self.target = target
        self.delay = delay
        self.slow = threading.Event()
        self.count = 0
        self.server = socket.socket()
        self.server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.server.bind(("127.0.0.1", 0))
        self.server.listen(64)
        self.port = self.server.getsockname()[1]
        self.thread = threading.Thread(target=self.serve, daemon=True)

    def start(self):
        self.thread.start()
        return self

    def serve(self):
        while True:
            try:
                client, _ = self.server.accept()
            except OSError:
                return
            self.count += 1
            threading.Thread(target=self.handle, args=(client,), daemon=True).start()

    def handle(self, client):
        try:
            upstream = socket.create_connection(("127.0.0.1", self.target))
        except OSError:
            client.close()
            return

        def pump(source, sink):
            try:
                while data := source.recv(16_384):
                    if self.slow.is_set():
                        time.sleep(self.delay)
                    sink.sendall(data)
            except OSError:
                pass
            finally:
                try:
                    sink.shutdown(socket.SHUT_WR)
                except OSError:
                    pass

        back = threading.Thread(target=pump, args=(client, upstream), daemon=True)
        back.start()
        pump(upstream, client)
        back.join(timeout=2)
        client.close()
        upstream.close()

    def close(self):
        try:
            self.server.close()
        except OSError:
            pass


def build_remote_tree(remote):
    """Every file the PM06 acceptance calls out, with its own reason to exist."""
    remote.mkdir(parents=True)
    (remote / "中文 文件.txt").write_text(
        "第一行：中文内容预览\nsecond line: ASCII stays aligned\n第三行\t制表符\n",
        encoding="utf-8")
    (remote / "带 空格 和 '引号'.txt").write_text("quoted path content\n", encoding="utf-8")
    (remote / "empty.txt").write_bytes(b"")
    (remote / "medium-200k.txt").write_text(
        "\n".join(f"line {index:05d}: 200 KiB 中文内容 stays byte-identical" for index in range(5_000)),
        encoding="utf-8")
    # Exactly the cap, and one byte over it.
    (remote / "exactly-1mib.txt").write_bytes(b"a" * PREVIEW_LIMIT)
    (remote / "over-2mib.txt").write_bytes(b"b" * (2 * 1024 * 1024))
    (remote / "binary.bin").write_bytes(bytes(range(256)) * 4)
    # Valid Latin-1: not UTF-8, so it must not be shown as text.
    (remote / "latin1.txt").write_bytes("café au lait\n".encode("latin-1"))
    (remote / "subdir").mkdir()
    (remote / "subdir" / "nested.txt").write_text("nested\n", encoding="utf-8")
    os.symlink(remote / "中文 文件.txt", remote / "link-to-text")
    (remote / "no-permission.txt").write_text("must not be readable\n", encoding="utf-8")
    (remote / "no-permission.txt").chmod(0o000)
    # A regular file the client will ask about after it is gone.
    (remote / "will-be-deleted.txt").write_text("here for now\n", encoding="utf-8")
    os.mkfifo(remote / "a-fifo")


def make_fixture(root, env, app):
    user = getpass.getuser()
    profile = root / "profile"
    profile.mkdir(mode=0o700)
    for name in ("server", "client"):
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", root / name], check=True)

    home = root / "home"
    home.mkdir(mode=0o700)
    remote = root / "remote"
    build_remote_tree(remote)

    log_path = root / "sshd.log"
    log = log_path.open("wb")
    port_socket = reserve_port()
    ssh_port = port_socket.getsockname()[1]
    port_socket.close()

    shell = root / "fixture-shell"
    shell.write_text(
        "#!/bin/sh\n"
        f"cd {shlex.quote(str(remote))} || exit 1\n"
        f"export HOME={shlex.quote(str(home))} LC_ALL=en_US.UTF-8 PS1='pm67> '\n"
        'if [ -n "${SSH_ORIGINAL_COMMAND:-}" ]; then\n'
        f"  exec /usr/libexec/sftp-server -d {shlex.quote(str(remote))}\n"
        "fi\n"
        # OSC 7 so the pane header and the "terminal directory" button have a
        # real directory to report.
        f"printf '\\033]7;file://fixture{remote}\\007'\n"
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
AllowTcpForwarding no
X11Forwarding no
SetEnv ZDOTDIR={root} ENV=/dev/null
Subsystem sftp /usr/libexec/sftp-server -d {remote}
ForceCommand {shell}
""")
    sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", str(config)],
                            env=env, stdout=log, stderr=log, start_new_session=True)
    wait_sshd(sshd, ssh_port, log_path)

    # Throttle from the start: a 20 MiB copy then takes seconds, so a cancel
    # lands mid-transfer on purpose instead of racing the user's click.
    relay = Relay(ssh_port).start()
    relay.slow.set()

    host = {"name": "alpha", "host": "127.0.0.1", "port": relay.port,
            "user": user, "key_path": str(root / "client")}
    # A second target so "switched to another host mid-preview" is a real
    # switch and not a rename of the same connection.
    second = dict(host, name="beta")
    (profile / "hosts.json").write_text(json.dumps(
        {"schema_version": 1, "hosts": [host, second]}))
    # This fixture issues many operations per minute on purpose.
    (profile / "execution_limits.toml").write_text(
        "default_source_per_minute = 200\ndefault_host_per_minute = 200\n")

    public = (root / "server.pub").read_text().split()[:2]
    (root / "known_hosts").write_text(f"[127.0.0.1]:{ssh_port} {' '.join(public)}\n")
    return profile, remote, relay, sshd, ssh_port


class Fixture:
    def __init__(self, app, root=None):
        self.app = Path(app).resolve()
        self.root = Path(root or tempfile.mkdtemp(prefix="a2s-pm67-", dir="/private/tmp"))
        if not self.root.name.startswith("a2s-pm67-"):
            sys.exit("The fixture root must start with 'a2s-pm67-'")
        self.root.mkdir(parents=True, exist_ok=True)

    def __enter__(self):
        root = self.root
        shims = root / "bin"
        shims.mkdir(mode=0o700)
        stub = shims / "security"
        stub.write_text("#!/bin/sh\nexit 1\n")
        stub.chmod(0o700)
        tmp = root / "tmp"
        tmp.mkdir(mode=0o700)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("AGENT2SSH_", "SSH_"))}
        env.update(HOME=str(root / "home"), CFFIXED_USER_HOME=str(root / "home"),
                   TMPDIR=str(tmp), AGENT2SSH_AUTO_UNLOCK="0",
                   PATH=f"{shims}:{env.get('PATH', os.defpath)}")
        self.env = env
        self.profile, self.remote, self.relay, self.sshd, self.ssh_port = make_fixture(root, env, self.app)
        with reserve_port() as daemon_socket:
            self.addr = f"127.0.0.1:{daemon_socket.getsockname()[1]}"
        env["AGENT2SSH_DAEMON_ADDR"] = self.addr
        env["AGENT2SSH_CONFIG_DIR"] = str(self.profile)
        env["AGENT2SSH_PM67_ROOT"] = str(root)
        env["AGENT2SSH_NATIVE_CLI"] = str(self.app / "Contents/Helpers/agent2ssh")

        subprocess.run([self.app / "Contents/Helpers/agent2ssh", "known-hosts", "import",
                        "--path", str(root / "known_hosts")],
                       env=env, check=True, stdout=subprocess.DEVNULL)
        self.log = (root / "daemon.log").open("wb")
        self.daemon = subprocess.Popen([self.app / "Contents/Helpers/agent2ssh-daemon"],
                                       env=env, stdout=self.log, stderr=self.log,
                                       start_new_session=True)
        self.health = wait_daemon(self.daemon, f"http://{self.addr}", self.profile)
        (root / "fixture.json").write_text(json.dumps({
            "root": str(root), "profile": str(self.profile), "remote": str(self.remote),
            "addr": self.addr, "ssh_port": self.ssh_port, "relay_port": self.relay.port,
            "capabilities": self.health.get("capabilities", []),
            "transfer_bytes": TRANSFER_BYTES, "preview_limit": PREVIEW_LIMIT,
        }, indent=2))
        return self

    def __exit__(self, *exc):
        for process in (self.daemon, self.sshd):
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        self.relay.close()
        self.log.close()
        return False

    # ── HTTP helpers (contract checks only; never the acceptance itself) ──
    def request(self, path, payload=None):
        data = None if payload is None else json.dumps(payload).encode()
        token = (self.profile / "daemon.token").read_text().strip()
        request = Request(f"http://{self.addr}{path}", data=data, headers={
            "Authorization": f"Bearer {token}", "Content-Type": "application/json"})
        with urlopen(request, timeout=120) as response:
            return json.load(response)

    def status(self, path, payload=None):
        try:
            self.request(path, payload)
        except HTTPError as error:
            return error.code, error.read().decode()
        return 200, ""


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def check_contract(fixture):
    """Daemon-level preconditions. Passing these proves the contract exists; it
    proves nothing about the client, which is what `--live` is for."""
    caps = fixture.health.get("capabilities", [])
    assert "sftp.terminal.read" in caps, caps
    assert "sftp.terminal.resume" in caps, caps
    print(f"PASS capabilities declare read and resume ({len(caps)} total)", flush=True)

    health_before = fixture.health["pid"]
    assert health_before == int((fixture.profile / "daemon.pid").read_text().strip())
    print(f"PASS daemon pid {health_before} matches its pid record", flush=True)


def run_live(fixture, evidence, render):
    env = dict(fixture.env)
    if evidence:
        evidence.mkdir(parents=True, exist_ok=True)
        env["AGENT2SSH_PM67_EVIDENCE"] = str(evidence.resolve())
    if render:
        render.mkdir(parents=True, exist_ok=True)
        env["AGENT2SSH_PM67_RENDER"] = str(render.resolve())
    command = ["swift", "test", "--package-path", str(PROJECT), "--disable-automatic-resolution",
               "--filter", "PM06PM07LiveTests"]
    print(f"Running {' '.join(command)}", flush=True)
    return subprocess.run(command, env=env, cwd=str(PROJECT)).returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--check", action="store_true", help="daemon contract preconditions")
    parser.add_argument("--live", action="store_true", help="run the real client-model suite")
    parser.add_argument("--evidence", type=Path, help="write evidence JSON here")
    parser.add_argument("--render", type=Path, help="write window screenshots here")
    parser.add_argument("--scratch", help="fixture root (must start with a2s-pm67-)")
    args = parser.parse_args()

    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    if not (args.check or args.live):
        parser.error("choose --check and/or --live")

    with Fixture(app, args.scratch) as fixture:
        print(f"Fixture {fixture.root}", flush=True)
        print(f"Daemon {fixture.addr}  sshd 127.0.0.1:{fixture.ssh_port} "
              f"(relay {fixture.relay.port})", flush=True)
        print(f"SFTP root {fixture.remote}", flush=True)
        if args.check:
            check_contract(fixture)
        if args.live:
            code = run_live(fixture, args.evidence, args.render)
            if code != 0:
                sys.exit(code)


if __name__ == "__main__":
    main()
