#!/usr/bin/env python3
"""Run the macOS candidate's SSH, PTY, SFTP and SSE over two loopback paths."""

import argparse
import base64
from contextlib import ExitStack, suppress
import hashlib
import http.client
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
import traceback
import uuid
from urllib.parse import urlencode

SCRIPTS = Path(__file__).resolve().parent
M8 = runpy.run_path(str(SCRIPTS / "m8-05-live.py"))
Endpoint = M8["Endpoint"]
websocket = M8["websocket"]
start_relay = M8["start_relay"]
until = M8["until"]
shell_echo = M8["shell_echo"]
sample = M8["sample"]
pid_gone = M8["pid_gone"]
events = M8["events"]
read_sse = M8["read_sse"]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def configure_paths(endpoint, paths):
    """Register two aliases for the same temporary sshd via distinct relays."""
    hosts = endpoint.profile / "hosts.json"
    config = json.loads(hosts.read_text())
    original = next(host for host in config["hosts"] if host["name"] == "poc")
    config["hosts"] = [
        original | {"name": name, "port": relay.server_address[1]}
        for name, relay in paths.items()
    ]
    hosts.write_text(json.dumps(config))
    known = endpoint.root / "known_hosts"
    entry = known.read_text()
    known.write_text("".join(
        entry.replace(f":{endpoint.ssh_port} ", f":{relay.server_address[1]} ")
        for relay in paths.values()
    ))
    subprocess.run([endpoint.helpers / "agent2ssh", "known-hosts", "import", "--path", known],
                   env=endpoint.env, stdout=endpoint.log, stderr=endpoint.log, timeout=20, check=True)


def terminal(stack, endpoint, host, *, prefix="", expected_route=None):
    headers = {"Authorization": f"Bearer {endpoint._token}"}
    if expected_route is not None:
        headers["X-Agent2SSH-Terminal-Route"] = base64.b64encode(json.dumps(expected_route).encode()).decode()
    started = time.monotonic()
    ws = websocket.create_connection(
        f"ws://{endpoint.addr}{prefix}/terminal?{urlencode({'host': host})}",
        header=headers, timeout=12, suppress_origin=True,
    )
    stack.callback(ws.close, timeout=0.5)
    hello = json.loads(ws.recv())
    assert hello["type"] == "connected", hello
    return ws, hello["terminal_id"], round((time.monotonic() - started) * 1000, 2)


def round_trip(endpoint, host, terminal_id, cycle, *, client=None, prefix=""):
    client = client or endpoint
    route = f"{prefix}/sftp/terminal/{terminal_id}/client-bytes?{urlencode({'host': host})}"
    source = endpoint.files / "bytes 远程.bin"
    target = endpoint.files / f"m11-upload-{cycle}.bin"
    payload_hash = digest(endpoint.payload)

    def download(path):
        result = client.request(route, {
            "operation": "download", "path": str(path), "transfer_id": str(uuid.uuid4()),
        })
        return base64.b64decode(result["content_base64"], validate=True)

    content = download(source)
    assert digest(content) == payload_hash, "source SFTP download digest changed"
    upload = client.request(route, {
        "operation": "upload", "path": str(target), "replace": False,
        "content_base64": base64.b64encode(content).decode(), "transfer_id": str(uuid.uuid4()),
    })
    assert upload["ok"] and digest(target.read_bytes()) == payload_hash, "uploaded fixture digest changed"
    assert digest(download(target)) == payload_hash, "uploaded SFTP readback digest changed"
    return payload_hash


def stream_closed(stream):
    with suppress(ConnectionResetError, http.client.IncompleteRead):
        # Pending SSE events may still be buffered when the relay closes.
        stream.read()


def terminal_closed(ws, seconds):
    deadline = time.monotonic() + seconds
    try:
        while (remaining := deadline - time.monotonic()) > 0:
            ws.settimeout(remaining)
            if ws.recv_data()[0] == websocket.ABNF.OPCODE_CLOSE:
                return
    except websocket.WebSocketConnectionClosedException:
        return
    except websocket.WebSocketTimeoutException:
        pass
    raise AssertionError(f"terminal remained open beyond {seconds}s")


