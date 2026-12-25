#!/usr/bin/env python3
"""M04 / F57 protocol-level verification against the isolated loopback fixture.

Exercises the real bundled daemon and the configurable loopback receiver from
the M04 fixture, writing only sanitized evidence (event names, delivery
results, HTTP statuses, counts, revisions). No target URL, signing secret,
payload body or command is written to evidence.
"""
import argparse
import json
from pathlib import Path
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


def call(addr, method, path, payload=None, token=None, timeout=25):
    data = None if payload is None else json.dumps(payload).encode()
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = Request(f"http://{addr}{path}", data=data, method=method, headers=headers)
    try:
        with urlopen(request, timeout=timeout) as response:
            raw = response.read()
            return response.status, (json.loads(raw or b"{}") if raw else {})
    except HTTPError as error:
        raw = error.read()
        try:
            return error.code, json.loads(raw or b"{}")
        except json.JSONDecodeError:
            return error.code, {"error": "non-json"}


def control(control_addr, action, **kwargs):
    return call(control_addr, "POST", "/__control", {"action": action, **kwargs})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--control", required=True)
    parser.add_argument("--evidence", required=True)
    args = parser.parse_args()
    c = args.control
    evidence = Path(args.evidence)
    evidence.mkdir(parents=True, exist_ok=True)
    records = []

    def check(name, condition, detail):
        if not condition:
            raise AssertionError(f"{name}: {detail}")
        records.append({"check": name, "pass": True, "detail": detail})
        print(f"PASS {name} {json.dumps(detail, ensure_ascii=False)}", flush=True)

    def state():
        status, data = call(c, "GET", "/__state")
        assert status == 200, (status, data)
        return data

    def daemon(label):
        s = state()
        return s["daemon_addr"], s["health"], s["config_revision"], s

    # 0. Health identity.
    addr, health, revision, initial = daemon("initial")
    check("m04.health.identity",
          health["pid"] > 0 and ("/M04/live" in health["config_dir"])
          and health["executable"].endswith("/M04/Agent2SSH Native.app/Contents/Helpers/agent2ssh-daemon")
          and set(health["capabilities"]) >= {"webhook.test", "webhook.status"},
          {"pid": health["pid"], "config_dir": health["config_dir"],
           "executable": health["executable"], "capabilities": health["capabilities"]})
    check("m04.empty_config", initial["configured"] is False and initial["events"] == []
          and initial["receiver_count"] == 0,
          {"configured": initial["configured"], "events": initial["events"],
           "receiver_count": initial["receiver_count"], "revision": revision})

    # 1. Save all 5 events + synthetic secret, read back.
    manifest = json.loads((evidence / "manifest.json").read_text())
    token = (evidence / "config" / "daemon.token").read_text().strip()
    events = ["approval_required", "exec_completed", "exec_blocked",
              "anomaly_detected", "diagnostic_error"]
    secret = "M04_SYNTHETIC_SECRET"
    status, saved = call(addr, "PUT", "/webhook/config",
                         {"url": manifest["receiver_url"], "events": events, "secret": secret},
                         token=token)
    check("m04.config.save_five_events",
          status == 200 and saved["events"] == events and saved["secret"] == secret
          and saved["revision"] != revision,
          {"status": status, "events": saved["events"], "revision": saved["revision"]})
    revision = saved["revision"]
    status, readback = call(addr, "GET", "/webhook/config", token=token)
    check("m04.config.readback",
          status == 200 and readback["revision"] == revision and readback["events"] == events,
          {"status": status, "revision": readback["revision"], "events": readback["events"]})

    # 2. One synthetic test delivery with expected_revision.
    control(c, "reset")
    status, tested = call(addr, "POST", "/webhook/test", {"expected_revision": revision}, token=token)
    delivery = tested.get("delivery", {})
    check("m04.test.synthetic_delivery",
          status == 200 and tested.get("revision") == revision
          and delivery.get("result") == "delivered"
          and (delivery.get("http_status") or 0) // 100 == 2
          and delivery.get("event") == "webhook_test" and delivery.get("kind") == "test",
          {"status": status, "revision": tested.get("revision"),
           "delivery": {k: delivery.get(k) for k in ("kind", "event", "result", "http_status", "at")}})
    time.sleep(0.3)
    s = state()
    check("m04.test.receiver_once",
          s["receiver_count"] == 1 and s["receiver_events"] == ["webhook_test"]
          and s["config_revision"] == revision,
          {"receiver_count": s["receiver_count"], "receiver_events": s["receiver_events"],
           "config_revision": s["config_revision"]})
    check("m04.status.test_record",
          s["status"]["last_test"] is not None and s["status"]["last_business"] is None
          and s["status"]["last_test"]["result"] == "delivered",
          {"last_test": s["status"]["last_test"], "last_business": s["status"]["last_business"]})

    # 3. One real business event through the daemon's local-exec route.
    status, _ = control(c, "business")
    check("m04.business.trigger", status == 200, {"status": status})
    deadline = time.time() + 8
    while time.time() < deadline:
        s = state()
        if s["status"]["last_business"] is not None:
            break
        time.sleep(0.15)
    check("m04.business.status_separate",
          s["status"]["last_business"] is not None
          and s["status"]["last_business"]["result"] == "delivered"
          and s["status"]["last_business"]["event"] == "exec_completed"
          and s["status"]["last_test"]["event"] == "webhook_test"
          and s["config_revision"] == revision,
          {"last_test": s["status"]["last_test"], "last_business": s["status"]["last_business"]})
    check("m04.business.receiver_count",
          s["receiver_count"] == 2
          and s["receiver_events"] == ["webhook_test", "exec_completed"],
          {"receiver_count": s["receiver_count"], "receiver_events": s["receiver_events"]})

    # 4. Stale expected_revision (other client changed address) must not send.
    count_before = s["receiver_count"]
    status, conflict = call(addr, "POST", "/webhook/test", {"expected_revision": "stale-revision"}, token=token)
    control(c, "other_client_url")
    s = state()
    new_revision = s["config_revision"]
    status2, conflict2 = call(addr, "POST", "/webhook/test", {"expected_revision": revision}, token=token)
    s = state()
    check("m04.test.stale_revision_refused",
          status == 409 and conflict.get("code") == "webhook_config_changed"
          and status2 == 409 and conflict2.get("code") == "webhook_config_changed"
          and new_revision != revision and s["receiver_count"] == count_before
          and s["status"]["last_test"] is None,
          {"status": status, "code": conflict.get("code"), "status2": status2,
           "revision_changed": new_revision != revision, "receiver_count": s["receiver_count"],
           "last_test": s["status"]["last_test"]})
    revision = new_revision
    control(c, "reset")

    # 5. Non-2xx receiver response: HTTP 200 from daemon but delivery.result=http_error.
    control(c, "mode", mode="reject")
    status, rejected = call(addr, "POST", "/webhook/test", {"expected_revision": revision}, token=token)
    d = rejected.get("delivery", {})
    count_before = state()["receiver_count"]
    status_probe, _ = call(addr, "GET", "/webhook/status", token=token)
    s = state()
    check("m04.test.non_2xx_receiver",
          status == 200 and d.get("result") == "http_error" and d.get("http_status") == 503
          and s["receiver_count"] == count_before == 1
          and s["status"]["last_test"]["result"] == "http_error"
          and s["config_revision"] == revision,
          {"daemon_status": status, "result": d.get("result"), "http_status": d.get("http_status"),
           "receiver_count": s["receiver_count"], "status_probe": status_probe})
    control(c, "reset")

    # 6. Dropped reply: unknown/connect_failed, status query only, no resend.
    control(c, "mode", mode="drop")
    status, dropped = call(addr, "POST", "/webhook/test", {"expected_revision": revision}, token=token)
    d = dropped.get("delivery", {})
    count_before = state()["receiver_count"]
    status_probe, status_body = call(addr, "GET", "/webhook/status", token=token)
    s = state()
    check("m04.test.dropped_reply_no_resend",
          status == 200 and d.get("result") in ("unknown", "connect_failed", "timeout")
          and status_probe == 200 and status_body.get("revision") == revision
          and s["receiver_count"] == count_before == 1,
          {"daemon_status": status, "result": d.get("result"),
           "receiver_count": s["receiver_count"], "status_revision": status_body.get("revision")})
    control(c, "mode", mode="deliver")

    # 7. Old daemon capability proxy still edits config, test/status are 404.
    status, proxied = control(c, "old_daemon")
    old_addr = proxied["addr"]
    status, old_config = call(old_addr, "GET", "/webhook/config", token=token)
    status_put, old_saved = call(old_addr, "PUT", "/webhook/config",
                                 {"url": manifest["receiver_url"],
                                  "events": events + ["legacy_event"], "secret": secret}, token=token)
    status_test, _ = call(old_addr, "POST", "/webhook/test", {"expected_revision": old_saved.get("revision")}, token=token)
    status_status, _ = call(old_addr, "GET", "/webhook/status", token=token)
    check("m04.old_daemon_still_edits",
          status == 200 and status_put == 200 and "legacy_event" in old_saved.get("events", [])
          and status_test == 404 and status_status == 404,
          {"config_status": status, "put_status": status_put,
           "test_status": status_test, "status_status": status_status,
           "events": old_saved.get("events")})

    # 8. Instance switch clears in-memory delivery records while preserving config.
    pre_revision = old_saved["revision"]
    status, switched = control(c, "switch_instance")
    new_addr, new_health, post_revision, s = daemon("switched")
    check("m04.instance_switch",
          status == 200 and switched["pid"] != health["pid"]
          and new_addr != addr and post_revision == pre_revision
          and s["status"]["last_test"] is None and s["status"]["last_business"] is None,
          {"old_pid": health["pid"], "new_pid": new_health["pid"],
           "revision_preserved": post_revision == pre_revision,
           "last_test": s["status"]["last_test"], "last_business": s["status"]["last_business"]})

    (evidence / "m04-protocol-evidence.json").write_text(
        json.dumps({"checks": records, "passed": len(records)}, indent=2, ensure_ascii=False))
    print(f"ALL M04 PROTOCOL CHECKS PASSED ({len(records)})")


if __name__ == "__main__":
    main()
