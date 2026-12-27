#!/usr/bin/env python3
"""Bounded native-package sidecar exercise through two loopback fault relays."""
import argparse
import base64
from contextlib import ExitStack
import http.client
import json
import os
from pathlib import Path
import re
import runpy
import select
import socket
from socketserver import BaseRequestHandler, ThreadingTCPServer
from statistics import median
import subprocess
import sys
import tempfile
import threading
import time
from urllib.request import Request
import uuid

from smoke import DEFAULT_APP


FIXTURE = runpy.run_path(str(Path(__file__).with_name("m5-remote-workflow.py")))
Endpoint, websocket = (FIXTURE[key] for key in ("Endpoint", "websocket"))


class Relay(ThreadingTCPServer):
    """Silence traffic while leaving established TCP sockets open, or sever both ends."""
    daemon_threads = True

    def __init__(self, port, *, silence_file=None):
        super().__init__(("127.0.0.1", 0), RelayConnection)
        self.port = port
        self.silence_file = silence_file
        self.silent = threading.Event()
        self.lock = threading.Lock()
        self.connections = set()
        self.accepted = 0
        self.discarded = 0

    def sever(self):
        with self.lock:
            for pair in self.connections:
                for stream in pair:
                    try:
                        stream.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass

    def counters(self):
        with self.lock:
            return {"accepted": self.accepted, "active": len(self.connections), "discarded_bytes": self.discarded}


class RelayConnection(BaseRequestHandler):
    def handle(self):
        relay = self.server
        with socket.create_connection(("127.0.0.1", relay.port), timeout=3) as upstream:
            self.request.settimeout(3)
            pair = (self.request, upstream)
            with relay.lock:
                relay.accepted += 1
                relay.connections.add(pair)
            try:
                while True:
                    for source in select.select(pair, [], [], 0.25)[0]:
                        data = source.recv(65536)
                        if not data:
                            return
                        if relay.silent.is_set() or (relay.silence_file and relay.silence_file.exists()):
                            with relay.lock:
                                relay.discarded += len(data)
                        else:
                            pair[source is self.request].sendall(data)
            except OSError:
                return
            finally:
                with relay.lock:
                    relay.connections.remove(pair)


def start_relay(stack, port, *, silence_file=None):
    relay = stack.enter_context(Relay(port, silence_file=silence_file))
    worker = threading.Thread(target=relay.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
    worker.start()

    def stop():
        relay.sever()
        relay.shutdown()
        worker.join(timeout=2)

    stack.callback(stop)
    return relay


def emit(stage, **values):
    print(json.dumps({"stage": stage, **values}, sort_keys=True), flush=True)


def until(label, predicate, seconds=8):
    deadline = time.monotonic() + seconds
    while True:
        result = predicate()
        if result:
            return result
        if time.monotonic() >= deadline:
            raise AssertionError(f"{label}: did not complete within {seconds}s")
        time.sleep(0.05)


def shell_echo(terminal, index):
    begin = time.monotonic()
    terminal.send_binary(f"printf 'M8_PID_%s_{index}\\n' \"$$\"\r".encode())
    text = b""
    deadline = begin + 5
    while time.monotonic() < deadline:
        terminal.settimeout(max(0.05, deadline - time.monotonic()))
        frame = terminal.recv()
        assert isinstance(frame, bytes), f"terminal echo returned {frame!r}"
        text += frame
        match = re.search(rb"M8_PID_(\d+)_" + str(index).encode() + rb"\r?\n", text)
        if match:
            return int(match[1]), round((time.monotonic() - begin) * 1000, 2)
    raise AssertionError("PTY echo deadline")


def sample(pid):
    rss = subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "rss="], text=True, timeout=5).strip()
    descriptors = subprocess.check_output(
        ["/usr/sbin/lsof", "-nP", "-p", str(pid), "-Fn"], text=True, timeout=5,
    )
    return {"rss_kib": int(rss), "fd_count": sum(bool(re.match(r"f\d+$", line)) for line in descriptors.splitlines())}


def elapsed_ms(start):
    return round((time.monotonic() - start) * 1000, 2)


