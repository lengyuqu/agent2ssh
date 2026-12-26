#!/usr/bin/env python3
"""F27 real-GUI local and remote text editor verification against two isolated OpenSSH servers.

Isolated fixture (no user config, no Keychain, no user daemon):
- two throwaway sshd instances on high loopback ports, `internal-sftp -d <root>`;
- one daemon from the candidate bundle, reached through a transparent TCP proxy
  that only special-cases `POST /sftp/write` (hold reply, drop reply after write,
  or TCP RST before forwarding) and records exact write-request counts;
- a re-signed isolated copy of the candidate app (bundle id changed on the copy
  only; candidate APP untouched), launched with isolated HOME/CFFIXED_USER_HOME
  and AGENT2SSH_CONFIG_DIR, driven over Accessibility by `f27-editor-ui.swift`.

This script acquires `ui.lock` itself under `--lock-root` (mkdir atomic, writes
owner role/PID/time, releases only its own lock). Do not wrap it in an outer
lock for the same directory.
"""
import argparse
import base64
import getpass
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
from urllib.request import urlopen

SCRIPT_DIR = Path(__file__).resolve().parent
PROJECT = SCRIPT_DIR.parent
REPO = PROJECT.parent.parent
DEFAULT_LOCK_ROOT = Path("/Users/yuqu/Vbercodeing/agent2ssh-mac2-handoff")


def screen_locked():
    out = subprocess.check_output(
        ["ioreg", "-n", "Root", "-d", "1", "-a"], text=True, stderr=subprocess.DEVNULL
    )
    return "<key>IOConsoleLocked</key>\n\t<true/>" in out or \
        "<key>CGSSessionScreenIsLocked</key>\n\t\t\t<true/>" in out


class UILock:
    def __init__(self, lock_root, role="F27", wait_seconds=1200):
        self.path = Path(lock_root) / "ui.lock"
        self.role = role
        self.wait_seconds = wait_seconds
        self.acquired = False

    def acquire(self):
        deadline = time.time() + self.wait_seconds
        waited = 0
        while True:
            try:
                os.mkdir(self.path)
                break
            except FileExistsError:
                owner = (self.path / "owner")
                text = owner.read_text().strip() if owner.exists() else ""
                if waited % 15 == 0:
                    print(f"waiting for ui.lock ({text})", flush=True)
                if time.time() >= deadline:
                    raise RuntimeError(f"timed out waiting for ui.lock ({text})")
                time.sleep(1)
                waited += 1
        (self.path / "owner").write_text(
            f"{os.getpid()} {socket.gethostname()} {self.role} "
            f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}\n"
        )
        self.acquired = True

    def release(self):
        if not self.acquired:
            return
        owner = self.path / "owner"
        try:
            text = owner.read_text().strip() if owner.exists() else ""
            if text.split() and text.split()[0] == str(os.getpid()):
                owner.unlink()
                self.path.rmdir()
        except OSError:
            pass
        self.acquired = False


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def sha256(data):
    return hashlib.sha256(data).hexdigest()


