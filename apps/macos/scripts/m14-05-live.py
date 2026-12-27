#!/usr/bin/env python3
"""Validate a macOS candidate with two isolated services and real loopback SSH faults."""

import argparse
from contextlib import ExitStack
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import runpy
import signal
import subprocess
import tempfile
import time
import traceback
import uuid


M11 = runpy.run_path(str(Path(__file__).with_name("m11-04-live.py")))
Endpoint = M11["Endpoint"]
events, read_sse = M11["events"], M11["read_sse"]
start_relay, until = M11["start_relay"], M11["until"]
shell_echo, pid_gone = M11["shell_echo"], M11["pid_gone"]
sample, digest = M11["sample"], M11["digest"]
PATHS = ("poc", "poc-alt")


def identity(endpoint, path="/health"):
    health = endpoint.request(path)
    return {key: health[key] for key in ("pid", "instance_id")}


def status(endpoint, host):
    return next(row for row in endpoint.request("/connections") if row["host"] == host)


def is_retained_and_healthy(row):
    return row["state"] == "connected" and row["healthy"] and not row.get("auto_reuse")


def healthy(endpoint, host):
    row = status(endpoint, host)
    return row if is_retained_and_healthy(row) else None


def connection(endpoint, host, operation):
    assert endpoint.request(f"/connections/{host}/{operation}", {})["ok"]


def echo(endpoint, host):
    result = endpoint.request("/exec", {"host": host, "command": "cat service.txt"})
    assert result["stdout"] == endpoint.label + "\n" and result["exit_code"] == 0, result


def reconnect_stream(endpoint, initial, relay, alternative):
    old_id = read_sse(initial, "stream_connected")["id"]
    relay.sever()
    M11["stream_closed"](initial)
    with events(endpoint, alternative) as replacement:
        new_id = read_sse(replacement, "stream_connected")["id"]
    assert new_id != old_id, (old_id, new_id)
    return old_id, new_id


def registered_route(local, peer):
    reply = subprocess.check_output(
        [local.helpers / "agent2ssh", "daemon", "registry", "list"],
        env=local.env, timeout=10,
    )
    registration = {"alias": "qa-peer", "registry": json.loads(reply)["snapshot"]["revision"]}
    binding = local.request("/remote-workflow/bind", registration)
    assert binding["terminal"] and binding["files"] and binding["terminal_bound_route"]
    prefix = f"/remote-workflow/qa-peer/{registration['registry']}/{binding['health']['instance_id']}"
    assert identity(local, prefix + "/health") == identity(peer)
    routes = {entry["host"]: entry for entry in binding["routes"]}
    assert set(routes) == set(PATHS)
    ports = {name: route["profiles"][0]["port"] for name, route in routes.items()}
    local_ports = {host["name"]: host["port"] for host in local.request("/hosts")}
    assert all(local_ports[name] != port for name, port in ports.items()), (local_ports, ports)
    return prefix, routes


def open_pty(stack, endpoint, host, sequence, registered=None):
    client, prefix, route = registered or (endpoint, "", None)
    terminal, terminal_id, _ = M11["terminal"](
        stack, client, host, prefix=prefix, expected_route=route,
    )
    pid, latency = shell_echo(terminal, sequence)
    return terminal, terminal_id, pid, latency


def wait_clean(endpoint, ssh, http):
    until(f"{endpoint.label} terminal registrations reclaimed",
          lambda: endpoint.request("/sessions/usage")["sessions"] == [])
    until(f"{endpoint.label} sockets reclaimed",
          lambda: all(not relay.counters()["active"] for relay in (*ssh.values(), *http.values())))
    for host in PATHS:
        row = status(endpoint, host)
        assert not any(row.get(key) for key in ("connected", "healthy", "reconnecting", "auto_reuse")), row