def summaries(values):
    ordered = sorted(values)
    return {"n": len(values), "median_ms": median(values), "p95_ms": ordered[(95 * len(values) - 1) // 100],
            "max_ms": max(values)}


def pid_gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def open_terminal(stack, endpoint):
    started = time.monotonic()
    terminal = endpoint.terminal("")
    stack.callback(terminal.close, timeout=0.5)
    hello = json.loads(terminal.recv())
    assert hello["type"] == "connected", hello
    return terminal, hello["terminal_id"], elapsed_ms(started)


def cli_known_hosts(endpoint, relay_port):
    hosts = endpoint.profile / "hosts.json"
    config = json.loads(hosts.read_text())
    for item in config["hosts"]:
        item["port"] = relay_port
    hosts.write_text(json.dumps(config))
    entry = endpoint.root / "known_hosts"
    entry.write_text(entry.read_text().replace(f":{endpoint.ssh_port} ", f":{relay_port} "))
    subprocess.run([endpoint.helpers / "agent2ssh", "known-hosts", "import", "--path", entry],
                   env=endpoint.env, stdout=endpoint.log, stderr=endpoint.log, timeout=15, check=True)


def read_sse(stream, event_type):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        line = stream.readline()
        if not line:
            raise AssertionError(f"SSE ended before {event_type}")
        if line.startswith(b"data:"):
            event = json.loads(line[5:])
            if event["event_type"] == event_type:
                return event
    raise AssertionError(f"SSE deadline for {event_type}")


def events(endpoint, relay):
    req = Request(f"http://127.0.0.1:{relay.server_address[1]}/events/stream",
                  headers={"Authorization": f"Bearer {endpoint._token}", "Accept": "text/event-stream"})
    return endpoint.opener.open(req, timeout=5)


def task(endpoint, request_id):
    return next((row for row in endpoint.request("/tasks")["tasks"]
                 if row["request_id"] == request_id), None)


def measure_tasks(endpoint, relay, ssh):
    with events(endpoint, relay) as stream:
        connected = read_sse(stream, "stream_connected")["id"]
        relay.sever()
        try:
            # urllib may still hold the end of the initial SSE frame or a
            # keepalive. Drain it until EOF or incomplete chunk after the cut.
            stream.read()
        except (ConnectionResetError, http.client.IncompleteRead):
            pass

    identifier = str(uuid.uuid4())
    body = {"host": "poc", "command": "printf 'm8-offline-output\\n'", "request_id": identifier}
    job = endpoint.request("/tasks", body)
    route = "/tasks/" + job["task_id"]
    until("offline task completed", lambda: endpoint.request(route)["finished"])
    opened = time.monotonic()
    with events(endpoint, relay) as stream:
        assert read_sse(stream, "stream_connected")["id"] != connected
        seen = elapsed_ms(opened)
        offset = 0
        output = bytearray()
        for _ in range(5):
            page = endpoint.request(route + "/output", {"stdout_offset": offset, "max_bytes": 5})["stdout"]
            chunk = base64.b64decode(page["content_base64"], validate=True)
            assert page["offset"] == offset and page["next_offset"] == offset + len(chunk), page
            output.extend(chunk)
            offset = page["next_offset"]
            if not chunk:
                break
        else:
            raise AssertionError("output pagination exceeded the expected five reads")
        assert output == b"m8-offline-output\n", output
    emit("sse_gap", reconnected_ms=seen, reread_bytes=len(output))

    identifier = str(uuid.uuid4())
    body = {"host": "poc", "request_id": identifier, "timeout_secs": 12,
            "command": "echo dispatched >> events; sleep 6; echo finished"}
    job = endpoint.request("/tasks", body)
    route = "/tasks/" + job["task_id"]
    until("payload dispatched", lambda: endpoint.markers() == ["dispatched"])
    started = time.monotonic()
    ssh.sever()
    def finished():
        result = endpoint.request(route + "/result")
        return result if result["finished"] else None

    result = until("unknown terminal outcome", finished)
    assert result["dispatched"] and result["outcome_unknown"], result
    read_ms = elapsed_ms(started)
    assert task(endpoint, identifier)["task_id"] == job["task_id"]
    transports = ssh.counters()["accepted"]
    duplicate = endpoint.request("/tasks", body)
    assert duplicate["task_id"] == job["task_id"] and not duplicate["created"], duplicate
    time.sleep(0.4)
    assert ssh.counters()["accepted"] == transports and endpoint.markers() == ["dispatched"]
    emit("unknown_outcome", observed_ms=read_ms, status=result["status"], executions=1, duplicate_reserved=False)


def run_protocol(endpoint, ssh, http, args):
    daemon = endpoint.process
    failures = []
    reset = lambda: endpoint.request("/sessions/usage")["sessions"] == []
    emit("baseline", daemon=sample(daemon.pid), relay=ssh.counters())
    endpoint.request("/connections/poc/connect", {})
    retained = ssh.counters()["accepted"]
    for index in range(3):
        result = endpoint.request("/exec", {"host": "poc", "command": f"echo M8-EXEC-{index}"})
        assert result["stdout"] == f"M8-EXEC-{index}\n", result
    assert ssh.counters()["accepted"] == retained
    ssh.sever()
    until("lost retained transport closed", lambda: ssh.counters()["active"] == 0)
    started = time.monotonic()
    endpoint.request("/connections/poc/reconnect", {})
    reopened = elapsed_ms(started)
    result = endpoint.request("/exec", {"host": "poc", "command": "echo M8-RECONNECTED"})
    assert result["stdout"] == "M8-RECONNECTED\n", result
    assert ssh.counters()["accepted"] == retained + 1
    endpoint.request("/connections/poc/disconnect", {})
    until("retained transport closed", lambda: ssh.counters()["active"] == 0)
    emit("retained_exec", operations=4, tcp_connections=retained + 1, reconnect_ms=reopened)
    opens, echoes = [], []
    for i in range(args.cycles):
        with ExitStack() as tabs:
            left, left_id, left_ms = open_terminal(tabs, endpoint)
            right, right_id, right_ms = open_terminal(tabs, endpoint)
            assert left_id != right_id
            left_pid, left_echo = shell_echo(left, i)
            right_pid, right_echo = shell_echo(right, i)
            assert left_pid != right_pid
            opens.extend([left_ms, right_ms])
            echoes.extend([left_echo, right_echo])
            route = f"/sftp/terminal/{left_id}/client-bytes?host=poc"
            download = endpoint.request(route, {"operation": "download",
                                        "path": str(endpoint.files / "bytes 远程.bin"),
                                        "transfer_id": str(uuid.uuid4())})
            assert base64.b64decode(download["content_base64"], validate=True) == endpoint.payload
            target = endpoint.files / f"uploaded-{i}.bin"
            upload = endpoint.request(route, {"operation": "upload", "path": str(target), "replace": False,
                                      "content_base64": base64.b64encode(endpoint.payload).decode(),
                                      "transfer_id": str(uuid.uuid4())})
            assert upload["ok"] and target.read_bytes() == endpoint.payload
        until("terminal sessions return to zero", reset)
        until("PTY children gone", lambda: pid_gone(left_pid) and pid_gone(right_pid))
    started = time.monotonic()
    try:
        until("terminal transports reclaimed", lambda: ssh.counters()["active"] == 0, seconds=3)
    except AssertionError as error:
        failures.append(str(error))
    emit("terminal_churn", cleanup_ms=elapsed_ms(started), opens=summaries(opens), echo=summaries(echoes), file_round_trips=args.cycles,
         daemon=sample(daemon.pid), relay=ssh.counters())

    with ExitStack() as tabs:
        terminal, terminal_id, _ = open_terminal(tabs, endpoint)
        pid, _ = shell_echo(terminal, 10000)
        start = time.monotonic()
        time.sleep(args.seconds)
        again, latency = shell_echo(terminal, 10001)
        assert again == pid
        emit("idle_terminal", hold_seconds=round(time.monotonic() - start, 2), same_shell=True, echo_ms=latency,
             daemon=sample(daemon.pid))
        ssh.silent.set()
        started = time.monotonic()
        try:
            terminal.settimeout(args.fault_seconds)
            while True:
                elapsed = time.monotonic() - started
                if elapsed >= args.fault_seconds:
                    raise AssertionError("terminal still open")
                terminal.settimeout(args.fault_seconds - elapsed)
                opcode, _ = terminal.recv_data()
                if opcode == websocket.ABNF.OPCODE_CLOSE:
                    break
            emit("blackhole_detected", detection_ms=elapsed_ms(started), relay=ssh.counters())
        except websocket.WebSocketConnectionClosedException:
            emit("blackhole_detected", detection_ms=elapsed_ms(started), relay=ssh.counters())
        except (websocket.WebSocketTimeoutException, AssertionError) as error:
            failures.append("Silent SSH link kept the terminal open for the full deadline")
            emit("blackhole_timeout", seconds=round(time.monotonic() - started, 2), error=type(error).__name__,
                 daemon=sample(daemon.pid), relay=ssh.counters())
            ssh.sever()
        finally:
            ssh.silent.clear()
        until("lost terminal registration reclaimed", reset)
        until("lost shell process gone", lambda: pid_gone(pid))
        replacement, replacement_id, open_ms = open_terminal(tabs, endpoint)
        replacement_pid, _ = shell_echo(replacement, 10002)
        assert replacement_id != terminal_id and replacement_pid != pid
        emit("fresh_terminal", open_ms=open_ms, recovery_ms=elapsed_ms(started), relay=ssh.counters())
    until("recovered terminal closed", reset)
    until("recovered shell gone", lambda: pid_gone(replacement_pid))
    if ssh.counters()["active"] and failures:
        ssh.sever()
    measure_tasks(endpoint, http, ssh)
    until("relay closes all SSH streams", lambda: ssh.counters()["active"] == 0)
    emit("ending", daemon=sample(daemon.pid), relay=ssh.counters(), terminals=0)
    return failures


def native_workspace(endpoint, test_filter):
    test_log = endpoint.root / "swift.log"
    env = endpoint.env | {"AGENT2SSH_M8_05_ROOT": str(endpoint.root)}
    command = ["swift", "test", "--package-path", Path(__file__).resolve().parents[1], "--jobs", "3",
               "--disable-automatic-resolution", "--filter", test_filter]
    started = time.monotonic()
    try:
        with test_log.open("wb") as log:
            subprocess.run(command, env=env, stdout=log, stderr=log, check=True, timeout=300)
    finally:
        print(test_log.read_text(errors="replace"), file=sys.stderr, flush=True)
    emit("native_workspace", elapsed_ms=elapsed_ms(started))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--seconds", type=int, default=45, help="idle terminal observation duration")
    parser.add_argument("--fault-seconds", type=int, default=28, help="silent SSH detection deadline")
    parser.add_argument("--cycles", type=int, default=8, help="two simultaneous terminals per cycle")
    parser.add_argument("--swift-live", action="store_true", help="also drive the native Workspace without a window")
    parser.add_argument("--swift-live-filter", default="M8TerminalLiveTests",
                        help="Swift test filter when --swift-live is used")
    args = parser.parse_args()
    if not (1 <= args.seconds <= 3600 and 1 <= args.fault_seconds <= 90 and 1 <= args.cycles <= 100):
        parser.error("Use 1–3600 idle seconds, 1–90 fault seconds and 1–100 cycles")
    helpers = args.app.resolve() / "Contents/Helpers"
    for name in ("agent2ssh", "agent2ssh-daemon"):
        if not os.access(helpers / name, os.X_OK):
            parser.error(f"missing executable {helpers / name}")
    started = time.monotonic()
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="a8-05-") as directory:
        try:
            with ExitStack() as stack:
                endpoint = Endpoint(stack, helpers, Path(directory), "profile")
                ssh = start_relay(stack, endpoint.ssh_port, silence_file=endpoint.root / "swift-ssh-silent")
                http = start_relay(stack, int(endpoint.addr.rsplit(":", 1)[1]))
                cli_known_hosts(endpoint, ssh.server_address[1])
                endpoint.start()
                emit("fixture", executable=str(helpers / "agent2ssh-daemon"), version=endpoint.health["version"],
                     daemon_pid=endpoint.process.pid, sshd_pid=endpoint.ssh.pid)
                failures = run_protocol(endpoint, ssh, http, args)
                if args.swift_live:
                    native_workspace(endpoint, args.swift_live_filter)
                with ExitStack() as clients:
                    terminal, _, _ = open_terminal(clients, endpoint)
                    shell_pid, _ = shell_echo(terminal, 11000)
                    live_events = clients.enter_context(events(endpoint, http))
                    read_sse(live_events, "stream_connected")
                    shutdown = time.monotonic()
                    endpoint.process.terminate()
                    terminal.settimeout(5)
                    while isinstance(frame := terminal.recv(), bytes):
                        pass
                    message = json.loads(frame)
                    assert message["type"] == "shutdown", message
                    assert terminal.recv_data()[0] == websocket.ABNF.OPCODE_CLOSE
                    assert live_events.read().strip() in (b"", b": keep-alive")
                    assert endpoint.process.wait(timeout=10) == 0
                    until("shutdown shell process gone", lambda: pid_gone(shell_pid))
                    until("shutdown closes SSH streams", lambda: ssh.counters()["active"] == 0)
                    emit("active_shutdown", elapsed_ms=elapsed_ms(shutdown), terminal_and_sse_open=True,
                         shell_gone=True, relay=ssh.counters())
            assert pid_gone(endpoint.process.pid) and pid_gone(endpoint.ssh.pid)
            emit("cleanup", elapsed_seconds=round(time.monotonic() - started, 2), daemon_gone=True, sshd_gone=True)
            if failures:
                raise AssertionError("; ".join(failures))
        except BaseException as error:
            emit("failed", error=str(error), elapsed_seconds=round(time.monotonic() - started, 2))
            raise


if __name__ == "__main__":
    main()