class WriteProxy:
    """Transparent TCP relay except for first-request `POST /sftp/write`."""

    def __init__(self, listen_port, daemon_port, control_path, stats_path, log_path):
        self.listen_port = listen_port
        self.daemon_port = daemon_port
        self.control_path = Path(control_path)
        self.stats_path = Path(stats_path)
        self.log_path = Path(log_path)
        self.lock = threading.Lock()
        self.stats = {"clientWrites": 0, "forwardedWrites": 0}
        self.stop_flag = threading.Event()
        self._write_stats()
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", listen_port))
        self.sock.listen(64)
        self.thread = threading.Thread(target=self._accept_loop, daemon=True)

    def start(self):
        self.thread.start()

    def stop(self):
        self.stop_flag.set()
        try:
            self.sock.close()
        except OSError:
            pass

    def _log(self, msg):
        with self.lock:
            with self.log_path.open("a") as handle:
                handle.write(f"{time.strftime('%H:%M:%S')} {msg}\n")

    def _write_stats(self):
        tmp = self.stats_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.stats))
        os.replace(tmp, self.stats_path)

    def _accept_loop(self):
        while not self.stop_flag.is_set():
            try:
                client, _ = self.sock.accept()
            except OSError:
                break
            t = threading.Thread(target=self._handle, args=(client,), daemon=True)
            t.start()

    def _handle(self, client):
        try:
            while True:
                client.settimeout(30)
                buf = b""
                while b"\r\n\r\n" not in buf and len(buf) < 65536:
                    chunk = client.recv(4096)
                    if not chunk:
                        break
                    buf += chunk
                if not buf:
                    return
                header_end = buf.find(b"\r\n\r\n")
                if header_end < 0:
                    return
                headers = buf[:header_end].decode("latin1")
                lines = headers.split("\r\n")
                first_line = lines[0] if lines else ""
                lowered_headers = headers.lower()
                # WebSocket upgrade or SSE stream: raw bidirectional tunnel until close.
                if "upgrade: websocket" in lowered_headers or first_line.startswith("GET /events/stream"):
                    self._relay(client, buf)
                    return
                content_length = 0
                for line in lines[1:]:
                    if line.lower().startswith("content-length:"):
                        content_length = int(line.split(":", 1)[1].strip())
                total_needed = header_end + 4 + content_length
                while len(buf) < total_needed:
                    chunk = client.recv(min(65536, total_needed - len(buf)))
                    if not chunk:
                        break
                    buf += chunk
                # Force Connection: close on upstream request so response read-to-EOF is exact.
                out_lines = []
                for line in lines:
                    if line.lower().startswith("connection:"):
                        continue
                    out_lines.append(line)
                out_lines.append("Connection: close")
                header_part = buf[:header_end]
                body_part = buf[header_end + 4:total_needed]
                raw_lines = header_part.decode("latin1").split("\r\n")
                clean_lines = [l for l in raw_lines if not l.lower().startswith("connection:")] + ["Connection: close"]
                upstream_req = ("\r\n".join(clean_lines) + "\r\n\r\n").encode("latin1") + body_part

                is_write = first_line.startswith("POST /sftp/write ")
                mode = "passthrough"
                if is_write:
                    with self.lock:
                        self.stats["clientWrites"] += 1
                        self._write_stats()
                    control = {"mode": "passthrough", "holdSeconds": 2.5}
                    try:
                        control.update(json.loads(self.control_path.read_text()))
                    except Exception:
                        pass
                    mode = control.get("mode", "passthrough")
                    self._log(f"write request seen, mode={mode}, bytes={content_length}, path={first_line}")
                    if mode == "reset_before_forward":
                        self._log("reset_before_forward: RST to client, not forwarding to daemon")
                        client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                        try:
                            client.close()
                        except OSError:
                            pass
                        return

                upstream = socket.create_connection(("127.0.0.1", self.daemon_port), timeout=10)
                try:
                    upstream.sendall(upstream_req)
                    if is_write:
                        with self.lock:
                            self.stats["forwardedWrites"] += 1
                            self._write_stats()
                    upstream.settimeout(120)
                    response = b""
                    while True:
                        chunk = upstream.recv(65536)
                        if not chunk:
                            break
                        response += chunk
                finally:
                    upstream.close()

                if is_write and mode == "drop_after_forward":
                    self._log("drop_after_forward: write forwarded and completed, dropping reply")
                    return
                if is_write and mode == "hold_reply":
                    hold = float(control.get("holdSeconds", 3.0))
                    self._log(f"hold_reply: sleeping {hold}s before delivering reply")
                    time.sleep(hold)
                client.sendall(response)
                # Close client side so any follow-up request arrives on a fresh socket handled above.
                client.close()
                return
        except Exception as exc:
            self._log(f"handler error: {exc}")
        finally:
            try:
                client.close()
            except OSError:
                pass

    def _relay(self, client, initial):
        upstream = socket.create_connection(("127.0.0.1", self.daemon_port), timeout=10)
        try:
            if initial:
                upstream.sendall(initial)
            client.settimeout(None)
            upstream.settimeout(None)
            socks = [client, upstream]
            while True:
                ready, _, _ = select.select(socks, [], [], 300)
                if not ready:
                    return
                for src in ready:
                    data = src.recv(65536)
                    if not data:
                        return
                    dst = upstream if src is client else client
                    dst.sendall(data)
        finally:
            try:
                upstream.close()
            except OSError:
                pass