def disruption(endpoint, host, relay, cycle):
    marker = f"m14-dispatch-{endpoint.label}-{cycle}"
    pid_file = f"{marker}.pid"
    request = {
        "host": host, "request_id": str(uuid.uuid4()), "timeout_secs": 20,
        "command": f'echo "$$" > {pid_file}; echo {marker} >> events; sleep 12; echo completed',
    }
    previous = endpoint.markers()
    transport = relay.counters()
    before = status(endpoint, host)["reused_channels"]
    task = endpoint.request("/tasks", request)
    assert task["created"], task
    until("task reached the actual SSH server", lambda: endpoint.markers() == previous + [marker])
    running = endpoint.request(f"/tasks/{task['task_id']}/result")
    assert running["dispatched"] and not running["finished"], running
    retained = healthy(endpoint, host)
    assert retained and retained["reused_channels"] > before, retained
    assert relay.counters()["accepted"] == transport["accepted"], "task opened a fresh transport"
    relay.sever()
    result = until("dispatched task reported interruption", lambda: M11["task_result"](endpoint, task))
    assert result["dispatched"] and result["outcome_unknown"], result
    return task["task_id"], request, previous + [marker], int((endpoint.files / pid_file).read_text())


def cycle(endpoint, ssh, http, index, host, registered, evidence):
    other = next(path for path in PATHS if path != host)
    relay = ssh[host]
    alternate_before = ssh[other].counters()["accepted"]
    connection(endpoint, host, "connect")
    assert healthy(endpoint, host)
    accepted = relay.counters()["accepted"]
    echo(endpoint, host)
    assert relay.counters()["accepted"] == accepted, "exec did not borrow retained transport"
    with ExitStack() as clients:
        old_stream = clients.enter_context(events(endpoint, http[host]))
        terminal, old_id, old_pid, _ = open_pty(clients, endpoint, host, index * 2, registered)
        client, prefix, _ = registered or (None, "", None)
        terminal_accepted = relay.counters()["accepted"]
        sha256 = M11["round_trip"](endpoint, host, old_id, index, client=client, prefix=prefix)
        assert relay.counters()["accepted"] == terminal_accepted, "SFTP did not use the PTY transport"
        assert ssh[other].counters()["accepted"] == alternate_before, "inactive path used before the fault"
        before_loss = relay.counters()["accepted"]
        task_id, request, markers, task_pid = disruption(endpoint, host, relay, index)
        M11["terminal_closed"](terminal, 10)
        start_stream, final_stream = reconnect_stream(endpoint, old_stream, http[host], http[other])

        echo(endpoint, other)
        assert ssh[other].counters()["accepted"] == alternate_before + 1
        connection(endpoint, other, "disconnect")
        connection(endpoint, host, "reconnect")
        assert healthy(endpoint, host)
        assert relay.counters()["accepted"] > before_loss, "reconnect never opened a replacement transport"

        recovered_count = relay.counters()["accepted"]
        duplicate = endpoint.request("/tasks", request)
        assert duplicate["task_id"] == task_id and not duplicate["created"], duplicate
        result = endpoint.request(f"/tasks/{task_id}/result")
        assert result["outcome_unknown"], result
        echo(endpoint, host)
        assert relay.counters()["accepted"] == recovered_count, "post-recovery exec did not reuse transport"
        assert endpoint.markers() == markers, "the acknowledged dispatch ran again"

        _, new_id, new_pid, _ = open_pty(clients, endpoint, host, index * 2 + 1, registered)
        assert new_id != old_id and new_pid != old_pid
        assert M11["round_trip"](
            endpoint, host, new_id, f"{index}-recovered", client=client, prefix=prefix,
        ) == sha256

    connection(endpoint, host, "disconnect")
    wait_clean(endpoint, ssh, http)
    until("old and replacement PTY processes gone", lambda: pid_gone(old_pid) and pid_gone(new_pid))
    resources = sample(endpoint.process.pid)
    evidence("cycle", cycle=index + 1, service=endpoint.label, ssh_path=host, alternate_path=other,
             registered_pty=registered is not None, sha256=sha256, task_id=task_id, dispatch_count=1,
             previous_terminal=old_id, replacement_terminal=new_id, shell_pids=[old_pid, new_pid],
             streams=[start_stream, final_stream], ssh={name: item.counters() for name, item in ssh.items()},
             active_sessions=0, resources=resources, remote_task_pid=task_pid)
    return markers, task_pid, resources


