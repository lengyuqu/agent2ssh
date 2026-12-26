#!/usr/bin/env python3
"""Verify read-only monitoring, policy edits and ordered files on isolated loopback services."""
import argparse
import base64
import importlib.util
import json
from pathlib import Path
import subprocess
import uuid

from smoke import DEFAULT_APP


def fixture_module():
    spec = importlib.util.spec_from_file_location("m5", Path(__file__).with_name("m5-remote-workflow.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def check_monitor(local, peer):
    listing = subprocess.run(
        [local.helpers / "agent2ssh", "daemon", "registry", "list"],
        env=local.env, check=True, capture_output=True, timeout=15,
    )
    revision = json.loads(listing.stdout)["snapshot"]["revision"]
    binding = local.request("/remote-workflow/bind", {"alias": "qa-peer", "registry": revision})
    instance = binding["health"]["instance_id"]
    assert instance == peer.health["instance_id"]
    prefix = f"/remote-workflow/qa-peer/{revision}/{instance}"
    before = local.request("/metrics")["exec_total"]
    start = local.request(prefix + "/metrics")["exec_total"]
    marker = peer.files / "metric-probe"
    assert not marker.exists()
    reply = peer.request("/exec", {"host": "poc", "command": "echo metric >> metric-probe"})
    assert reply["exit_code"] == 0
    current = local.request(prefix + "/metrics")
    assert current["exec_total"] == start + 1
    for period in ("24h", "7d", "30d", "all"):
        snapshot = local.request(prefix + "/metrics/trend?period=" + period)
        assert snapshot["total_executions"] >= 1
        assert sum(b["count"] for b in snapshot["hourly_breakdown"]) == snapshot["total_executions"]
        assert snapshot["period"] == ("all" if period == "all" else "last" + period)
    assert local.request("/metrics")["exec_total"] == before
    assert marker.read_text().splitlines() == ["metric"] and not (local.files / marker.name).exists()
    print("PASS selected peer metrics, four trend periods and exact execution counts")


def check_policy(local):
    endpoint = "/approval/policies/editor"
    original = local.request(endpoint)
    path = local.profile / "approval_policies.toml"
    unchanged = path.read_bytes()
    preview = local.request("/approval/policies/preview", {
        "rules": original["rules"], "host": "poc", "command": "echo A2S_POC_CHECK >> events",
    })
    assert preview["requires_approval"] and preview["matched_index"] == 0
    assert not local.markers() and not local.request("/approvals")
    assert path.read_bytes() == unchanged

    def update(body, status):
        from urllib.request import Request
        from urllib.error import HTTPError
        request = Request(local.url + endpoint, data=json.dumps(body).encode(), method="PUT",
                          headers={"Authorization": f"Bearer {local._token}", "Content-Type": "application/json"})
        try:
            response = local.opener.open(request, timeout=10)
        except HTTPError as error:
            response = error
        with response:
            assert response.status == status, response.status
            return json.load(response)

    original["rules"][0]["enabled"] = False
    edited = update(original, 200)
    assert not local.request("/approval/policies")
    stale = path.read_bytes()
    update(original, 409)
    assert path.read_bytes() == stale
    edited["rules"][0]["enabled"] = True
    update(edited, 200)
    assert len(local.request("/approval/policies")) == 1
    print("PASS draft simulation, no execution, disable, stale write refusal and re-enable")


def check_ordered_files(local):
    source = local.files / "范围.txt"
    contents = "alpha\n文件正文\nomega\n".encode()
    source.write_bytes(contents)
    tail = local.request("/sftp/read", {"host": "poc", "path": str(source), "tail_lines": 1})
    assert base64.b64decode(tail["content_base64"], validate=True) == b"omega\n"
    data = {"batch_id": str(uuid.uuid4()), "host": "poc", "stop_on_error": True, "items": [
        {"operation": "read", "path": str(source), "start_line": 2, "line_count": 1},
        {"operation": "write", "path": str(source), "content_base64": "YWJj"},
        {"operation": "mkdir", "path": str(local.files / "must-not-exist")},
    ]}
    result = local.request("/sftp/batch", data)
    assert (result["completed"], result["successful"], result["failed"], result["skipped"]) == (2, 1, 1, 1)
    page = result["results"][0]["result"]
    assert base64.b64decode(page["content_base64"], validate=True) == "文件正文\n".encode()
    assert result["results"][1]["error"]["code"] == "sftp_conflict"
    assert local.request("/sftp/batch/" + data["batch_id"]) == result
    assert not (local.files / "must-not-exist").exists() and source.read_bytes() == contents
    print("PASS UTF-8 line range, tail, stop on conflict and read-only batch receipt")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    args = parser.parse_args()
    with fixture_module().isolated_pair(args.app.resolve() / "Contents/Helpers") as (local, peer):
        check_monitor(local, peer)
        check_policy(local)
        check_ordered_files(local)


if __name__ == "__main__":
    main()
