#!/usr/bin/env python3
"""M13 real-UI fixture: audit columns, multi-select copy and filtered export.

Builds an isolated profile under a private /private/tmp/a2s-m13-* root with a
synthetic 72-row audit log with a 5,100-row volume fixture (same host + same timestamp + different IDs, commas,
quotes, newlines, Chinese and a pre-redacted marker). A real daemon and a
recording loopback proxy serve the real packaged app; the Swift AX driver
operates the real window, clipboard and NSSavePanel. Nothing outside the
fixture is touched; the test never connects to an SSH host and the audit log is
checked to be byte-identical afterwards (zero execution).
"""

import argparse
import getpass
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timedelta, timezone
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import Request, urlopen
from uuid import NAMESPACE_URL, uuid5

PROJECT = Path(__file__).resolve().parents[1]
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"
DEFAULT_LOCK_ROOT = Path("/Users/yuqu/Vbercodeing/agent2ssh-mac78-handoff")
UI_DRIVER = Path(__file__).resolve().with_name("m13-audit-ui.swift")


# ── Synthetic audit data ─────────────────────────────────────────────────────

def build_seed():
    base = datetime.now(timezone.utc) - timedelta(minutes=10)
    rows = []
    for i in range(72):
        uid = str(uuid5(NAMESPACE_URL, f"agent2ssh-m13-audit-{i}"))
        same_ts_group = 30 <= i <= 34
        stamp = base + timedelta(seconds=30 if same_ts_group else i)
        ts = stamp.strftime("%Y-%m-%dT%H:%M:%S.000000Z")
        if same_ts_group:
            host = "alpha"
        elif i % 12 == 0:
            host = "local"
        elif i % 3 != 2:
            host = "alpha"
        else:
            host = "beta"

        cycle = i % 7
        action = "exec"
        outcome = None
        exit_code = None
        decision = "auto_allowed"
        decided_by = "rule"
        original = None
        if cycle in (0, 3):
            outcome, exit_code, decision, decided_by = "success", 0, "auto_allowed", "rule"
        elif cycle == 1:
            outcome, exit_code, decision, decided_by = "error", 1, "approved", "human"
        elif cycle == 2:
            outcome, exit_code, decision, decided_by = None, None, "rejected", "human"
        elif cycle == 4:
            action, outcome, exit_code = "terminal_send", "submitted", 0
        elif cycle == 5:
            outcome, exit_code = "blocked", None
        else:
            outcome, exit_code = "timeout", None
        if i == 52:
            decision, decided_by = "approved_rewritten", "human"
            original = 'echo "原始命令, 引号"'
            outcome, exit_code = "success", 0
        risk = ["low", "medium", "high", "low", "high", "medium", "low"][cycle]

        # Included both in the alpha query and in the visible error rows.
        if i == 64:
            command = 'echo "第一行, 中文\n第二行 "引号""'
        elif i == 43:
            command = "curl -H 'Authorization: Bearer <REDACTED:bearer>' https://example.invalid/审计,引号\"q\""
        elif i % 4 == 0:
            command = f'echo "审计, {i}, "引号" 中文"'
        else:
            command = f"echo audit-{i:02d} {host} 中文"

        if i == 37:
            reason = '原因第一行, "引号"\n原因第二行 中文'
        elif i % 6 == 0:
            reason = f'审计原因, {i}, "引号", 中文'
        elif i % 5 == 0:
            reason = f"原因 {i}"
        else:
            reason = None

        if i % 8 == 0:
            change_id = f"CHG-{i},中文"
        elif i % 8 == 3:
            change_id = f'CHG"{i}"'
        else:
            change_id = None

        side_effect = None
        if i % 9 == 0:
            side_effect = "只读检查"
        elif i % 11 == 0:
            side_effect = f"副作用, {i}"

        row = {
            "id": uid,
            "ts": ts,
            "host": host,
            "command": command,
            "exit_code": exit_code,
            "duration_ms": 0 if action == "terminal_send" else (12 + i % 17),
            "risk_level": risk,
            "reason": reason,
            "change_id": change_id,
            "side_effect": side_effect,
            "source": ["native", "mcp", "cli"][i % 3],
            "action": action,
            "outcome": outcome,
            "decision": decision,
            "decided_by": decided_by,
        }
        if original is not None:
            row["original_command"] = original
        if i == 59:
            row["risk_unclassified"] = True
        rows.append(row)
    return rows


def computed_result(row):
    if row.get("decision") in ("rejected", "timed_out", "blocked"):
        return "not_executed"
    terminal = row.get("action") == "terminal_send" or (
        row.get("duration_ms") == 0 and str(row.get("command", "")).startswith("terminal command "))
    if terminal and (row.get("outcome") == "submitted" or (row.get("exit_code") == 0 and row.get("outcome") != "blocked")):
        return "terminal_input"
    if row.get("outcome"):
        return row["outcome"]
    if row.get("exit_code") is not None:
        return "success" if row.get("exit_code") == 0 else "error"
    return "unknown"


def canonical_expected(row):
    """The object the daemon returns for a seeded row (timestamp parsed)."""
    out = {
        "id": row["id"], "ts": row["ts"], "host": row["host"], "command": row["command"],
        "exit_code": row.get("exit_code"), "duration_ms": row["duration_ms"],
        "risk_level": row["risk_level"], "reason": row.get("reason"),
        "change_id": row.get("change_id"), "side_effect": row.get("side_effect"),
        "source": row.get("source"), "action": row.get("action"),
        "outcome": row.get("outcome"), "decision": row.get("decision"),
        "decided_by": row.get("decided_by"),
    }
    if row.get("original_command") is not None:
        out["original_command"] = row["original_command"]
    if row.get("risk_unclassified"):
        out["risk_unclassified"] = True
    return out


def parse_ts(value):
    if not isinstance(value, str):
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def objects_equal(actual, expected, path=""):
    """Compare audit objects semantically; timestamps compare as instants."""
    if isinstance(expected, dict):
        if not isinstance(actual, dict):
            return f"{path}: expected object, got {type(actual).__name__}"
        for key in set(expected) | set(actual):
            if key == "ts":
                if parse_ts(expected.get(key)) != parse_ts(actual.get(key)):
                    return f"{path}.ts: {actual.get(key)!r} != {expected.get(key)!r}"
                continue
            if key not in expected:
                return f"{path}: unexpected key {key!r}={actual[key]!r}"
            if key not in actual:
                return f"{path}: missing key {key!r}"
            problem = objects_equal(actual[key], expected[key], f"{path}.{key}")
            if problem:
                return problem
        return None
    if isinstance(expected, list):
        if not isinstance(actual, list) or len(actual) != len(expected):
            return f"{path}: list mismatch"
        for index, (a, e) in enumerate(zip(actual, expected)):
            problem = objects_equal(a, e, f"{path}[{index}]")
            if problem:
                return problem
        return None
    if isinstance(expected, bool) or isinstance(actual, bool):
        return None if actual is expected else f"{path}: {actual!r} != {expected!r}"
    if isinstance(expected, (int, float)) and isinstance(actual, (int, float)):
        return None if float(actual) == float(expected) else f"{path}: {actual!r} != {expected!r}"
    return None if actual == expected else f"{path}: {actual!r} != {expected!r}"