class Sshd:
    def __init__(self, root, user, port, files, shared_client=None):
        self.root = root
        self.served = root / "served"
        self.served.mkdir(parents=True, mode=0o755)
        self.port = port
        self.key_path = root / "client_key"
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(root / "host_key")],
                       capture_output=True, text=True, check=True)
        if shared_client is None:
            subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(root / "client_key")],
                           capture_output=True, text=True, check=True)
            self.key_path = root / "client_key"
            shared_client = (self.key_path, (root / "client_key.pub").read_text())
        else:
            self.key_path = shared_client[0]
        (root / "authorized_keys").write_text(shared_client[1])
        self.host_pub = (root / "host_key.pub").read_text().strip()

        for rel, content, mode in files:
            target = self.served / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(content)
            os.chmod(target, mode)
        # protected dir becomes 0555 AFTER file creation.
        if (self.served / "readonly_dir").exists():
            os.chmod(self.served / "readonly_dir", 0o555)

        self.config = root / "sshd_config"
        self.config.write_text(f"""Port {port}
ListenAddress 127.0.0.1
HostKey {root / 'host_key'}
PidFile {root / 'sshd.pid'}
AuthorizedKeysFile {root / 'authorized_keys'}
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PermitRootLogin yes
PermitUserRC no
AllowUsers {user}
AllowAgentForwarding no
AllowTcpForwarding no
X11Forwarding no
Subsystem sftp internal-sftp -d {self.served}
""")
        self.log_path = root / "sshd.log"
        self.log_handle = self.log_path.open("w")
        self.process = subprocess.Popen(
            ["/usr/sbin/sshd", "-D", "-e", "-f", str(self.config)],
            stdout=self.log_handle, stderr=subprocess.STDOUT, start_new_session=True,
        )
        self._wait_ready()

    def _wait_ready(self):
        deadline = time.time() + 15
        while time.time() < deadline:
            if self.process.poll() is not None:
                raise RuntimeError(f"sshd failed on {self.port}: {self.log_path.read_text()}")
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=0.3) as s:
                    if s.recv(32).startswith(b"SSH-"):
                        return
            except OSError:
                pass
            time.sleep(0.1)
        raise RuntimeError(f"sshd on {self.port} not ready: {self.log_path.read_text()}")

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=5)
        self.log_handle.close()


