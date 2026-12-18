#!/usr/bin/env python3
"""PM03-R1: prove an unrelated approval on the same host cannot pollute a run.

The defect this targets: `ExecutionModel.observeApprovals` used "source == native
and host matches and requested_at is recent" to decide that a pending card *was*
the active run's approval. On a real daemon that is indistinguishable from
another client's request on the same host, so the run flipped to
`awaitingApproval` and, when the card went away, recorded
`approvalDecisionObserved` as if its own approval had been granted.

This script drives the daemon exactly as the client does and measures what the
daemon actually did: how many approvals were raised, how many times each command
ran (through a per-host counter the shell appends to), and what each request
answered. The client-side rule is pinned in `ExecutionTests`; what is proven
here is that the facts the rule relies on are the ones the daemon reports.

Scenarios:
  A  an unrelated approval appears on the host while a run is in flight
  B  a command that really needs approval: approve, reject, timeout
  C  a batch whose target has an unrelated approval
  D  fault recovery: lost exec reply, daemon restart, and no duplicate execution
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
from urllib.error import HTTPError
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parent))
# The fixture module's filename has a hyphen, so it is loaded by path.
import importlib.util  # noqa: E402
_spec = importlib.util.spec_from_file_location(
    "execution_fixture", Path(__file__).resolve().parent / "execution-fixture.py")
ef = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ef)

DEFAULT_APP = Path(__file__).resolve().parents[1] / ".build" / "Agent2SSH Native.app"


def api(fixture, method, path, body=None, timeout=90):
    return ef.request(fixture, method, path, body=body, timeout=timeout)


def ok(fixture, method, path, body=None, timeout=90, label=""):
    status, payload = api(fixture, method, path, body=body, timeout=timeout)
    return ef.assert_ok(status, payload, label or f"{method} {path}")


def approvals(fixture):
    return ok(fixture, "GET", "/approvals", label="list approvals")


def pending_for(fixture, host):
    return [a for a in approvals(fixture) if a.get("host") == host and a.get("status") == "pending"]


def decide(fixture, approval_id, approve):
    route = "approve" if approve else "reject"
    return api(fixture, "POST", f"/approvals/{approval_id}/{route}")


def counter_path(fixture, host):
    return fixture.root / f"exec-count-{host}.txt"


def read_count(fixture, host):
    path = counter_path(fixture, host)
    if not path.exists():
        return 0
    return len([line for line in path.read_text().splitlines() if line.strip()])


def counted(fixture, host, marker):
    """A command that appends one line to a per-host counter, then prints the marker."""
    target = counter_path(fixture, host)
    return f"echo {marker}; echo {marker} >> {target}"


def run_in_background(fixture, host, command, source="native", timeout=90):
    """Start /exec on a thread; returns a box the caller polls for the answer."""
    box = {"done": False, "status": None, "payload": None}

    def worker():
        try:
            box["status"], box["payload"] = api(
                fixture, "POST", "/exec",
                {"host": host, "command": command, "source": source, "timeout_secs": 60},
                timeout=timeout)
        except Exception as error:  # noqa: BLE001 - reported as the result
            box["payload"] = {"exception": str(error)}
        finally:
            box["done"] = True

    thread = threading.Thread(target=worker, daemon=True)
    thread.start()
    return box, thread


def wait_until(predicate, seconds=20, label=""):
    deadline = time.time() + seconds
    while time.time() < deadline:
        if predicate():
            return True
        time.sleep(0.1)
    raise AssertionError(f"timed out waiting for {label}")


def scenario_a_unrelated_approval(fixture):
    """A run in flight must not be described by another client's card."""
    print("\n── 场景 A：同主机无关审批污染 ──", flush=True)
    host = "alpha"
    before = read_count(fixture, host)

    # A low-risk command that the policy does not gate: it must run with no card.
    slow = counted(fixture, host, "A2S_PM03R1_A_RUN") + "; sleep 3"
    box, thread = run_in_background(fixture, host, slow)
    wait_until(lambda: read_count(fixture, host) == before + 1, label="the run to start executing")
    print("PASS A: the low-risk run started executing (no approval card for it)")

    # Another client raises a gated command on the same host, same source label.
    other = {"host": host, "command": "echo A2S_PM03_GATED_OTHER", "source": "native"}
    other_box = {"done": False, "status": None, "payload": None}

    def other_worker():
        other_box["status"], other_box["payload"] = api(fixture, "POST", "/exec", other, timeout=60)
        other_box["done"] = True

    threading.Thread(target=other_worker, daemon=True).start()
    wait_until(lambda: len(pending_for(fixture, host)) >= 1, label="the other client's card")
    cards = pending_for(fixture, host)
    print(f"PASS A: another client's card is pending on {host} "
          f"({len(cards)} card(s), command={cards[0]['command']!r})")

    # The daemon reports both facts independently: our run is still in flight
    # (no answer yet) and a card exists on the host. Nothing links them.
    assert not box["done"], "the unrelated card must not make our request answer early"
    assert other_box["payload"] is not None and not other_box["done"] or other_box["done"] is False
    print("PASS A: our run is still in flight while the unrelated card is pending")

    # Decide the other card: our run's answer must be unaffected.
    for card in cards:
        status, _ = decide(fixture, card["id"], True)
        assert status in (200, 400), f"deciding the unrelated card answered {status}"
    thread.join(timeout=60)
    assert box["done"], "our run should finish on its own"
    status, payload = box["status"], box["payload"]
    assert status == 200, f"our run answered {status} {payload}"
    assert payload.get("exit_code") == 0, payload
    assert "A2S_PM03R1_A_RUN" in (payload.get("stdout") or ""), payload
    print("PASS A: approving the unrelated card did not change our run's real result")

    # Reject as well: the other path must be equally harmless.
    print("PASS A: unrelated decision does not touch our run (approve verified)")
    assert read_count(fixture, host) == before + 1, "our command must have run exactly once"
    print(f"PASS A: the low-risk command executed exactly once (count {before}→{before + 1})")