def task_result(endpoint, job):
    result = endpoint.request(f"/tasks/{job['task_id']}/result")
    return result if result["finished"] else None


def faulted_command(endpoint, host, relay, next_host, cycle):
    """Cut an acknowledged dispatch and check replay by request ID."""
    marker = f"dispatch-{cycle}"
    body = {"host": host, "request_id": str(uuid.uuid4()), "timeout_secs": 12,
            "command": f"echo {marker} >> events; sleep 6; echo finished"}
    previous = endpoint.markers()
    job = endpoint.request("/tasks", body)
    assert job["created"], job
    until("task really dispatched", lambda: endpoint.markers() == previous + [marker])
    relay.sever()
    result = until("interrupted task visible", lambda: task_result(endpoint, job))
    assert result["dispatched"] and result["outcome_unknown"], result
    before = relay.counters()["accepted"]
    duplicate = endpoint.request("/tasks", body)
    assert duplicate["task_id"] == job["task_id"] and not duplicate["created"], duplicate
    result = endpoint.request("/exec", {"host": next_host, "command": f"echo m11-recovered-{cycle}"})
    assert result["stdout"] == f"m11-recovered-{cycle}\n", result
    assert relay.counters()["accepted"] == before, "duplicate request acquired a new SSH transport"
    assert endpoint.markers() == previous + [marker], "duplicate request ran again"
    # One-shot exec may keep the alternate transport pooled. Explicitly
    # disconnect it before measuring post-cycle resource reclamation.
    endpoint.request(f"/connections/{next_host}/disconnect", {})
    return job["task_id"]


def exercise(endpoint, ssh, http, args, evidence):
    paths = list(ssh)
    session_usage = lambda: endpoint.request("/sessions/usage")["sessions"]
    old_stream_id = None
    samples = []

    for index in range(args.cycles):
        host = paths[index % len(paths)]
        other = paths[(index + 1) % len(paths)]
        before = {path: ssh[path].counters()["accepted"] for path in paths}
        with ExitStack() as clients:
            stream = clients.enter_context(events(endpoint, http[host]))
            stream_id = read_sse(stream, "stream_connected")["id"]
            assert stream_id != old_stream_id
            old_stream_id = stream_id
            left, first_id, open_ms = terminal(clients, endpoint, host)
            right, second_id, _ = terminal(clients, endpoint, host)
            assert first_id != second_id
            left_pid, _ = shell_echo(left, index * 2)
            right_pid, _ = shell_echo(right, index * 2 + 1)
            assert left_pid != right_pid
            sha256 = round_trip(endpoint, host, first_id, index)
            assert ssh[host].counters()["accepted"] > before[host], "active path was not used"
            assert ssh[other].counters()["accepted"] == before[other], "inactive path was used"
            job = faulted_command(endpoint, host, ssh[host], other, index)
            terminal_closed(left, args.fault_seconds)
            terminal_closed(right, args.fault_seconds)
            http[host].sever()
            stream_closed(stream)
            with events(endpoint, http[other]) as recovered:
                recovered_id = read_sse(recovered, "stream_connected")["id"]
                assert recovered_id != old_stream_id
                old_stream_id = recovered_id
                # Keep reading until both the new stream and the interrupted task
                # are observable through the service after switching paths.
                result = endpoint.request(f"/tasks/{job}/result")
                assert result["finished"] and result["outcome_unknown"], result

        until("no terminal registrations after switch", lambda: not session_usage())
        until("both severed shell processes gone", lambda: pid_gone(left_pid) and pid_gone(right_pid))
        until("no SSH streams after switch", lambda: all(not item.counters()["active"] for item in ssh.values()))
        until("no event streams after switch", lambda: all(not item.counters()["active"] for item in http.values()))
        resources = sample(endpoint.process.pid)
        samples.append(resources)
        evidence("cycle", cycle=index + 1, path=host, recovered_path=other, sha256=sha256, open_ms=open_ms,
                 one_dispatch=True, old_shells_gone=True, sessions=0, resources=resources,
                 ssh={path: ssh[path].counters() for path in paths},
                 sse={path: http[path].counters() for path in paths})

    # An idle session follows the cycles and stays on one sshd PID for the
    # full interval. Then stop forwarding packets on the same TCP socket.
    host = paths[0]
    with ExitStack() as clients:
        ws, old_id, _ = terminal(clients, endpoint, host)
        shell_pid, _ = shell_echo(ws, 10000)
        started = time.monotonic()
        time.sleep(args.seconds)
        again, latency = shell_echo(ws, 10001)
        assert again == shell_pid
        evidence("idle", seconds=round(time.monotonic() - started, 2), same_shell=True, echo_ms=latency)
        started = time.monotonic()
        ssh[host].silent.set()
        try:
            terminal_closed(ws, args.fault_seconds)
        finally:
            ssh[host].silent.clear()
        counters = ssh[host].counters()
        assert counters["discarded_bytes"] > 0, "silent relay discarded no SSH traffic"
        until("silent SSH shell process gone", lambda: pid_gone(shell_pid))
        until("silent SSH connection gone", lambda: not ssh[host].counters()["active"])
        evidence("silent_relay", seconds=round(time.monotonic() - started, 2), relay=counters)

        recovered, new_id, _ = terminal(clients, endpoint, host)
        new_pid, _ = shell_echo(recovered, 10002)
        assert new_id != old_id and new_pid != shell_pid
    until("recovered shell gone", lambda: pid_gone(new_pid))
    until("no terminal registrations after recovery", lambda: not session_usage())
    until("recovered connection gone", lambda: not ssh[host].counters()["active"])
    final = sample(endpoint.process.pid)
    # Ignore cache and allocator warmup in RSS. FD baseline includes the first
    # complete cycle, and two slots allow asynchronous socket housekeeping.
    assert final["fd_count"] <= samples[0]["fd_count"] + 2, (samples, final)
    assert samples[-1]["fd_count"] <= samples[0]["fd_count"] + 2, samples
    evidence("reclaimed", sessions=0, recovered_shell_gone=True,
             cycle_samples=samples, final=final)