def idle_and_automatic_recovery(endpoint, ssh, http, args, evidence):
    host = PATHS[0]
    relay = ssh[host]
    connection(endpoint, host, "connect")
    with ExitStack() as clients:
        terminal, old_id, old_pid, _ = open_pty(clients, endpoint, host, 10000)
        accepted_before = relay.counters()["accepted"]
        assert healthy(endpoint, host)
        started = time.monotonic()
        time.sleep(args.seconds)
        pid, latency = shell_echo(terminal, 10001)
        assert pid == old_pid and healthy(endpoint, host)
        echo(endpoint, host)
        assert relay.counters()["accepted"] == accepted_before, "idle changed the SSH transports"
        evidence("idle", seconds=round(time.monotonic() - started, 2), service=endpoint.label,
                 terminal=old_id, same_shell=True, same_transports=True, echo_ms=latency)

        started = time.monotonic()
        discarded_before = relay.counters()["discarded_bytes"]
        def unhealthy():
            row = status(endpoint, host)
            return row if not is_retained_and_healthy(row) else None

        relay.silent.set()
        try:
            M11["terminal_closed"](terminal, args.fault_seconds)
            lost = until("retained status detects dropped bytes", unhealthy, seconds=args.recovery_seconds)
            detected_seconds = round(time.monotonic() - started, 2)
        finally:
            relay.silent.clear()
        assert relay.counters()["discarded_bytes"] > discarded_before, "silent relay dropped no data"
        until("previous terminal shell gone", lambda: pid_gone(old_pid))

        def restored():
            return relay.counters()["accepted"] > accepted_before and healthy(endpoint, host)

        recovered = until("supervisor recovered user-retained connection", restored,
                          seconds=args.recovery_seconds)
        accepted = relay.counters()["accepted"]
        echo(endpoint, host)
        assert relay.counters()["accepted"] == accepted, "exec replaced the supervisor's connection"
        _, new_id, new_pid, _ = open_pty(clients, endpoint, host, 10002)
        assert new_id != old_id and new_pid != old_pid
        evidence("automatic_recovery", seconds=round(time.monotonic() - started, 2), service=endpoint.label,
                 path=host, old_terminal=old_id, new_terminal=new_id, old_shell_gone=True,
                 loss_detected_seconds=detected_seconds, loss_state=lost["state"],
                 state=recovered["state"], relay=relay.counters())

    connection(endpoint, host, "disconnect")
    wait_clean(endpoint, ssh, http)
    until("replacement terminal shell gone", lambda: pid_gone(new_pid))