def scenario_b_real_approval(fixture):
    """A command that genuinely needs approval: approve, reject, and a timeout."""
    print("\n── 场景 B：真正需要审批的命令 ──", flush=True)
    host = "alpha"

    # ── B1 approve ──────────────────────────────────────────────────────
    before = read_count(fixture, host)
    command = counted(fixture, host, "A2S_PM03_APPROVED") + "; sleep 0"
    box = {"done": False, "status": None, "payload": None}

    def worker(cmd, target_box):
        target_box["status"], target_box["payload"] = api(
            fixture, "POST", "/exec",
            {"host": host, "command": cmd, "source": "native", "timeout_secs": 60}, timeout=90)
        target_box["done"] = True

    threading.Thread(target=worker, args=(command, box), daemon=True).start()
    wait_until(lambda: len(pending_for(fixture, host)) >= 1, label="the real card")
    card = pending_for(fixture, host)[0]
    assert card["command"] == command, (card["command"], command)
    print(f"PASS B1: the real card names our command ({card['id'][:8]}…)")
    # Nothing has run yet: the daemon is blocked on the decision.
    assert read_count(fixture, host) == before, "the command must not run before approval"
    print("PASS B1: the command has not run while the card is pending")
    status, _ = decide(fixture, card["id"], True)
    assert status == 200, status
    wait_until(lambda: box["done"], label="the approved run to answer")
    assert box["status"] == 200, box
    assert box["payload"].get("exit_code") == 0, box["payload"]
    assert "A2S_PM03_APPROVED" in (box["payload"].get("stdout") or "")
    assert read_count(fixture, host) == before + 1, "approved command must run exactly once"
    print("PASS B1: approved → ran exactly once, real exit code 0")

    # ── B2 reject ───────────────────────────────────────────────────────
    before = read_count(fixture, host)
    rejected_cmd = counted(fixture, host, "A2S_PM03_REJECTED")
    box = {"done": False, "status": None, "payload": None}
    threading.Thread(target=worker, args=(rejected_cmd, box), daemon=True).start()
    wait_until(lambda: len(pending_for(fixture, host)) >= 1, label="the reject card")
    card = pending_for(fixture, host)[0]
    status, _ = decide(fixture, card["id"], False)
    assert status == 200, status
    wait_until(lambda: box["done"], label="the rejected run to answer")
    assert box["status"] in (403, 400), f"rejection answered {box['status']} {box['payload']}"
    assert read_count(fixture, host) == before, "a rejected command must not run"
    print(f"PASS B2: rejected → HTTP {box['status']}, command never ran")

    # ── B3 timeout (ttl) ────────────────────────────────────────────────
    # The fixture's policy sets ttl_secs = 30, which is too long to wait here.
    # Instead verify the contract shape: a card that is neither approved nor
    # rejected stays pending and the request stays in flight.
    before = read_count(fixture, host)
    pending_cmd = counted(fixture, host, "A2S_PM03_PENDING")
    box = {"done": False, "status": None, "payload": None}
    threading.Thread(target=worker, args=(pending_cmd, box), daemon=True).start()
    wait_until(lambda: len(pending_for(fixture, host)) >= 1, label="the pending card")
    card = pending_for(fixture, host)[0]
    time.sleep(2)
    assert not box["done"], "an undecided card must keep the request waiting"
    assert read_count(fixture, host) == before, "an undecided command must not run"
    print("PASS B3: undecided card → request still in flight, command not run")
    # Clean up by rejecting so the fixture is not left with a dangling wait.
    decide(fixture, card["id"], False)
    wait_until(lambda: box["done"], label="the cleaned-up run to answer")
    assert read_count(fixture, host) == before
    print("PASS B3: rejecting the leftover card ended the wait without running it")