def active_shutdown(endpoint, ssh, http, evidence):
    with ExitStack() as clients:
        ws, _, _ = terminal(clients, endpoint, "poc")
        shell_pid, _ = shell_echo(ws, 11000)
        stream = clients.enter_context(events(endpoint, http["poc"]))
        read_sse(stream, "stream_connected")
        endpoint.process.terminate()
        ws.settimeout(8)
        while isinstance(frame := ws.recv(), bytes):
            pass
        assert json.loads(frame)["type"] == "shutdown", frame
        terminal_closed(ws, 8)
        stream_closed(stream)
        assert endpoint.process.wait(timeout=10) == 0
        until("shutdown shell process gone", lambda: pid_gone(shell_pid))
        until("shutdown closes all relays", lambda: all(
            not item.counters()["active"] for item in [*ssh.values(), *http.values()]
        ))
        evidence("active_shutdown", service=endpoint.label,
                 terminal_closed=True, event_stream_closed=True, shell_gone=True)


def exercise_native_workspace(endpoint, out, evidence):
    env = endpoint.env | {"AGENT2SSH_M11_04_ROOT": str(endpoint.root.parent)}
    command = ["swift", "test", "--package-path", SCRIPTS.parent, "--jobs", "3",
               "--disable-automatic-resolution", "--filter", "M11SystemConnectionLiveTests"]
    log = out / "swift-live.log"
    with log.open("xb") as output:
        subprocess.run(command, env=env, stdout=output, stderr=subprocess.STDOUT, timeout=900, check=True)
    messages = log.read_text(errors="replace")
    assert "SIMULATED wake plus real loopback loss" in messages and "SIMULATED network change" in messages, log
    evidence("native_workspace", simulated_wake=True, simulated_network_event=True,
             registered_service=True, physical_wake=False, system_network_change=False)