def parse_csv(text):
    records, row, field, in_quotes = [], [], "", False
    i = 0
    while i < len(text):
        ch = text[i]
        if in_quotes:
            if ch == '"':
                if i + 1 < len(text) and text[i + 1] == '"':
                    field += '"'
                    i += 1
                else:
                    in_quotes = False
            else:
                field += ch
        else:
            if ch == '"':
                in_quotes = True
            elif ch == ",":
                row.append(field)
                field = ""
            elif ch == "\n":
                row.append(field)
                field = ""
                records.append(row)
                row = []
            elif ch == "\r":
                pass
            else:
                field += ch
        i += 1
    if field or row:
        row.append(field)
        records.append(row)
    return records


def expected_csv_fields(row):
    return [
        row["id"],
        row["ts"],
        row["host"],
        row["command"],
        "" if row.get("exit_code") is None else str(row["exit_code"]),
        str(row["duration_ms"]),
        row["risk_level"],
        "" if row.get("reason") is None else row["reason"],
        "" if row.get("change_id") is None else row["change_id"],
        "" if row.get("source") is None else row["source"],
    ]


def csv_row_equal(actual, expected):
    """Compare CSV cells; the timestamp column (1) is an instant, not a spelling."""
    if len(actual) != len(expected):
        return False
    for index, (a, e) in enumerate(zip(actual, expected)):
        if index == 1:
            if parse_ts(a) != parse_ts(e):
                return False
        elif a != e:
            return False
    return True


# ── Isolated daemon + recording proxy ────────────────────────────────────────

def free_port():
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    return port


def wait_health(port, process, profile, timeout=15):
    deadline = time.time() + timeout
    url = f"http://127.0.0.1:{port}/health"
    last = None
    while time.time() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"daemon exited early with {process.returncode}")
        try:
            with urlopen(url, timeout=0.5) as response:
                health = json.load(response)
            recorded = int((profile / "daemon.pid").read_text().strip())
            if health.get("pid") == recorded == process.pid and Path(health["config_dir"]).resolve() == profile.resolve():
                return health
        except (URLError, OSError, ValueError, KeyError, FileNotFoundError) as error:
            last = error
        time.sleep(0.05)
    raise RuntimeError(f"daemon did not become ready: {last}")


class AuditProxy:
    """Loopback HTTP proxy in front of the fixture daemon.

    Records every request (for the zero-execution assertion) and can return
    controlled /audit/export failures or buffer a successful export response
    until the fixture releases it after restarting the daemon.
    """

    def __init__(self, upstream_port, root):
        self.upstream = ("127.0.0.1", upstream_port)
        self.root = root
        self.log_path = root / "proxy-requests.log"
        self.mode_path = root / "proxy-mode"
        self.buffer_ready = root / "proxy-buffer-ready"
        self.release = root / "release-export"
        self.lock = threading.Lock()
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(64)
        self.port = self.sock.getsockname()[1]
        self.running = True
        threading.Thread(target=self._accept, daemon=True).start()

    def mode(self):
        try:
            return self.mode_path.read_text().strip()
        except OSError:
            return "normal"

    def _log(self, method, path):
        with self.lock, self.log_path.open("a") as handle:
            handle.write(f"{method} {path}\n")

    def _accept(self):
        while self.running:
            try:
                client, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._handle, args=(client,), daemon=True).start()

    @staticmethod
    def _read_request(conn):
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = conn.recv(65536)
            if not chunk:
                return None
            data += chunk
        head, _, rest = data.partition(b"\r\n\r\n")
        lines = head.split(b"\r\n")
        parts = lines[0].decode("latin1").split(" ", 2)
        if len(parts) < 3:
            return None
        method, path, _ = parts
        headers = {}
        for line in lines[1:]:
            key, _, value = line.partition(b":")
            headers[key.decode("latin1").strip().lower()] = value.decode("latin1").strip()
        size = int(headers.get("content-length", "0") or 0)
        body = rest
        while len(body) < size:
            chunk = conn.recv(min(65536, size - len(body)))
            if not chunk:
                break
            body += chunk
        return method, path, headers, body[:size]

    @staticmethod
    def _forward_request(method, path, headers, body):
        skip = {"connection", "content-length", "transfer-encoding"}
        lines = [f"{method} {path} HTTP/1.1"]
        for key, value in headers.items():
            if key.lower() in skip:
                continue
            lines.append(f"{key}: {value}")
        lines.append("Connection: close")
        if body:
            lines.append(f"Content-Length: {len(body)}")
        return ("\r\n".join(lines) + "\r\n\r\n").encode("latin1") + body

    @staticmethod
    def _response(status, reason, content_type, body):
        return (
            f"HTTP/1.1 {status} {reason}\r\n"
            f"Content-Type: {content_type}\r\n"
            f"Content-Length: {len(body)}\r\n"
            "Connection: close\r\n\r\n"
        ).encode("latin1") + body

    def _handle(self, client):
        upstream = None
        try:
            client.settimeout(30)
            request = self._read_request(client)
            if request is None:
                return
            method, path, headers, body = request
            self._log(method, path)
            mode = self.mode()
            if path.startswith("/audit/export") and mode in ("deny403", "old404", "fail500"):
                if mode == "deny403":
                    response = self._response(403, "Forbidden", "application/json",
                                              b'{"error":"this endpoint requires the unrestricted admin token"}')
                elif mode == "old404":
                    response = self._response(404, "Not Found", "application/json",
                                              b'{"error":"not found"}')
                else:
                    response = self._response(500, "Internal Server Error", "application/json",
                                              b'{"error":"fixture export failure"}')
                client.sendall(response)
                return
            if path.startswith("/audit/export") and mode == "delay":
                upstream = socket.create_connection(self.upstream, timeout=10)
                upstream.sendall(self._forward_request(method, path, headers, body))
                response = b""
                while True:
                    chunk = upstream.recv(65536)
                    if not chunk:
                        break
                    response += chunk
                upstream.close()
                upstream = None
                try:
                    self.buffer_ready.unlink()
                except OSError:
                    pass
                self.buffer_ready.write_text("buffered\n")
                deadline = time.time() + 40
                while time.time() < deadline and not self.release.exists():
                    time.sleep(0.05)
                try:
                    client.sendall(response)
                except OSError:
                    pass
                return
            upstream = socket.create_connection(self.upstream, timeout=10)
            upstream.sendall(self._forward_request(method, path, headers, body))
            # select() indicates a readable source, not that the other socket
            # can accept the entire next chunk. Let sendall wait for backpressure
            # on a 5,000-row response instead of dropping a partial response.
            upstream.settimeout(30)
            client.settimeout(30)
            deadline = time.time() + 300
            while time.time() < deadline:
                read, _, _ = select.select([upstream, client], [], [], 1.0)
                if not read:
                    continue
                if upstream in read:
                    chunk = upstream.recv(65536)
                    if not chunk:
                        break
                    try:
                        client.sendall(chunk)
                    except OSError:
                        break
                if client in read:
                    chunk = client.recv(65536)
                    if not chunk:
                        break
                    try:
                        upstream.sendall(chunk)
                    except OSError:
                        break
        except (OSError, ValueError):
            pass
        finally:
            for conn in (client, upstream):
                if conn is not None:
                    try:
                        conn.close()
                    except OSError:
                        pass

    def close(self):
        self.running = False
        try:
            self.sock.close()
        except OSError:
            pass