def run_fixture(args, helpers, evidence):
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="a14-05-") as directory:
        root = Path(directory)
        processes = {}
        try:
            with ExitStack() as stack:
                endpoints, ssh, http = {}, {}, {}
                for label in ("peer", "local"):
                    endpoint = Endpoint(stack, helpers, root, label)
                    endpoints[label] = endpoint
                    processes[f"{label}_sshd"] = endpoint.ssh.pid
                    ssh[label] = {path: start_relay(stack, endpoint.ssh_port) for path in PATHS}
                    port = int(endpoint.addr.rsplit(":", 1)[1])
                    http[label] = {path: start_relay(stack, port) for path in PATHS}
                    M11["configure_paths"](endpoint, ssh[label])
                    if label == "local":
                        endpoint.register(endpoints["peer"])
                    endpoint.start()
                    processes[f"{label}_daemon"] = endpoint.process.pid

                local, peer = endpoints["local"], endpoints["peer"]
                identities = {name: identity(endpoint) for name, endpoint in endpoints.items()}
                assert identities["local"]["instance_id"] != identities["peer"]["instance_id"]
                prefix, routes = registered_route(local, peer)
                evidence("fixture", identities=identities, processes=processes,
                         daemon_version=local.health["version"], registration="qa-peer",
                         ssh_ports={label: {path: relay.server_address[1] for path, relay in relays.items()}
                                    for label, relays in ssh.items()})

                # Always exercise both services, even in a one-cycle smoke test.
                markers, first_resources, task_pids = {}, {}, []
                for index in range(args.cycles):
                    for label, endpoint in endpoints.items():
                        host = PATHS[index % len(PATHS)]
                        registered = (local, prefix, routes[host]) if label == "peer" else None
                        markers[label], task_pid, resources = cycle(
                            endpoint, ssh[label], http[label], index, host, registered, evidence,
                        )
                        task_pids.append(task_pid)
                        baseline = first_resources.setdefault(label, resources)
                        assert resources["fd_count"] <= baseline["fd_count"] + 2, (baseline, resources)
                        assert identity(endpoint) == identities[label]
                    assert identity(local, prefix + "/health") == identities["peer"]

                idle_and_automatic_recovery(local, ssh["local"], http["local"], args, evidence)
                assert identity(local, prefix + "/health") == identities["peer"]
                until("all fixture task shells exited", lambda: all(pid_gone(pid) for pid in task_pids))
                evidence("task_shells_reclaimed", count=len(task_pids))
                for label, endpoint in endpoints.items():
                    assert identity(endpoint) == identities[label]
                    assert endpoint.markers() == markers[label], f"late or misrouted dispatch on {label}"
                    wait_clean(endpoint, ssh[label], http[label])
                    final = sample(endpoint.process.pid)
                    baseline = first_resources[label]
                    assert final["fd_count"] <= baseline["fd_count"] + 2, (baseline, final)
                    connection(endpoint, PATHS[0], "connect")
                    M11["active_shutdown"](endpoint, ssh[label], http[label], evidence)
                    evidence("service_reclaimed", service=label, identity=identities[label],
                             dispatch_count=len(markers[label]), first_cycle=baseline, final=final)
        finally:
            for label in ("local", "peer"):
                for name in ("service.log", "ssh.log"):
                    source = root / label / name
                    if source.is_file():
                        (args.out / f"{label}-{name}").write_bytes(source.read_bytes())
            survivors = [name for name, pid in processes.items() if not pid_gone(pid)]
            evidence("cleanup", processes=processes, survivors=survivors)
            assert not survivors, survivors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True, help="candidate .app")
    parser.add_argument("--out", type=Path, required=True, help="new evidence directory")
    parser.add_argument("--seconds", type=int, default=300, help="no-input idle interval")
    parser.add_argument("--cycles", type=int, default=20, help="number of fault cycles per service")
    parser.add_argument("--fault-seconds", type=int, default=28, help="PTY silent loss detection deadline")
    parser.add_argument("--recovery-seconds", type=int, default=75, help="retained supervisor deadline per wait")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Python fixture assertions must be enabled")
    if min(args.seconds, args.cycles, args.fault_seconds, args.recovery_seconds) < 1:
        parser.error("timing and cycle values must be positive")
    helpers = args.app.resolve() / "Contents/Helpers"
    for name in ("agent2ssh", "agent2ssh-daemon"):
        if not os.access(helpers / name, os.X_OK):
            parser.error(f"missing executable {helpers / name}")
    if args.out.exists():
        parser.error(f"evidence directory already exists: {args.out}")
    args.out.mkdir(mode=0o700, parents=True)
    started = time.monotonic()
    summary = {
        "app": str(args.app.resolve()),
        "candidate_daemon_sha256": digest((helpers / "agent2ssh-daemon").read_bytes()),
        "cycles_requested_per_service": args.cycles,
        "idle_seconds_requested": args.seconds,
        "network": "controlled loopback TCP cuts and dropped relay bytes",
        "os_network_transition": "unverified",
        "os_sleep_wake": "unverified",
        "system_ui_and_integration": "unverified",
    }

    def terminate(_signal, _frame):
        raise SystemExit(130)

    signal.signal(signal.SIGTERM, terminate)
    with (args.out / "evidence.jsonl").open("x") as output:
        def evidence(stage, **fields):
            record = json.dumps({
                "at_utc": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
                "stage": stage, **fields,
            }, sort_keys=True)
            print(record, file=output, flush=True)
            print(record, flush=True)

        try:
            run_fixture(args, helpers, evidence)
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