def sha_file(path):
    return sha256(Path(path).read_bytes()) if Path(path).exists() else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True)
    parser.add_argument("--evidence", required=True)
    parser.add_argument("--lock-root", type=Path, default=DEFAULT_LOCK_ROOT)
    parser.add_argument("--wait-lock", type=float, default=1500)
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--ui-script", help="override UI driver Swift script path (diagnostics)")
    args = parser.parse_args()

    app = Path(args.app).resolve()
    evidence = Path(args.evidence).resolve()
    evidence.mkdir(parents=True, exist_ok=True)

    if screen_locked():
        (evidence / "ui-blocked.json").write_text(json.dumps(
            {"screen_locked": True, "reason": "macOS screen is locked; real foreground GUI not attempted"}
        ))
        print("UI BLOCKED: screen locked")
        sys.exit(3)

    lock = UILock(args.lock_root, role="F27", wait_seconds=args.wait_lock)
    lock.acquire()
    print(f"acquired ui.lock at {lock.path}", flush=True)

    user = getpass.getuser()
    root = Path(f"/private/tmp/f27g-{os.urandom(4).hex()}")
    root.mkdir(parents=True, mode=0o700)
    profile = root / "profile"
    profile.mkdir(mode=0o700)
    home = root / "home"
    home.mkdir(mode=0o700)
    (home / ".ssh").mkdir(mode=0o700)
    shims = root / "bin"
    shims.mkdir(mode=0o700)
    sec_stub = shims / "security"
    sec_stub.write_text("#!/bin/sh\nexit 1\n")
    sec_stub.chmod(0o700)

    bom_crlf = b"\xef\xbb\xbf" + "第一行中文\r\n第二行 🚀\t制表\r\n".encode("utf-8")
    a_files = [
        ("normal.txt", bom_crlf, 0o640),
        ("empty_start.txt", b"to be cleared\n", 0o644),
        ("near_limit.txt", b"x" * (5 * 1024 * 1024 - 4096 - 1) + b"\n", 0o644),
        ("over_limit.txt", b"x" * (5 * 1024 * 1024 + 1024), 0o644),
        ("binary.dat", b"bin\x00ary\x00data", 0o644),
        ("latin1.txt", b"caf\xe9 latin1\n", 0o644),
        ("readonly_dir/protected.txt", b"protected original\n", 0o644),
        ("conflict.txt", b"line A\nbase\n", 0o644),
        ("deleted.txt", b"will be deleted\n", 0o644),
        ("shared_host.txt", b"HOST_A_SHARED_ORIGINAL\n", 0o644),
        ("approval-deny.txt", b"approval deny original\n", 0o644),
        ("approval-switch.txt", b"server A approval switch\n", 0o644),
        ("lost.txt", b"lost original\n", 0o644),
        ("reset_conn.txt", b"reset original\n", 0o644),
        ("inflight.txt", b"inflight original\n", 0o644),
        ("cross_item.txt", b"CROSS_SOURCE_FROM_A\n", 0o644),
        ("sort_dir/sort_a.txt", b"a" * 300, 0o644),
        ("sort_dir/sort_b.txt", b"b" * 20, 0o644),
        ("sort_dir/sort_c.txt", b"c" * 100, 0o644),
    ]
    b_files = [
        ("normal.txt", b"HOST_B_DIFFERENT\n", 0o644),
        ("shared_host.txt", b"HOST_B_SHARED_ORIGINAL\n", 0o644),
        ("approval-switch.txt", b"server B approval switch\n", 0o644),
    ]
    local_dir = root / "ui-local"
    local_dir.mkdir()
    local_text = local_dir / "normal.txt"
    local_text.write_bytes(b"\xef\xbb\xbfLOCAL ORIGINAL\r\n")
    local_text.chmod(0o640)
    (local_dir / "p1.txt").write_text("parallel payload ONE\n")
    (local_dir / "p2.txt").write_text("parallel payload TWO\n")
    local_down = root / "ui-local-down"
    local_down.mkdir()
    (root / "servedA-parallel_in").mkdir()
    ui_remote_in = root / "servedA-parallel_in"

    sshd_a = None
    sshd_b = None
    daemon = None
    app_process = None
    proxy = None
    daemon_log_handle = None
    app_log_handle = None
    results_doc = {"failed": 1, "results": []}
    try:
        shared_key = root / "shared_client_key"
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(shared_key)],
                       check=True, capture_output=True)
        shared_client = (shared_key, (root / "shared_client_key.pub").read_text())
        sshd_a = Sshd(root / "sshdA", user, free_port(), a_files, shared_client=shared_client)
        sshd_b = Sshd(root / "sshdB", user, free_port(), b_files, shared_client=shared_client)

        # Put parallel_in inside servedA so internal-sftp sees it at the same path.
        (root / "servedA-parallel_in").rmdir()
        ui_remote_in = sshd_a.served / "parallel_in"
        ui_remote_in.mkdir()

        hosts = [
            {"name": "poc", "host": "127.0.0.1", "port": sshd_a.port, "user": user, "key_path": str(shared_client[0])},
            {"name": "poc-b", "host": "127.0.0.1", "port": sshd_b.port, "user": user, "key_path": str(shared_client[0])},
        ]
        original_hosts_json = json.dumps({"schema_version": 1, "hosts": hosts}, indent=2).encode()
        (profile / "hosts.json").write_bytes(original_hosts_json)
        (profile / "approval_policies.toml").write_text(
            '[[policies]]\nname = "F27 deny check"\nhosts = ["poc"]\ncommand_pattern = "*sftp write*approval-deny.txt*"\nrequires_approval = true\nttl_secs = 120\n\n'
            '[[policies]]\nname = "F27 route switch check"\nhosts = ["poc"]\ncommand_pattern = "*sftp write*approval-switch.txt*"\nrequires_approval = true\nttl_secs = 120\n'
        )
        (profile / "execution_limits.toml").write_text(
            "enabled = true\ndefault_source_per_minute = 100000\ndefault_host_per_minute = 100000\n"
            "default_tag_per_minute = 100000\ndefault_source_max_sessions = 1000\n"
            "default_host_max_sessions = 1000\ndefault_tag_max_sessions = 1000\n"
        )
        kh = root / "known_hosts_openssh"
        kh.write_text(
            f"[127.0.0.1]:{sshd_a.port} {sshd_a.host_pub}\n"
            f"[127.0.0.1]:{sshd_b.port} {sshd_b.host_pub}\n"
        )

        daemon_port = free_port()
        daemon_addr = f"127.0.0.1:{daemon_port}"
        base_env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("AGENT2SSH_", "SSH_"))} | {
            "HOME": str(home),
            "CFFIXED_USER_HOME": str(home),
            "AGENT2SSH_CONFIG_DIR": str(profile),
            "AGENT2SSH_DAEMON_ADDR": daemon_addr,
            "AGENT2SSH_AUTO_UNLOCK": "0",
            "PATH": f"{shims}:{os.environ.get('PATH', os.defpath)}",
        }

        cli_import = subprocess.run(
            [str(app / "Contents/Helpers/agent2ssh"), "known-hosts", "import", "--path", str(kh)],
            env=base_env, capture_output=True, text=True,
        )
        (evidence / "known-hosts-import.txt").write_text(cli_import.stdout + cli_import.stderr)
        if cli_import.returncode != 0:
            raise RuntimeError(f"known-hosts import failed: {cli_import.stderr}")

        daemon_log_path = evidence / "daemon.log"
        daemon_log_handle = daemon_log_path.open("w")
        daemon = subprocess.Popen(
            [str(app / "Contents/Helpers/agent2ssh-daemon")],
            env=base_env, stdout=daemon_log_handle, stderr=subprocess.STDOUT, start_new_session=True,
        )
        deadline = time.time() + 40
        while time.time() < deadline:
            if daemon.poll() is not None:
                raise RuntimeError("fixture daemon exited before ready; see daemon.log")
            try:
                with urlopen(f"http://{daemon_addr}/health", timeout=1) as r:
                    health = json.load(r)
                if int(health["pid"]) == daemon.pid and Path(health["config_dir"]).resolve() == profile.resolve():
                    break
            except Exception:
                pass
            time.sleep(0.2)
        else:
            raise RuntimeError("fixture daemon health timeout")

        # Proxy control & proxy between App and daemon.
        proxy_control = root / "proxy_control.json"
        proxy_control.write_text(json.dumps({"mode": "passthrough", "holdSeconds": 2.5}))
        proxy_stats = root / "proxy_stats.json"
        proxy_port = free_port()
        proxy = WriteProxy(proxy_port, daemon_port, proxy_control, proxy_stats, root / "proxy.log")
        proxy.start()

        # Isolated fixture copy of the candidate APP.
        fixture_app = root / "Agent2SSH F27 Fixture.app"
        shutil.copytree(app, fixture_app, symlinks=True)
        subprocess.run(
            ["/usr/libexec/PlistBuddy", "-c", "Set :CFBundleIdentifier org.agent2ssh.native-f27-fixture",
             str(fixture_app / "Contents/Info.plist")], check=True,
        )
        subprocess.run(["codesign", "--force", "--sign", "-", str(fixture_app)], check=True,
                       stdout=subprocess.DEVNULL)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(fixture_app)], check=True)

        manifest = {
            "remoteDirA": str(sshd_a.served),
            "remoteDirB": str(sshd_b.served),
            "proxyControlPath": str(proxy_control),
            "proxyStatsPath": str(proxy_stats),
            "hostsPath": str(profile / "hosts.json"),
            "originalHostsBase64": base64.b64encode(original_hosts_json).decode(),
            "originalHostsArray": hosts,
            "portB": sshd_b.port,
            "uiLocal": str(local_dir),
            "uiRemoteIn": str(ui_remote_in),
            "uiLocalDown": str(local_down),
        }
        manifest_path = root / "fixture-manifest.json"
        manifest_path.write_text(json.dumps(manifest, indent=2))
        results_path = evidence / "ui-results.json"

        app_env = dict(base_env)
        app_env["AGENT2SSH_DAEMON_ADDR"] = f"127.0.0.1:{proxy_port}"  # via TCP fault proxy
        app_env["AGENT2SSH_NATIVE_CLI"] = str(fixture_app / "Contents/Helpers/agent2ssh")

        app_log_path = evidence / "app-stdout-stderr.log"
        app_log_handle = app_log_path.open("w")
        app_process = subprocess.Popen(
            [str(fixture_app / "Contents/MacOS/Agent2SSHNative"),
             "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"],
            env=app_env, stdout=app_log_handle, stderr=subprocess.STDOUT,
        )
        time.sleep(4)
        if app_process.poll() is not None:
            raise RuntimeError("fixture app exited before UI driver started; see app-stdout-stderr.log")

        ui_log_path = evidence / "f27-ui-driver.log"
        driver_src = args.ui_script if args.ui_script else str(SCRIPT_DIR / "f27-editor-ui.swift")
        driver_bin = str(evidence / "ui-driver-bin")
        subprocess.run(["swiftc", driver_src, "-o", driver_bin], check=True)
        cmd = [
            driver_bin,
            str(app_process.pid), str(evidence), str(manifest_path), str(results_path),
        ]
        print(f"running UI driver: {' '.join(cmd)}", flush=True)
        with ui_log_path.open("w") as ui_log:
            ui_proc = subprocess.Popen(cmd, cwd=str(REPO), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            for line in ui_proc.stdout:
                print(line.rstrip(), flush=True)
                ui_log.write(line)
                ui_log.flush()
            ui_rc = ui_proc.wait(timeout=900)

        # Capture final main window of the still-running fixture app for visual evidence.
        try:
            wn = subprocess.run(["swift", "-e", f"import CoreGraphics; import Foundation; let p = pid_t({app_process.pid}); let l = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []; let m = l.first {{ ($0[kCGWindowOwnerPID as String] as? Int32) == p && ($0[kCGWindowLayer as String] as? Int) == 0 }}; print(m?[kCGWindowNumber as String] as? Int ?? 0)"], capture_output=True, text=True, timeout=30).stdout.strip()
            if wn and wn != "0":
                subprocess.run(["/usr/sbin/screencapture", "-x", "-o", "-l", wn, str(evidence / "app-final-state.png")], timeout=20)
        except Exception as exc:
            (evidence / "screenshot-error.txt").write_text(str(exc))

        # Stop App cleanly (SIGTERM direct process termination, not NSApp modal flow).
        if app_process.poll() is None:
            app_process.terminate()
            try:
                app_process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                app_process.kill()
                app_process.wait(timeout=5)
        app_log_handle.close()

        results_doc = json.loads(results_path.read_text()) if results_path.exists() else {"failed": 1, "results": []}
        stats_final = json.loads(proxy_stats.read_text()) if proxy_stats.exists() else {}

        # Independent Python server-side checks (bytes/modes/audit):
        audit_path = profile / "audit.jsonl"
        audit_text = audit_path.read_text() if audit_path.exists() else ""
        (evidence / "audit.jsonl").write_text(audit_text)
        server_checks = {
            "hostB-normal-untouched": (sshd_b.served / "normal.txt").read_bytes() == b"HOST_B_DIFFERENT\n",
            "hostA-shared-saved-from-GUI": (sshd_a.served / "shared_host.txt").read_bytes() == b"draft meant ONLY for host A\n" if any(
                r["name"] == "switch-tab-target-keeps-frozen-route" and r["passed"] for r in results_doc["results"]) else True,
            "hostB-shared-untouched": (sshd_b.served / "shared_host.txt").read_bytes() == b"HOST_B_SHARED_ORIGINAL\n",
            "hostB-approval-switch-untouched": (sshd_b.served / "approval-switch.txt").read_bytes() == b"server B approval switch\n",
            "hostA-approval-switch-untouched": (sshd_a.served / "approval-switch.txt").read_bytes() == b"server A approval switch\n",
            "deny-file-untouched": (sshd_a.served / "approval-deny.txt").read_bytes() == b"approval deny original\n",
            "deleted-file-still-absent": not (sshd_a.served / "deleted.txt").exists(),
            "protected-original-unchanged": (sshd_a.served / "readonly_dir" / "protected.txt").read_bytes() == b"protected original\n",
            "lost-file-written-exactly-draft": (sshd_a.served / "lost.txt").read_bytes() == b"written once, reply dropped\n",
            "inflight-final-includes-PLUS": (sshd_a.served / "inflight.txt").read_bytes() == b"version one for inflight\nPLUS",
            "reset-conn-manual-recovery-saved": (sshd_a.served / "reset_conn.txt").read_bytes() == b"manual recovery draft\n",
            "cross-host-copy-landed-on-B": (sshd_b.served / "cross_item.txt").read_bytes() == b"CROSS_SOURCE_FROM_A\n" if any(
                r["name"] == "parallel-transfer-and-cross-host-copy-regression" and r["passed"] for r in results_doc["results"]) else True,
            "gui-writes-forwarded-through-real-daemon": stats_final.get("forwardedWrites", 0) >= 5,
        }
        if any(r["name"] == "local-edit-same-name-conflict" for r in results_doc["results"]):
            server_checks["local-file-external-edit-preserved"] = local_text.read_bytes() == b"external edit\n"
        independent_failed = [k for k, v in server_checks.items() if not v]
        summary = {
            "appOriginalPath": str(app),
            "fixtureCopyPath": str(fixture_app),
            "appPID": app_process.pid,
            "daemonPID": daemon.pid,
            "daemonHealth": health,
            "proxyAddr": f"127.0.0.1:{proxy_port}",
            "daemonAddr": daemon_addr,
            "uiExitCode": ui_rc,
            "uiResults": results_doc,
            "proxyStatsFinal": stats_final,
            "serverSideChecks": server_checks,
            "independentFailed": independent_failed,
            "allPassed": ui_rc == 0 and results_doc.get("failed", 1) == 0 and not independent_failed,
        }
        (evidence / "summary.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False))
        print(f"SUMMARY_JSON allPassed={summary['allPassed']} uiFailed={results_doc.get('failed')} independentFailed={independent_failed}")
        if not summary["allPassed"]:
            sys.exit(1)
    finally:
        if app_process and app_process.poll() is None:
            app_process.kill()
            try:
                app_process.wait(timeout=5)
            except Exception:
                pass
        for proc in (daemon, sshd_a.process if sshd_a else None, sshd_b.process if sshd_b else None):
            if proc and proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except Exception:
                    try:
                        proc.kill()
                    except Exception:
                        pass
        for handle in (sshd_a.log_handle if sshd_a else None, sshd_b.log_handle if sshd_b else None,
                       daemon_log_handle, app_log_handle):
            if handle and not handle.closed:
                handle.close()
        if proxy:
            proxy.stop()
        # Copy daemon/SSH logs into evidence before removing temp root & keys.
        for src, name in [
            (root / "sshdA" / "sshd.log", "sshdA.log"),
            (root / "sshdB" / "sshd.log", "sshdB.log"),
            (root / "proxy.log", "proxy.log"),
            (proxy_stats, "proxy-stats.json"),
        ]:
            if src.exists():
                shutil.copy2(src, evidence / name)
        if not args.keep:
            # Restore protected dir permissions so temp root can be removed cleanly.
            ro = sshd_a.served / "readonly_dir" if sshd_a else None
            if ro and ro.exists():
                os.chmod(ro, 0o755)
            shutil.rmtree(root, ignore_errors=True)
        else:
            print(f"fixture root kept at {root}")
        lock.release()


if __name__ == "__main__":
    main()