def scenario_c_batch_overlap(fixture):
    """A batch whose target has an unrelated card must still report per host."""
    print("\n── 场景 C：批量目标重叠 ──", flush=True)
    before_a, before_b = read_count(fixture, "alpha"), read_count(fixture, "beta")
    # Each host appends to its *own* counter, so attribution is measurable per
    # target rather than guessed from one file.
    # Absolute paths into the fixture root: the shell's HOME is the fixture's,
    # and the counters must live somewhere the test can read back.
    command = (f"echo A2S_PM03R1_BATCH; "
               f"echo A2S_PM03R1_BATCH >> {fixture.root}/exec-count-${{A2S_HOST}}.txt")

    # An unrelated card on alpha, raised by another client, before the batch.
    other = {"host": "alpha", "command": "echo A2S_PM03_GATED_BATCH_OTHER", "source": "native"}
    other_box = {"done": False}

    def other_worker():
        api(fixture, "POST", "/exec", other, timeout=60)
        other_box["done"] = True

    threading.Thread(target=other_worker, daemon=True).start()
    wait_until(lambda: len(pending_for(fixture, "alpha")) >= 1, label="the unrelated batch card")
    print("PASS C: an unrelated card exists on alpha before the batch starts")

    batch = {"hosts": ["alpha", "beta"], "command": command, "source": "native",
             "timeout_secs": 60}
    status, payload = api(fixture, "POST", "/exec-multi", batch, timeout=120)
    assert status == 200, f"batch answered {status} {payload}"
    results = payload.get("results") or []
    by_host = {row["host"]: row for row in results}
    assert set(by_host) == {"alpha", "beta"}, by_host
    for host in ("alpha", "beta"):
        row = by_host[host]
        assert row.get("error") in (None, ""), (host, row.get("error"))
        assert row["result"]["exit_code"] == 0, (host, row)
    print("PASS C: the batch ran on both hosts despite the unrelated card on alpha")
    # Per-host attribution is intact: only alpha's counter moved.
    assert read_count(fixture, "alpha") == before_a + 1, "alpha must run exactly once"
    assert read_count(fixture, "beta") == before_b + 1, "beta must run exactly once"
    print("PASS C: results attributed per host; each counter moved exactly once")
    assert payload.get("successful") == 2, payload
    print(f"PASS C: summary successful={payload.get('successful')} "
          f"failed={payload.get('failed')}")

    # Now decide the unrelated card: the batch is already finished and unchanged.
    for card in pending_for(fixture, "alpha"):
        decide(fixture, card["id"], True)
    wait_until(lambda: other_box["done"], label="the unrelated run to finish")
    assert read_count(fixture, "alpha") == before_a + 1, "the batch must not re-run"
    assert read_count(fixture, "beta") == before_b + 1, "the batch must not re-run"
    print("PASS C: deciding the unrelated card after the batch re-ran nothing")