class Fixture:
    def __init__(self, app, keep_root=False):
        self.app = app.resolve()
        self.keep_root = keep_root
        self.root = Path(tempfile.mkdtemp(prefix="a2s-m13-", dir="/private/tmp"))
        self.profile = self.root / "profile"
        self.home = self.root / "home"
        self.bin = self.root / "bin"
        self.out = self.root / "out"
        self.fixture_app = self.root / "M13 Fixture.app"
        self.port = free_port()
        self.daemon = None
        self.daemon_log = None
        self.app_process = None
        self.app_log = None
        self.proxy = None
        self.health = None
        self.initial_pid = None
        self.switched_pid = None
        self.watcher_enabled = False
        self.watcher_stop = threading.Event()
        self.base_env = {k: v for k, v in os.environ.items()
                         if not k.startswith(("AGENT2SSH_", "SSH_"))}
        self.base_env.update(HOME=str(self.home), CFFIXED_USER_HOME=str(self.home),
                             AGENT2SSH_AUTO_UNLOCK="0")
        self.daemon_env = dict(self.base_env, PATH=f"{self.bin}:{self.base_env.get('PATH', os.defpath)}",
                               AGENT2SSH_DAEMON_ADDR=f"127.0.0.1:{self.port}",
                               AGENT2SSH_CONFIG_DIR=str(self.profile))

    def setup(self, rows):
        self.root.mkdir(parents=True, exist_ok=True)
        for directory in (self.profile, self.home, self.bin, self.out):
            directory.mkdir(mode=0o700, exist_ok=True)
        shutil.copytree(self.app, self.fixture_app, symlinks=True)
        subprocess.run(["/usr/libexec/PlistBuddy", "-c",
                        "Set :CFBundleIdentifier org.agent2ssh.native-m13-fixture",
                        self.fixture_app / "Contents/Info.plist"], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", self.fixture_app],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        stub = self.bin / "security"
        stub.write_text("#!/bin/sh\nexit 1\n")
        stub.chmod(0o700)
        (self.profile / "hosts.json").write_text(json.dumps({"schema_version": 1, "hosts": []}))
        self.audit_path = self.profile / "audit.jsonl"
        text = "\n".join(json.dumps(row, ensure_ascii=False) for row in rows) + "\n"
        self.audit_path.write_text(text)
        self.audit_before = hashlib.sha256(self.audit_path.read_bytes()).hexdigest()
        self.daemon_log = (self.root / "daemon.log").open("wb")
        self.proxy = AuditProxy(self.port, self.root)
        self.start_daemon()

    def start_daemon(self):
        daemon_binary = self.fixture_app / "Contents/Helpers/agent2ssh-daemon"
        self.daemon = subprocess.Popen([str(daemon_binary)], env=self.daemon_env,
                                       stdout=self.daemon_log, stderr=self.daemon_log,
                                       start_new_session=True)
        self.health = wait_health(self.port, self.daemon, self.profile)
        recorded = int((self.profile / "daemon.pid").read_text().strip())
        if not (self.health["pid"] == recorded == self.daemon.pid):
            raise RuntimeError("health pid and pid record disagree")
        if Path(self.health["config_dir"]).resolve() != self.profile.resolve():
            raise RuntimeError("health config_dir mismatch")
        comm = subprocess.check_output(["/bin/ps", "-p", str(self.daemon.pid), "-o", "comm="],
                                       text=True).strip()
        if Path(comm).resolve() != daemon_binary.resolve():
            raise RuntimeError(f"daemon executable mismatch: {comm}")
        if self.initial_pid is None:
            self.initial_pid = self.daemon.pid

    def restart_daemon(self):
        old_pid = self.daemon.pid
        if self.daemon.poll() is None:
            self.daemon.terminate()
            try:
                self.daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.daemon.kill()
        for name in ("daemon.pid", "daemon.instance.json", "daemon.lock"):
            try:
                (self.profile / name).unlink()
            except OSError:
                pass
        shutil.rmtree(self.profile / ".daemon-ipc", ignore_errors=True)
        deadline = time.time() + 5
        while time.time() < deadline:
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=0.1):
                    time.sleep(0.05)
            except OSError:
                break
        self.start_daemon()
        self.switched_pid = self.daemon.pid
        return old_pid, self.daemon.pid

    def delay_watcher(self):
        marker = self.root / "proxy-buffer-ready"
        release = self.root / "release-export"
        while not self.watcher_stop.is_set():
            if marker.exists() and self.switched_pid is None:
                try:
                    self.restart_daemon()
                except Exception as error:  # noqa: BLE001
                    print(f"delay watcher restart failed: {error}", flush=True)
                time.sleep(0.5)
                return
            time.sleep(0.05)

    def launch_app(self, outdir):
        app_env = dict(self.base_env,
                       PATH=f"{self.bin}:{self.base_env.get('PATH', os.defpath)}",
                       AGENT2SSH_CONFIG_DIR=str(self.profile),
                       AGENT2SSH_DAEMON_ADDR=f"127.0.0.1:{self.proxy.port}",
                       AGENT2SSH_NATIVE_CLI=str(self.fixture_app / "Contents/Helpers/agent2ssh"))
        self.app_log = (self.root / "app.log").open("wb")
        self.app_process = subprocess.Popen(
            [str(self.fixture_app / "Contents/MacOS/Agent2SSHNative"),
             "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
             "-NSNavLastRootDirectory", str(outdir)], env=app_env,
            stdout=self.app_log, stderr=self.app_log)

    def close(self):
        self.watcher_stop.set()
        for process in (self.app_process, self.daemon):
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        if self.proxy:
            self.proxy.close()
        for handle in (self.app_log, self.daemon_log):
            if handle:
                handle.close()


# ── Lock and assertions ──────────────────────────────────────────────────────

class UILock:
    def __init__(self, root, role="M13"):
        self.path = root / "ui.lock"
        self.role = role
        self.acquired = False

    def acquire(self):
        waited = 0
        while True:
            try:
                os.mkdir(self.path)
                break
            except FileExistsError:
                owner = self.path / "owner"
                text = owner.read_text().strip() if owner.exists() else ""
                if waited % 30 == 0:
                    print(f"waiting for ui.lock ({text})", flush=True)
                time.sleep(1)
                waited += 1
                if waited > 1800:
                    raise RuntimeError("timed out waiting for ui.lock")
        (self.path / "owner").write_text(
            f"{os.getpid()} {socket.gethostname()} {self.role} "
            f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}\n")
        self.acquired = True

    def release(self):
        if not self.acquired:
            return
        owner = self.path / "owner"
        try:
            text = owner.read_text().strip()
            if text.split()[0] == str(os.getpid()):
                owner.unlink()
                self.path.rmdir()
        except (OSError, IndexError):
            pass
        self.acquired = False


