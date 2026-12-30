#!/usr/bin/env python3
"""Run the macOS native console against an isolated, loopback-only OpenSSH and daemon."""
import argparse
import getpass
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import socket
from socketserver import StreamRequestHandler, ThreadingTCPServer
import select
import subprocess
import tempfile
import time
from urllib.error import URLError
from urllib.request import urlopen

PROJECT = Path(__file__).resolve().parents[1]
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"


def reserve_port():
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    return sock


def wait_sshd(process, port, log):
    for _ in range(80):
        if process.poll() is not None:
            raise RuntimeError(f"sshd failed: {log.read_text()}")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                return
        except OSError:
            time.sleep(0.05)
    raise RuntimeError("Timed out waiting for the isolated sshd")


def make_fixture(root, ssh_port, extended=False):
    user = getpass.getuser()
    profile = root / "profile"
    profile.mkdir(mode=0o700)
    for name in ("server", "client"):
        subprocess.run(
            ["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", root / name],
            check=True,
        )

    shell = root / "fixture-shell"
    shell.write_text(
        "#!/bin/sh\n"
        f"cd {shlex.quote(str(root))} || exit 1\n"
        f"export HOME={shlex.quote(str(root / 'home'))} LC_ALL=en_US.UTF-8 PS1='poc> '\n"
        "if [ -n \"${SSH_ORIGINAL_COMMAND:-}\" ]; then\n"
        '    exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"\n'
        "fi\n"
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
ForceCommand {shell}
""")
    host = {
        "name": "poc", "host": "127.0.0.1", "port": ssh_port,
        "user": user, "key_path": str(root / "client"),
    }
    hosts = [host]
    if extended:
        hosts.extend([host | {"name": "poc-b", "tags": ["secondary"]},
                      host | {"name": "poc-manual", "ai_allowed": False}])
    (profile / "hosts.json").write_text(json.dumps({"schema_version": 1, "hosts": hosts}))
    (profile / "approval_policies.toml").write_text("""[[policies]]
name = "Approve fixture marker commands"
hosts = ["poc"]
command_pattern = "echo A2S_POC_*"
requires_approval = true
ttl_secs = 8
""")
    host_public = (root / "server.pub").read_text().split()[:2]
    (root / "known_hosts").write_text(f"[127.0.0.1]:{ssh_port} {' '.join(host_public)}\n")
    return profile, config


def fixture_daemon(base_url, profile):
    try:
        with urlopen(f"{base_url}/health", timeout=0.5) as response:
            health = json.load(response)
        pid = health["pid"]
        # A listener could have won the bind race after our port reservation.
        # Check both the serving directory and our fixture record.
        recorded = int((profile / "daemon.pid").read_text().strip())
        if recorded == pid and Path(health["config_dir"]).resolve() == profile.resolve():
            return pid
    except (URLError, OSError, ValueError, KeyError):
        pass
    return None


def release(process, group=False):
    if process.poll() is not None:
        return
    send = (lambda sig: os.killpg(process.pid, sig)) if group else process.send_signal
    send(signal.SIGTERM)
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        send(signal.SIGKILL)
        process.wait(timeout=5)


def stop_fixture_daemon(pid):
    if not pid:
        return
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    for _ in range(60):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return
        time.sleep(0.1)
    raise RuntimeError("Timed out waiting for the fixture daemon to exit")


def fixture_environment(root, profile, addr):
    home = root / "home"
    home.mkdir(mode=0o700)
    # A successful unlock can write a wrap even when automatic reads are off.
    stub_bin = root / "bin"
    stub_bin.mkdir(mode=0o700)
    security = stub_bin / "security"
    security.write_text("#!/bin/sh\nexit 1\n")
    security.chmod(0o700)
    env = {k: v for k, v in os.environ.items() if not k.startswith("AGENT2SSH_")} | {
        "HOME": str(home),
        "CFFIXED_USER_HOME": str(home),
        "AGENT2SSH_CONFIG_DIR": str(profile),
        "AGENT2SSH_DAEMON_ADDR": addr,
        "AGENT2SSH_AUTO_UNLOCK": "0",
        "PATH": f"{stub_bin}:{os.environ.get('PATH', os.defpath)}",
    }
    for key in ("SSH_AUTH_SOCK", "SSH_AGENT_PID"):
        env.pop(key, None)
    return env


def first_launch(app):
    """Start the extracted app with no profile, preinstalled CLI or daemon."""
    helpers = app / "Contents/Helpers"
    executable = helpers / "agent2ssh-daemon"
    if not os.access(executable, os.X_OK):
        raise RuntimeError(f"Missing or non-executable bundled daemon: {executable}")
    with tempfile.TemporaryDirectory(prefix="a2s-first-", dir="/private/tmp") as scratch:
        root = Path(scratch)
        profile = root / "home/.agent2ssh"
        with reserve_port() as port:
            address = f"127.0.0.1:{port.getsockname()[1]}"
        env = fixture_environment(root, profile, address)
        env["PATH"] = f"{root / 'bin'}:/usr/bin:/bin:/usr/sbin:/sbin"
        if profile.exists():
            raise RuntimeError("First-launch profile must not exist")
        app_process = subprocess.Popen([app / "Contents/MacOS/Agent2SSHNative"], env=env,
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        pid = None
        try:
            deadline = time.monotonic() + 25
            while time.monotonic() < deadline:
                if app_process.poll() is not None:
                    raise RuntimeError("Native app exited before starting its daemon")
                pid = fixture_daemon(f"http://{address}", profile)
                if pid:
                    break
                time.sleep(0.1)
            if not pid:
                raise RuntimeError("Native app did not start its bundled daemon on a fresh profile")
            path = subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "comm="], text=True)
            if Path(path.strip()).resolve() != executable.resolve():
                raise RuntimeError("Native app started a daemon outside the application bundle")
            if profile.stat().st_mode & 0o777 != 0o700:
                raise RuntimeError("New daemon profile should be private")
            print("PASS native first launch: missing profile, bundled daemon and matching health")
        finally:
            release(app_process)
            stop_fixture_daemon(pid or fixture_daemon(f"http://{address}", profile))


class FaultProxy(ThreadingTCPServer):
    """Close one response after the real daemon processes it, and interrupt only SSE."""
    daemon_threads = True

    def __init__(self, port, root):
        super().__init__(("127.0.0.1", 0), FaultConnection)
        self.port = port
        self.root = root


class FaultConnection(StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(30)
        first = self.rfile.readline(65536)
        parts = first.split()
        if len(parts) != 3:
            return
        method, path, _ = parts
        lines = []
        size = 0
        while line := self.rfile.readline(65536):
            if line == b"\r\n":
                break
            name, _, value = line.partition(b":")
            if name.lower() == b"content-length":
                size = int(value)
            if name.lower() != b"connection":
                lines.append(line)
        if path == b"/health" and (self.server.root / "foreign-listener").exists():
            self.connection.sendall(b"HTTP/1.1 418 Fixture listener\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        with socket.create_connection(("127.0.0.1", self.server.port), timeout=5) as upstream:
            upstream.sendall(first + b"".join(lines) + b"Connection: close\r\n\r\n" + self.rfile.read(size))
            if path == b"/health" and (self.server.root / "old-version").exists():
                with upstream.makefile("rb") as response:
                    reply = response.read()
                # A real /health response has a JSON body and Content-Length.
                # Keep the old-daemon case independent of the current build.
                headers, _, payload = reply.partition(b"\r\n\r\n")
                health = json.loads(payload)
                health["version"] = "0.5.9"
                payload = json.dumps(health, separators=(",", ":")).encode()
                lines = [line for line in headers.split(b"\r\n")
                         if not line.lower().startswith(b"content-length:")]
                lines.append(f"Content-Length: {len(payload)}".encode())
                self.connection.sendall(b"\r\n".join(lines) + b"\r\n\r\n" + payload)
                return
            if method == b"POST" and path == b"/gate/pause":
                with (self.server.root / "gate-requests").open("ab") as log:
                    log.write(b"pause\n")
                if (self.server.root / "drop-gate-reply").exists():
                    reply = upstream.recv(8192)
                    if reply.startswith(b"HTTP/1.1 200 "):
                        (self.server.root / "dropped-gate-reply").touch()
                    return
            if method == b"PUT" and path == b"/hosts":
                with (self.server.root / "host-writes").open("ab") as log:
                    log.write(b"put\n")
                if (self.server.root / "drop-host-reply").exists():
                    reply = upstream.recv(8192)
                    if reply.startswith(b"HTTP/1.1 200 "):
                        (self.server.root / "dropped-host-reply").touch()
                    return
            fault = {
                (b"POST", b"/keys/generate"): "key-generate",
                (b"POST", b"/keys/import"): "key-import",
                (b"DELETE", b"/keys/by-name/lost-generated"): "key-delete",
                (b"POST", b"/secrets/change-password"): "master-change",
                (b"PUT", b"/passphrase-cache/poc"): "cache-put",
                (b"DELETE", b"/passphrase-cache/poc"): "cache-evict",
                (b"DELETE", b"/passphrase-cache"): "cache-clear",
            }.get((method, path))
            if fault:
                with (self.server.root / f"{fault}-requests").open("ab") as log:
                    log.write(b"write\n")
                if (self.server.root / f"drop-{fault}").exists():
                    with upstream.makefile("rb") as response:
                        if response.readline().startswith(b"HTTP/1.1 200 "):
                            (self.server.root / f"dropped-{fault}").touch()
                    return
            while True:
                if path == b"/events/stream" and (self.server.root / "hold-events").exists():
                    return
                if not select.select([upstream], [], [], .1)[0]:
                    continue
                chunk = upstream.recv(65536)
                if not chunk:
                    return
                try:
                    self.connection.sendall(chunk)
                except (ConnectionError, TimeoutError):
                    return


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--ui", action="store_true", help="launch the app for interactive testing")
    mode.add_argument("--faults", action="store_true", help="interrupt SSE and drop a successful response")
    mode.add_argument("--first-launch", action="store_true", help="verify startup with no profile or preinstalled helpers")
    args = parser.parse_args()
    app = args.app.resolve()
    cli = app / "Contents" / "Helpers" / "agent2ssh"
    if not cli.is_file():
        parser.error("Build the native app with scripts/build-app.sh first.")
    if args.first_launch:
        first_launch(app)
        return

    # Short, canonical path for the daemon's macOS IPC socket and profile checks.
    with tempfile.TemporaryDirectory(prefix="a2sn-", dir="/private/tmp") as scratch:
        root = Path(scratch)
        with reserve_port() as ssh_socket, reserve_port() as daemon_socket:
            ssh_port = ssh_socket.getsockname()[1]
            daemon_port = daemon_socket.getsockname()[1]
            profile, config = make_fixture(root, ssh_port, extended=args.ui or args.faults)
        addr = f"127.0.0.1:{daemon_port}"
        env = fixture_environment(root, profile, addr)
        env["AGENT2SSH_NATIVE_SMOKE_ROOT"] = str(root)
        log = root / "sshd.log"
        with log.open("w") as output:
            sshd = subprocess.Popen(
                ["/usr/sbin/sshd", "-D", "-e", "-f", config],
                env=env, stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
            )
        daemon = None
        relay = None
        try:
            wait_sshd(sshd, ssh_port, log)
            subprocess.run(
                [cli, "known-hosts", "import", "--path", root / "known_hosts"],
                env=env, check=True, stdout=subprocess.DEVNULL,
            )
            if args.faults:
                import threading
                executable = app / "Contents" / "Helpers" / "agent2ssh-daemon"
                with (root / "daemon.log").open("w") as daemon_log:
                    daemon = subprocess.Popen([executable], env=env, stdout=daemon_log, stderr=daemon_log)
                for _ in range(100):
                    if fixture_daemon(f"http://{addr}", profile):
                        break
                    if daemon.poll() is not None:
                        raise RuntimeError("Fixture daemon exited before becoming ready")
                    time.sleep(.05)
                else:
                    raise RuntimeError("Fixture daemon did not become ready")
                relay = FaultProxy(daemon_port, root)
                threading.Thread(target=relay.serve_forever, daemon=True).start()
                env["AGENT2SSH_DAEMON_ADDR"] = f"127.0.0.1:{relay.server_address[1]}"
                env["AGENT2SSH_NATIVE_SMOKE_ORIGIN"] = f"http://{addr}"
            if args.ui:
                env.pop("AGENT2SSH_NATIVE_CLI", None)
                fixture_app = root / "Agent2SSH Native Fixture.app"
                shutil.copytree(app, fixture_app, symlinks=True)
                subprocess.run(["/usr/libexec/PlistBuddy", "-c", "Set :CFBundleIdentifier org.agent2ssh.native-fixture",
                                fixture_app / "Contents/Info.plist"], check=True)
                subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", fixture_app], check=True)
                subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", fixture_app], check=True)
                print(f"Fixture profile {profile}, daemon address {addr}", flush=True)
                result = subprocess.run([fixture_app / "Contents/MacOS/Agent2SSHNative"], env=env)
            else:
                env["AGENT2SSH_NATIVE_CLI"] = str(cli)
                result = subprocess.run(
                    ["swift", "test", "--package-path", PROJECT, "--filter", "ReviewSmoke" if args.faults else "NativeSmoke"],
                    env=env,
                )
            if result.returncode != 0:
                raise SystemExit(result.returncode)
            if not fixture_daemon(f"http://{addr}", profile):
                raise RuntimeError("The fixture daemon should still be healthy after the client exits")
        finally:
            if relay:
                relay.shutdown()
                relay.server_close()
            if daemon:
                release(daemon)
            try:
                stop_fixture_daemon(fixture_daemon(f"http://{addr}", profile))
            finally:
                release(sshd, group=True)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