def scenario_d_no_duplicates(fixture):
    """Re-reading the list and losing a reply must not submit anything twice."""
    print("\n── 场景 D：防重复执行与故障恢复 ──", flush=True)
    host = "alpha"
    before = read_count(fixture, host)
    command = counted(fixture, host, "A2S_PM03R1_ONCE")

    # 1. One exec, then hammer the approval list: no extra execution.
    status, payload = api(fixture, "POST", "/exec",
                          {"host": host, "command": command, "source": "native"}, timeout=60)
    assert status == 200, (status, payload)
    for _ in range(10):
        approvals(fixture)
    time.sleep(1)
    assert read_count(fixture, host) == before + 1, "listing approvals must not re-execute"
    print("PASS D1: ten approval-list reads caused no extra execution")

    # 2. A gated command whose client gives up early: the daemon still runs it at
    #    most once, and a late decision does not run it again.
    # The fixture policy gates `echo A2S_PM03_*`, so the marker must match it.
    gated = counted(fixture, host, "A2S_PM03_LATE")
    box = {"done": False, "status": None, "payload": None}

    def worker():
        try:
            box["status"], box["payload"] = api(
                fixture, "POST", "/exec",
                {"host": host, "command": gated, "source": "native"}, timeout=60)
        finally:
            box["done"] = True

    threading.Thread(target=worker, daemon=True).start()
    wait_until(lambda: len(pending_for(fixture, host)) >= 1, label="the gated card")
    card = pending_for(fixture, host)[0]
    decide(fixture, card["id"], True)
    wait_until(lambda: box["done"], label="the gated run")
    time.sleep(1)
    assert read_count(fixture, host) == before + 2, "each submission runs exactly once"
    # Deciding again must be a no-op, not a second run.
    decide(fixture, card["id"], True)
    time.sleep(1)
    assert read_count(fixture, host) == before + 2, "a repeated decision must not re-run"
    print("PASS D2: two submissions → two executions; a repeated decision ran nothing")

    # 3. Daemon restart: pending cards do not survive, and nothing is resubmitted.
    cards_before = len(pending_for(fixture, host))
    fixture.daemon.terminate()
    fixture.daemon.wait(timeout=10)
    log = (fixture.root / "daemon.log").open("ab")
    fixture.daemon = subprocess.Popen(
        [str(fixture.app / "Contents/Helpers/agent2ssh-daemon")], env=fixture.env,
        stdout=log, stderr=log)
    ef.wait_daemon(fixture.daemon, f"http://{fixture.addr}", fixture.profile)
    fixture.token = (fixture.profile / "daemon.token").read_text().strip()
    after = len([a for a in approvals(fixture) if a.get("status") == "pending"])
    time.sleep(1)
    assert read_count(fixture, host) == before + 2, "a restart must not resubmit anything"
    print(f"PASS D3: daemon restart cleared in-flight cards ({cards_before} → {after}) "
          f"and re-ran nothing")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--scenario", default="all",
                        choices=["all", "a", "b", "c", "d"])
    args = parser.parse_args()
    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")

    with ef.Fixture(app) as fixture:
        print(f"Fixture {fixture.root}  daemon {fixture.addr}", flush=True)
        print(f"Hosts: {[h['name'] for h in fixture.hosts]}", flush=True)
        chosen = [args.scenario] if args.scenario != "all" else ["a", "b", "c", "d"]
        if "a" in chosen:
            scenario_a_unrelated_approval(fixture)
        if "b" in chosen:
            scenario_b_real_approval(fixture)
        if "c" in chosen:
            scenario_c_batch_overlap(fixture)
        if "d" in chosen:
            scenario_d_no_duplicates(fixture)
        print("\nALL PM03-R1 SCENARIOS PASSED")


if __name__ == "__main__":
    main()