class Assertions:
    def __init__(self, evidence):
        self.evidence = evidence
        self.checks = []
        self.failures = []

    def check(self, label, condition, detail=""):
        ok = bool(condition)
        self.checks.append({"label": label, "ok": ok, "detail": detail})
        if ok:
            print(f"PASS {label}" + (f": {detail}" if detail else ""))
        else:
            print(f"FAIL {label}: {detail}")
            self.failures.append({"label": label, "detail": detail})

    def finish(self):
        self.evidence.mkdir(parents=True, exist_ok=True)
        (self.evidence / "validation.json").write_text(json.dumps(
            {"checks": self.checks, "failures": self.failures}, indent=2, ensure_ascii=False))
        if self.failures:
            raise SystemExit(1)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def protocol_checks(fx, rows, volume, plan, assertions, evidence):
    """Direct HTTP checks against the real bundled daemon for the 72-row seed."""
    token = (fx.profile / "daemon.token").read_text().strip()
    display = list(reversed(rows))
    default_page = display[:50]
    alpha_rows = [row for row in display if row["host"] == "alpha"][:50]
    expected_by_id = {row["id"]: canonical_expected(row) for row in rows}
    seed_by_id = {row["id"]: row for row in rows}
    observed = {}

    def get(path, auth=True):
        request = Request(f"http://127.0.0.1:{fx.port}{path}",
                          headers={"Authorization": f"Bearer {token}"} if auth else {})
        try:
            with urlopen(request, timeout=15) as response:
                return response.status, dict(response.headers), response.read()
        except HTTPError as error:
            return error.code, dict(error.headers), error.read()

    status, _, body = get("/audit?limit=50")
    rows50 = json.loads(body) if status == 200 else []
    assertions.check("protocol-audit-default-cap-and-order",
                     status == 200 and [r["id"] for r in rows50] == [r["id"] for r in default_page],
                     f"status={status} count={len(rows50)}")
    status, _, body = get("/audit?" + urlencode({"host": "alpha", "limit": 50}))
    alpha_objects = json.loads(body) if status == 200 else []
    assertions.check("protocol-audit-alpha-filter-reaches-older-rows",
                     status == 200 and [r["id"] for r in alpha_objects] == [r["id"] for r in alpha_rows],
                     f"status={status} count={len(alpha_objects)}")
    observed["alphaCount"] = len(alpha_objects)

    # Exercise the enlarged contract while keeping the legacy explicit 50-row
    # request above. The older volume is outside 24h and exceeds the 30d cap.
    now = datetime.now(timezone.utc)
    def volume_parameters(days):
        return {"host": "volume", "limit": 5000,
                "since": (now - timedelta(days=days)).isoformat(), "until": now.isoformat()}

    status, _, body = get("/audit?" + urlencode(volume_parameters(1)))
    assertions.check("protocol-volume-outside-24h", status == 200 and json.loads(body) == [])
    status, _, body = get("/audit?" + urlencode(volume_parameters(30)))
    volume_rows = json.loads(body) if status == 200 else []
    volume_ids = [r["id"] for r in list(reversed(volume))[:5000]]
    assertions.check("protocol-volume-query-cap-and-order",
                     status == 200 and [r["id"] for r in volume_rows] == volume_ids,
                     f"status={status} count={len(volume_rows)}")
    status, _, body = get("/audit/export?" + urlencode(dict(volume_parameters(30), format="jsonl")))
    volume_export = [json.loads(line) for line in body.splitlines()] if status == 200 else []
    assertions.check("protocol-volume-export-cap-and-order",
                     status == 200 and [r["id"] for r in volume_export] == volume_ids,
                     f"status={status} count={len(volume_export)}")
    observed["volumeCount"] = len(volume_rows)
    observed["volumeExportCount"] = len(volume_export)

    # JSONL export with the same applied filter and explicit 50 limit.
    status, headers, body = get("/audit/export?" + urlencode(
        {"host": "alpha", "limit": 50, "format": "jsonl"}))
    objects = [json.loads(line) for line in body.decode().splitlines() if line] if status == 200 else []
    content_type = headers.get("content-type", headers.get("Content-Type", ""))
    assertions.check("protocol-export-jsonl-status-and-type",
                     status == 200 and "ndjson" in content_type,
                     f"status={status} type={content_type}")
    assertions.check("protocol-export-jsonl-count-order",
                     [o.get("id") for o in objects] == [r["id"] for r in alpha_rows],
                     f"count={len(objects)}")
    mismatches = [objects_equal(o, expected_by_id.get(o.get("id")), o.get("id", "?")) for o in objects]
    mismatches = [m for m in mismatches if m]
    assertions.check("protocol-export-jsonl-fields-values", not mismatches, str(mismatches[:2]))
    redacted = next((o for o in objects if o.get("id") == plan["targets"]["redacted"]), None)
    assertions.check("protocol-export-jsonl-redaction-and-specials",
                     redacted is not None and "<REDACTED:bearer>" in redacted.get("command", "")
                     and "审计,引号" in redacted.get("command", "")
                     and redacted.get("reason") is None
                     and redacted.get("change_id") == 'CHG"43"',
                     str(redacted))
    side_effect = next((o for o in objects
                        if o.get("id") == str(uuid5(NAMESPACE_URL, "agent2ssh-m13-audit-45"))), None)
    assertions.check("protocol-export-jsonl-extra-field",
                     side_effect is not None and side_effect.get("side_effect") == "只读检查",
                     str(side_effect and side_effect.get("side_effect")))
    observed["jsonlCount"] = len(objects)

    # CSV export: same columns/escaping as the daemon's export_audit_csv.
    status, headers, body = get("/audit/export?" + urlencode(
        {"host": "alpha", "limit": 50, "format": "csv"}))
    text = body.decode() if status == 200 else ""
    records = parse_csv(text)
    assertions.check("protocol-export-csv-status-and-type",
                     status == 200 and "text/csv" in headers.get("content-type", headers.get("Content-Type", "")),
                     f"status={status} type={headers.get('content-type', headers.get('Content-Type', ''))}")
    assertions.check("protocol-export-csv-header", records and records[0] == [
        "id", "timestamp", "host", "command", "exit_code", "duration_ms",
        "risk_level", "reason", "change_id", "source"])
    body_rows = records[1:] if records else []
    assertions.check("protocol-export-csv-count-order",
                     [r[0] for r in body_rows] == [r["id"] for r in alpha_rows],
                     f"count={len(body_rows)}")
    csv_bad = []
    for record in body_rows:
        expected = expected_csv_fields(seed_by_id[record[0]])
        if not csv_row_equal(record, expected):
            csv_bad.append((record[0], record, expected))
    assertions.check("protocol-export-csv-fields-values", not csv_bad, str(csv_bad[:1]))
    observed["csvCount"] = len(body_rows)

    # Special characters survive query encoding (Chinese, comma, quote).
    status, _, body = get("/audit/export?" + urlencode(
        {"host": "alpha", "search": "审计,引号", "limit": 50, "format": "jsonl"}))
    special = [json.loads(line) for line in body.decode().splitlines() if line] if status == 200 else []
    assertions.check("protocol-export-search-special-chars",
                     status == 200 and [o.get("id") for o in special] == [plan["targets"]["redacted"]],
                     f"status={status} ids={[o.get('id') for o in special]}")

    # The daemon still defaults to 20 when a limit is omitted.
    status, _, body = get("/audit/export?" + urlencode({"host": "alpha", "format": "jsonl"}))
    default_limit = [json.loads(line) for line in body.decode().splitlines() if line] if status == 200 else []
    assertions.check("protocol-export-default-limit-is-20", len(default_limit) == 20,
                     f"status={status} count={len(default_limit)}")

    # Auth refusal for missing/bogus bearer tokens.
    status, _, _ = get("/audit/export?" + urlencode({"host": "alpha", "limit": 50, "format": "jsonl"}), auth=False)
    assertions.check("protocol-export-requires-auth", status == 401, f"status={status}")
    request = Request(f"http://127.0.0.1:{fx.port}/audit/export?" + urlencode(
        {"host": "alpha", "limit": 50, "format": "jsonl"}),
        headers={"Authorization": "Bearer not-the-token"})
    try:
        with urlopen(request, timeout=10) as response:
            bogus_status = response.status
    except HTTPError as error:
        bogus_status = error.code
    assertions.check("protocol-export-rejects-bogus-token", bogus_status == 401, f"status={bogus_status}")

    assertions.check("protocol-audit-log-unchanged",
                     hashlib.sha256(fx.audit_path.read_bytes()).hexdigest() == fx.audit_before)
    (evidence / "protocol.json").write_text(json.dumps(observed, indent=2, ensure_ascii=False))