def run(args, helpers, evidence):
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="a11-04-") as directory:
        root = Path(directory)
        pids = []
        try:
            with ExitStack() as stack:
                endpoint = Endpoint(stack, helpers, root, "local")
                ssh = {host: start_relay(stack, endpoint.ssh_port) for host in ("poc", "poc-alt")}
                http = {host: start_relay(stack, int(endpoint.addr.rsplit(":", 1)[1])) for host in ssh}
                configure_paths(endpoint, ssh)
                if args.swift_live:
                    peer = Endpoint(stack, helpers, root, "peer")
                    peer.start()
                    pids.extend([peer.process.pid, peer.ssh.pid])
                    peer_http = start_relay(stack, int(peer.addr.rsplit(":", 1)[1]),
                                            silence_file=root / "peer-http-silent")
                    peer.url = f"http://127.0.0.1:{peer_http.server_address[1]}"
                    endpoint.register(peer)
                endpoint.start()
                pids.extend([endpoint.process.pid, endpoint.ssh.pid])
                evidence("fixture", daemon_pid=endpoint.process.pid, sshd_pid=endpoint.ssh.pid,
                         version=endpoint.health["version"],
                         ssh_listener_ports={name: relay.server_address[1] for name, relay in ssh.items()},
                         sse_listener_ports={name: relay.server_address[1] for name, relay in http.items()})
                exercise(endpoint, ssh, http, args, evidence)
                if args.swift_live:
                    exercise_native_workspace(endpoint, args.out, evidence)
                    assert peer_http.counters()["discarded_bytes"] > 0, peer_http.counters()
                    evidence("registered_peer_relay", **peer_http.counters())
                active_shutdown(endpoint, ssh, http, evidence)
        finally:
            for label in ("local", "peer"):
                for name in ("service.log", "ssh.log"):
                    source = root / label / name
                    if source.is_file():
                        (args.out / f"{label}-{name}").write_bytes(source.read_bytes())
            if pids:
                survivors = [pid for pid in pids if not pid_gone(pid)]
                evidence("process_cleanup", daemon_and_sshd_gone=not survivors, survivors=survivors)
                assert not survivors, survivors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True, help="macOS candidate .app")
    parser.add_argument("--out", type=Path, required=True, help="new evidence directory")
    parser.add_argument("--seconds", type=int, default=300, help="uninterrupted terminal idle time")
    parser.add_argument("--cycles", type=int, default=20, help="path switches with terminal and SFTP round trips")
    parser.add_argument("--swift-live", action="store_true",
                        help="also test source Workspace recovery against the candidate daemons without a window")
    parser.add_argument("--fault-seconds", type=int, default=28, help="terminal close detection deadline")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Python fixture assertions must be enabled")
    if not (args.seconds >= 1 and args.cycles >= 1 and args.fault_seconds >= 1):
        parser.error("seconds, cycles and fault-seconds must be positive")
    helpers = args.app.resolve() / "Contents/Helpers"
    for name in ("agent2ssh", "agent2ssh-daemon"):
        if not os.access(helpers / name, os.X_OK):
            parser.error(f"missing executable {helpers / name}")
    if args.out.exists():
        parser.error(f"evidence directory already exists: {args.out}")
    args.out.mkdir(parents=True, mode=0o700)
    started = time.monotonic()
    summary = {
        "app": str(args.app.resolve()),
        "candidate_daemon_sha256": digest((helpers / "agent2ssh-daemon").read_bytes()),
        "cycles_requested": args.cycles,
        "idle_seconds_requested": args.seconds,
        "swift_live_requested": args.swift_live,
        "physical_wake": "unverified",
        "system_network_interface_change": "unverified",
        "network_fixture": "two independent TCP loopback paths, explicit socket cuts and dropped relay bytes",
    }
    with (args.out / "evidence.jsonl").open("x") as output:
        def evidence(stage, **values):
            record = json.dumps({"stage": stage, **values}, sort_keys=True)
            print(record, file=output, flush=True)
            print(record, flush=True)

        try:
            run(args, helpers, evidence)
        except BaseException as error:
            summary["result"] = "FAIL"
            evidence("failure", error=str(error), traceback=traceback.format_exc())
            raise
        else:
            summary["result"] = "PASS"
        finally:
            summary["elapsed_seconds"] = round(time.monotonic() - started, 2)
            (args.out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")


if __name__ == "__main__":
    main()