def volume_seed(template):
    base = datetime.now(timezone.utc) - timedelta(days=3)
    return [dict(template,
                 id=str(uuid5(NAMESPACE_URL, f"agent2ssh-m5-audit-volume-{i}")),
                 host="volume", command=f"echo row-{i}", source="fixture-volume",
                 ts=(base + timedelta(seconds=i)).isoformat())
            for i in range(5100)]


def run(args):
    app = args.app.resolve()
    evidence = args.evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=True)
    outdir = Path(tempfile.mkdtemp(prefix="audit-exports-", dir=evidence))
    rows = build_seed()
    display = list(reversed(rows))  # daemon returns newest first (reverse file order)
    default_page = display[:50]
    alpha_rows = [row for row in display if row["host"] == "alpha"]
    error_visible = [row for row in display if computed_result(row) == "error"]
    volume = volume_seed(rows[0])
    targets = {
        "redacted": next(row["id"] for row in rows if row["command"].startswith("curl -H")),
        "multiline": next(row["id"] for row in rows if "\n第二行" in row["command"]),
        "same_ts": next(row["id"] for row in rows if row["id"] == str(uuid5(NAMESPACE_URL, "agent2ssh-m13-audit-32"))),
    }
    assert targets["multiline"] in {r["id"] for r in alpha_rows} & {r["id"] for r in error_visible}
    plan = {
        "targets": targets,
        "defaultLoaded": len(display),
        "defaultShown": len(default_page),
        "alphaCount": len(alpha_rows),
        "errorVisible": len(error_visible),
        "lowRiskCount": sum(row["risk_level"] == "low" for row in display),
        "lowRiskMCPCount": sum(row["risk_level"] == "low" and row["source"] == "mcp" for row in display),
        "lowRiskMCPAlphaCount": sum(row["risk_level"] == "low" and row["source"] == "mcp"
                                    and row["host"] == "alpha" for row in display),
        "server_jsonl": "server-filtered.jsonl",
        "server_csv": "server-filtered.csv",
        "draft_jsonl": "draft-ignored.jsonl",
        "local_csv": "local-visible-error.csv",
    }
    assert len(rows) > 60
    assert len(alpha_rows) < 50, "alpha filter must return below the cap to prove it reaches older rows"
    assert len(error_visible) > 0 and len(error_visible) < 50

    lock = UILock(args.lock_root)
    if not args.protocol_only:
        lock.acquire()
    fixture = Fixture(app, keep_root=args.keep_root)
    assertions = Assertions(evidence)
    try:
        fixture.setup(volume + rows)
        (fixture.root / "plan.json").write_text(json.dumps(plan, indent=2))
        expected = {
            "rows": len(rows),
            "defaultIds": [row["id"] for row in display],
            "volumeIds": [row["id"] for row in list(reversed(volume))[:5000]],
            "alphaIds": [row["id"] for row in alpha_rows],
            "errorIds": [row["id"] for row in error_visible],
            "targets": targets,
            "redactedId": targets["redacted"],
            "multilineId": targets["multiline"],
            "sameTsId": targets["same_ts"],
            "sideEffectAlphaId": str(uuid5(NAMESPACE_URL, "agent2ssh-m13-audit-45")),
        }
        (fixture.root / "expected.json").write_text(json.dumps(expected, indent=2))
        shutil.copy2(fixture.root / "plan.json", evidence / "plan.json")
        shutil.copy2(fixture.root / "expected.json", evidence / "expected.json")
        if args.protocol_only:
            protocol_checks(fixture, rows, volume, plan, assertions, evidence)
            if args.swift_live:
                watcher = threading.Thread(target=fixture.delay_watcher, daemon=True)
                watcher.start()
                test_env = dict(fixture.base_env,
                                PATH=f"{fixture.bin}:{fixture.base_env.get('PATH', os.defpath)}",
                                AGENT2SSH_CONFIG_DIR=str(fixture.profile),
                                AGENT2SSH_DAEMON_ADDR=f"127.0.0.1:{fixture.proxy.port}",
                                AGENT2SSH_NATIVE_CLI=str(fixture.fixture_app / "Contents/Helpers/agent2ssh"),
                                AGENT2SSH_M13_ROOT=str(fixture.root))
                swift = subprocess.run(
                    ["swift", "test", "--build-system", "native", "--package-path", "apps/macos",
                     "--disable-automatic-resolution", "--jobs", "3", "--filter", "PM13AuditLiveTests"],
                    env=test_env, cwd=str(PROJECT.parents[1]),
                    capture_output=True, text=True, timeout=300)
                (evidence / "swift-live.log").write_text(
                    f"exit={swift.returncode}\n--- stdout ---\n{swift.stdout}\n--- stderr ---\n{swift.stderr}\n")
                print(swift.stdout[-4000:], end="")
                if swift.stderr:
                    print(swift.stderr[-2000:], end="", file=sys.stderr)
                assertions.check("swift-live-exit-zero", swift.returncode == 0, f"exit={swift.returncode}")
                summary = next((line for line in (swift.stdout + "\n" + swift.stderr).splitlines()
                                if "Test run with" in line), "missing Test run summary")
                assertions.check("swift-live-ran-tests",
                                 "Test run with" in summary and "passed" in summary,
                                 summary.strip())
                assertions.check("swift-live-daemon-switch-observed",
                                 fixture.switched_pid is not None
                                 and fixture.switched_pid != fixture.initial_pid,
                                 f"{fixture.initial_pid} -> {fixture.switched_pid}")
            proxy_log = fixture.root / "proxy-requests.log"
            if proxy_log.exists():
                shutil.copy2(proxy_log, evidence / "proxy-requests.log")
                request_lines = [line.split(" ", 1) for line in
                                 proxy_log.read_text().splitlines() if line]
                non_get = [(m, p) for m, p in request_lines if m != "GET"]
                forbidden = [(m, p) for m, p in request_lines
                             if any(token in p for token in ("/exec", "/local-exec", "/approvals/"))
                             and not p.startswith("/audit")]
                assertions.check("zero-non-get-requests", not non_get, str(non_get[:5]))
                assertions.check("zero-exec-or-approval-requests", not forbidden, str(forbidden[:5]))
            shutil.copy2(fixture.audit_path, evidence / "audit-seed.jsonl")
            assertions.check("audit-log-unchanged",
                             hashlib.sha256(fixture.audit_path.read_bytes()).hexdigest() == fixture.audit_before,
                             f"lines={len(fixture.audit_path.read_text().splitlines())}")
            assertions.check("audit-row-count-matches-seeded-data",
                             len(fixture.audit_path.read_text().splitlines()) == len(volume) + len(rows))
            fingerprints = {"app": str(app)}
            for relative in ("Contents/MacOS/Agent2SSHNative", "Contents/Helpers/agent2ssh",
                             "Contents/Helpers/agent2ssh-daemon", "Contents/Helpers/agent2ssh-mcp",
                             "Contents/Info.plist"):
                path = app / relative
                fingerprints[relative] = sha256(path) if path.exists() else None
            (evidence / "fingerprints.json").write_text(json.dumps(fingerprints, indent=2))
            (evidence / "observed.json").write_text(json.dumps({
                "mode": "protocol-only" + ("+swift-live" if args.swift_live else ""),
                "fixtureRoot": str(fixture.root),
                "daemonInitialPID": fixture.initial_pid,
                "daemonSwitchedPID": fixture.switched_pid,
                "daemonPort": fixture.port,
                "proxyPort": fixture.proxy.port,
                "rowsSeeded": len(volume) + len(rows),
                "defaultLoaded": len(display),
                "defaultShown": len(default_page),
                "alphaCount": len(alpha_rows),
                "errorVisible": len(error_visible),
                "targets": targets,
                "plan": plan,
                "expected": expected,
            }, indent=2, ensure_ascii=False))
            assertions.finish()
            return
        # Confirm the daemon really serves the seeded rows newest-first and caps at 50.
        token = (fixture.profile / "daemon.token").read_text().strip()

        def daemon_get(path):
            request = Request(f"http://127.0.0.1:{fixture.port}{path}",
                              headers={"Authorization": f"Bearer {token}"})
            try:
                with urlopen(request, timeout=10) as response:
                    body = response.read()
                    content_type = response.headers.get("Content-Type", "")
                    return response.status, body, content_type
            except HTTPError as error:
                return error.code, error.read(), ""

        status, body, _ = daemon_get("/audit?limit=50")
        direct_rows = json.loads(body) if status == 200 else []
        assertions.check("direct-daemon-audit-cap-50",
                         status == 200 and len(direct_rows) == 50 and [r["id"] for r in direct_rows] == [r["id"] for r in default_page],
                         f"status={status} rows={len(direct_rows)}")

        fixture.launch_app(outdir)
        time.sleep(1.5)
        if fixture.app_process.poll() is not None:
            raise RuntimeError(f"app exited early: {fixture.app_process.returncode}")
        threading.Thread(target=fixture.delay_watcher, daemon=True).start()

        driver = subprocess.run(
            ["swift", str(UI_DRIVER), str(fixture.app_process.pid), str(fixture.root),
             str(evidence), str(outdir)],
            capture_output=True, text=True, timeout=420)
        (evidence / "driver.log").write_text(
            f"exit={driver.returncode}\n--- stdout ---\n{driver.stdout}\n--- stderr ---\n{driver.stderr}\n")
        print(driver.stdout, end="")
        if driver.stderr:
            print(driver.stderr, end="", file=sys.stderr)
        assertions.check("ui-driver-exit-zero", driver.returncode == 0, f"exit={driver.returncode}")

        report_path = evidence / "driver-report.json"
        report = json.loads(report_path.read_text()) if report_path.exists() else {}
        assertions.check("driver-report-has-no-failures", not report.get("failures"),
                         str(report.get("failures")))

        # Copy seed + proxy log + plan for evidence.
        shutil.copy2(fixture.root / "plan.json", evidence / "plan.json")
        shutil.copy2(fixture.root / "proxy-requests.log", evidence / "proxy-requests.log")
        shutil.copy2(fixture.audit_path, evidence / "audit-seed.jsonl")

        # ── Zero execution / proxy audit ───────────────────────────────────
        requests = [line.split(" ", 1) for line in
                    (fixture.root / "proxy-requests.log").read_text().splitlines() if line]
        non_get = [(m, p) for m, p in requests if m != "GET"]
        forbidden = [(m, p) for m, p in requests
                     if any(token in p for token in ("/exec", "/local-exec", "/approvals/", "/terminal/"))
                     and not p.startswith("/audit")]
        assertions.check("zero-non-get-requests", not non_get, str(non_get[:5]))
        assertions.check("zero-exec-or-approval-requests", not forbidden, str(forbidden[:5]))
        export_requests = [p for m, p in requests if p.startswith("/audit/export")]
        assertions.check("server-export-requests-observed", len(export_requests) == 7,
                         f"{len(export_requests)}: {export_requests}")
        export_queries = [parse_qs(urlsplit(path).query) for path in export_requests]
        assertions.check("server-export-requests-are-bounded",
                         len(export_queries) == 7 and all(q.get("limit") == ["5000"]
                             and "since" in q and "until" in q for q in export_queries))
        assertions.check("audit-log-unchanged", hashlib.sha256(fixture.audit_path.read_bytes()).hexdigest() == fixture.audit_before,
                         f"lines={len(fixture.audit_path.read_text().splitlines())}")
        assertions.check("audit-row-count-matches-seeded-data",
                         len(fixture.audit_path.read_text().splitlines()) == len(volume) + len(rows))

        # ── Driver UI observations ─────────────────────────────────────────
        def report_contains(key, needles):
            value = str(report.get(key, ""))
            missing = [n for n in needles if n not in value]
            assertions.check(f"ui-{key}", not missing,
                             f"actual={value!r} missing={missing}" if missing else value)

        report_contains("initialStatus", [f"已载入 {len(display)} / 5000", f"显示 {len(default_page)}"])
        assertions.check("initial-sample-below-cap", not report.get("initialCapNote"))
        report_contains("initialAppliedScope", ["起始", "结束"])
        report_contains("progressiveStatus", [f"显示 {len(display)}"])
        report_contains("riskChartStatus", [f"匹配 {plan['lowRiskCount']} ·"])
        report_contains("sourceChartStatus", [f"匹配 {plan['lowRiskMCPCount']} ·"])
        report_contains("hostChartStatus", [f"匹配 {plan['lowRiskMCPAlphaCount']} ·"])
        report_contains("columnsRestored", ["主机", "来源", "时间", "命令", "决策", "结果", "退出码", "风险"])
        assertions.check("columns-without-source-hides-source", "来源" not in str(report.get("columnsWithoutSource", "")),
                         str(report.get("columnsWithoutSource")))
        report_contains("narrowNote", ["窄窗已自动收起列"])
        narrow_columns = str(report.get("narrowColumns", ""))
        assertions.check("narrow-hidden-secondary-columns",
                         "来源" not in narrow_columns and "风险" not in narrow_columns,
                         narrow_columns)
        assertions.check("columns-restored-after-widen",
                         "来源" in str(report.get("columnsAfterWiden", "")),
                         str(report.get("columnsAfterWiden")))
        report_contains("draftNote", ["筛选草稿尚未提交"])
        report_contains("appliedScopeBeforeQuery", ["起始", "结束"])
        report_contains("alphaStatus", [f"已载入 {len(alpha_rows)} / 5000", f"显示 {len(alpha_rows)}"])
        report_contains("alphaAppliedScope", ["主机 alpha"])
        assertions.check("alpha-filter-has-no-cap-note", str(report.get("alphaCapNote", "")) == "",
                         str(report.get("alphaCapNote")))
        report_contains("serverJSONLNotice", ["已导出", str(len(alpha_rows)), "JSONL"])
        report_contains("serverCSVNotice", ["已导出", str(len(alpha_rows)), "CSV"])
        report_contains("draftIgnoredNotice", ["已导出", str(len(alpha_rows))])
        report_contains("resultFilterNote", ["本地样本筛选", "结果", "出错"])
        report_contains("errorFilteredStatus", [f"显示 {len(error_visible)}"])
        report_contains("errorFilteredExportScope", ["已禁用", "本地筛选"])
        assertions.check("server-export-disabled-under-local-filter",
                         report.get("serverExportEnabledWithLocalFilter") is False,
                         str(report.get("serverExportEnabledWithLocalFilter")))
        report_contains("localCSVNotice", ["已导出", str(len(error_visible)), "CSV"])
        report_contains("selectionAllVisible", [f"已选 {len(error_visible)} 条"])
        report_contains("selectionThree", ["已选 3 条"])
        report_contains("copySelectedNotice", ["已复制所选 3 条", "未执行"])
        report_contains("copyAllVisibleNotice", ["已复制所选", "未执行"])
        assertions.check("single-detail-still-visible", report.get("detailVisible") is True,
                         str(report.get("detailVisible")))
        report_contains("deniedNotice", ["没有导出权限", "403"])
        report_contains("oldNotice", ["版本不支持", "404"])
        report_contains("failNotice", ["导出失败"])
        report_contains("cancelNotice", ["已取消导出"])
        report_contains("switchNotice", ["daemon 已切换"])
        report_contains("switchNoticeAfterRelease", ["daemon 已切换"])
        for name in ("denied.jsonl", "old.jsonl", "fail.jsonl", "switch-late.jsonl"):
            assertions.check(f"no-file-{name}", not (outdir / name).exists(),
                             str(outdir / name))

        # ── Server JSONL export ────────────────────────────────────────────
        expected_by_id = {row["id"]: canonical_expected(row) for row in rows}
        seed_by_id = {row["id"]: row for row in rows}
        server_jsonl = outdir / "server-filtered.jsonl"
        assertions.check("server-jsonl-exists", server_jsonl.exists())
        if server_jsonl.exists():
            lines = server_jsonl.read_text().splitlines()
            objects = [json.loads(line) for line in lines]
            assertions.check("server-jsonl-count",
                             len(objects) == len(alpha_rows),
                             f"{len(objects)} vs {len(alpha_rows)}")
            assertions.check("server-jsonl-id-order",
                             [o.get("id") for o in objects] == [r["id"] for r in alpha_rows])
            mismatches = []
            for obj in objects:
                problem = objects_equal(obj, expected_by_id.get(obj.get("id")), obj.get("id", "?"))
                if problem:
                    mismatches.append(problem)
            assertions.check("server-jsonl-fields-and-values", not mismatches, str(mismatches[:3]))
            redacted = next((o for o in objects if o.get("id") == targets["redacted"]), None)
            assertions.check("server-jsonl-redaction-preserved",
                             redacted is not None and "<REDACTED:bearer>" in redacted.get("command", "")
                             and "审计,引号" in redacted.get("command", ""),
                             str(redacted and redacted.get("command")))
            side_effect = next((o for o in objects if o.get("id") == str(uuid5(NAMESPACE_URL, "agent2ssh-m13-audit-45"))), None)
            assertions.check("server-jsonl-unmodeled-field-preserved",
                             side_effect is not None and side_effect.get("side_effect") == "只读检查",
                             str(side_effect and side_effect.get("side_effect")))
            newline_row = next((o for o in objects if o.get("id") == targets["multiline"]), None)
            assertions.check("server-jsonl-multiline-and-chinese",
                             newline_row is not None and "\n第二行" in newline_row.get("command", "")
                             and "引号" in newline_row.get("command", ""),
                             str(newline_row and newline_row.get("command")))

        # ── Server CSV export ──────────────────────────────────────────────
        server_csv = outdir / "server-filtered.csv"
        assertions.check("server-csv-exists", server_csv.exists())
        if server_csv.exists():
            records = parse_csv(server_csv.read_text())
            assertions.check("server-csv-header", records and records[0] == [
                "id", "timestamp", "host", "command", "exit_code", "duration_ms",
                "risk_level", "reason", "change_id", "source"], str(records[0] if records else None))
            body_rows = records[1:]
            assertions.check("server-csv-count", len(body_rows) == len(alpha_rows),
                             f"{len(body_rows)} vs {len(alpha_rows)}")
            assertions.check("server-csv-id-order",
                             [r[0] for r in body_rows] == [r["id"] for r in alpha_rows])
            csv_mismatches = []
            for record in body_rows:
                expected = expected_csv_fields(seed_by_id[record[0]]) if record[0] in seed_by_id else None
                if expected is None or not csv_row_equal(record, expected):
                    csv_mismatches.append((record[0], record, expected))
            assertions.check("server-csv-fields-values-escaping", not csv_mismatches, str(csv_mismatches[:1]))

        # ── Draft-ignored export ───────────────────────────────────────────
        draft_jsonl = outdir / "draft-ignored.jsonl"
        assertions.check("draft-export-exists", draft_jsonl.exists())
        if draft_jsonl.exists():
            draft_objects = [json.loads(line) for line in draft_jsonl.read_text().splitlines()]
            assertions.check("draft-export-uses-applied-alpha-only",
                             [o.get("id") for o in draft_objects] == [r["id"] for r in alpha_rows]
                             and all(o.get("host") == "alpha" for o in draft_objects),
                             f"count={len(draft_objects)} hosts={sorted({o.get('host') for o in draft_objects})}")

        # ── Local visible export under result filter ──────────────────────
        local_csv = outdir / "local-visible-error.csv"
        assertions.check("local-csv-exists", local_csv.exists())
        if local_csv.exists():
            local_records = parse_csv(local_csv.read_text())
            body = local_records[1:] if local_records else []
            assertions.check("local-csv-header", local_records and local_records[0] == [
                "id", "timestamp", "host", "command", "exit_code", "duration_ms",
                "risk_level", "reason", "change_id", "source"])
            assertions.check("local-csv-count-and-order",
                             [r[0] for r in body] == [r["id"] for r in error_visible],
                             f"{len(body)} vs {len(error_visible)}")
            local_mismatch = []
            for record in body:
                expected = expected_csv_fields(seed_by_id[record[0]])
                if not csv_row_equal(record, expected):
                    local_mismatch.append((record[0], record, expected))
            assertions.check("local-csv-fields-values-escaping", not local_mismatch, str(local_mismatch[:1]))
            local_objects = []
            for record in body:
                local_objects.append(seed_by_id[record[0]])
            assertions.check("local-csv-has-multiline-quoted-command",
                             any("\n" in r[3] for r in body) and any("," in r[3] and '"' in r[3] for r in body),
                             str([r[3] for r in body[:2]]))

        # ── Clipboard copies ──────────────────────────────────────────────
        clipboard_all = evidence / "clipboard-all-visible.json"
        assertions.check("clipboard-all-visible-exists", clipboard_all.exists())
        if clipboard_all.exists():
            copied = json.loads(clipboard_all.read_text())
            assertions.check("clipboard-all-visible-order-and-count",
                             isinstance(copied, list) and [o.get("id") for o in copied] == [r["id"] for r in error_visible],
                             f"count={len(copied) if isinstance(copied, list) else copied}")
            bad = [objects_equal(obj, expected_by_id.get(obj.get("id")), obj.get("id", "?"))
                   for obj in copied]
            bad = [b for b in bad if b]
            assertions.check("clipboard-all-visible-raw-fields", not bad, str(bad[:3]))
            red = next((o for o in copied if o.get("id") == targets["redacted"]), None)
            assertions.check("clipboard-all-visible-redaction-preserved",
                             red is not None and "<REDACTED:bearer>" in red.get("command", ""),
                             str(red and red.get("command")))

        clipboard_selected = evidence / "clipboard-selected.json"
        assertions.check("clipboard-selected-exists", clipboard_selected.exists())
        if clipboard_selected.exists():
            copied = json.loads(clipboard_selected.read_text())
            expected_order = [row["id"] for row in display if row["id"] in set(targets.values())]
            assertions.check("clipboard-selected-display-order",
                             isinstance(copied, list) and [o.get("id") for o in copied] == expected_order,
                             f"actual={[o.get('id') for o in copied] if isinstance(copied, list) else copied} expected={expected_order}")
            assertions.check("clipboard-selected-id-set",
                             {o.get("id") for o in copied} == set(targets.values())
                             and len(copied) == 3)
            bad = [objects_equal(obj, expected_by_id.get(obj.get("id")), obj.get("id", "?"))
                   for obj in copied]
            bad = [b for b in bad if b]
            assertions.check("clipboard-selected-preserves-raw-fields-nulls-and-extra",
                             not bad, str(bad[:3]))
            by_id = {o.get("id"): o for o in copied}
            red = by_id.get(targets["redacted"], {})
            assertions.check("clipboard-selected-redacted-and-comma-quotes",
                             "<REDACTED:bearer>" in red.get("command", "")
                             and "审计,引号" in red.get("command", "")
                             and red.get("reason") is None
                             and 'CHG"43"' == red.get("change_id"),
                             str(red))
            multi = by_id.get(targets["multiline"], {})
            assertions.check("clipboard-selected-multiline-chinese-preserved",
                             "\n第二行" in multi.get("command", "")
                             and "第一行, 中文" in multi.get("command", "")
                             and '"引号"' in multi.get("command", ""),
                             str(multi.get("command")))
            same = by_id.get(targets["same_ts"], {})
            assertions.check("clipboard-selected-same-ts-group-distinct-id",
                             same.get("ts") is not None and same.get("host") == "alpha"
                             and same.get("id") == str(uuid5(NAMESPACE_URL, "agent2ssh-m13-audit-32")),
                             str(same.get("id")))
            assertions.check("clipboard-selected-json-is-pretty-array",
                             clipboard_selected.read_text().lstrip().startswith("[")
                             and clipboard_selected.read_text().count("\n") >= 3)

        # ── Daemon switch fact ────────────────────────────────────────────
        assertions.check("daemon-switch-pid-changed",
                         fixture.switched_pid is not None and fixture.switched_pid != fixture.initial_pid,
                         f"{fixture.initial_pid} -> {fixture.switched_pid}")
        assertions.check("daemon-health-config-dir",
                         Path(fixture.health["config_dir"]).resolve() == fixture.profile.resolve()
                         and fixture.health["pid"] == fixture.daemon.pid,
                         f"pid={fixture.health['pid']} dir={fixture.health['config_dir']}")

        # Record package/binary hashes in evidence for the handoff receipt.
        fingerprints = {"app": str(app)}
        for relative in ("Contents/MacOS/Agent2SSHNative", "Contents/Helpers/agent2ssh",
                         "Contents/Helpers/agent2ssh-daemon", "Contents/Helpers/agent2ssh-mcp",
                         "Contents/Info.plist"):
            path = app / relative
            fingerprints[relative] = sha256(path) if path.exists() else None
        (evidence / "fingerprints.json").write_text(json.dumps(fingerprints, indent=2))
        (evidence / "observed.json").write_text(json.dumps({
            "fixtureRoot": str(fixture.root),
            "daemonInitialPID": fixture.initial_pid,
            "daemonSwitchedPID": fixture.switched_pid,
            "daemonPort": fixture.port,
            "proxyPort": fixture.proxy.port,
            "proxyRequests": len(requests),
            "exportRequests": len(export_requests),
            "rowsSeeded": len(volume) + len(rows),
            "defaultLoaded": len(display),
            "defaultShown": len(default_page),
            "alphaCount": len(alpha_rows),
            "errorVisible": len(error_visible),
            "targets": targets,
            "expectedSelectedOrder": [row["id"] for row in display if row["id"] in set(targets.values())],
            "driverReport": report,
        }, indent=2, ensure_ascii=False))
        assertions.finish()
    finally:
        fixture.close()
        if not args.keep_root and not assertions.failures:
            shutil.rmtree(fixture.root, ignore_errors=True)
        elif fixture.root.exists():
            print(f"Fixtures kept for inspection: {fixture.root}")
        lock.release()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--lock-root", type=Path, default=DEFAULT_LOCK_ROOT)
    parser.add_argument("--keep-root", action="store_true")
    parser.add_argument("--protocol-only", action="store_true",
                        help="skip the real window driver (used when the screen is locked)")
    parser.add_argument("--swift-live", action="store_true",
                        help="with --protocol-only, also run PM13AuditLiveTests against the fixture daemon")
    args = parser.parse_args()
    app = args.app.resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    run(args)


if __name__ == "__main__":
    main()
