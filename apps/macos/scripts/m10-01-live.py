#!/usr/bin/env python3
"""Check approval decisions over real candidate daemons and loopback sshd."""
from argparse import ArgumentParser
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
from pathlib import Path
import runpy
import secrets
import shlex
import tempfile
from urllib.error import HTTPError
from urllib.request import Request
import uuid


OPERATIONS = runpy.run_path(str(Path(__file__).with_name("m6-remote-operations.py")))
ENDPOINT = OPERATIONS["FIXTURE"]["Endpoint"]
CAPABILITY = "remote.workflow.approval_rewrite"


def request(service, path, body=None, *, status=200, method=None, instance=None, token=None):
    headers = {
        "Authorization": f"Bearer {token or service._token}",
        "Content-Type": "application/json",
    }
    if instance is not None:
        headers["X-Agent2SSH-Approval-Instance"] = instance
    data = None if body is None else json.dumps(body).encode()
    req = Request(service.url + path, data=data, method=method, headers=headers)
    try:
        response = service.opener.open(req, timeout=28)
    except HTTPError as error:
        response = error
    with response:
        raw = response.read()
        assert response.status == status, f"{req.get_method()} {path}: expected {status}, saw {response.status}: {raw!r}"
        return json.loads(raw)


def start_approval(executor, service, marker, *, prefix="", expected_status=200, route="/exec", local_file=None):
    destination = local_file if local_file is not None else "events"
    command = f"echo {marker} >> {shlex.quote(str(destination))}"
    host = "local" if local_file is not None else "poc"
    pending = executor.submit(request, service, prefix + route, {"host": host, "command": command},
                              status=expected_status)

    def matching():
        rows = request(service, prefix + "/approvals")
        return next((row for row in rows if row["command"] == command and row["host"] == host), None)

    card = OPERATIONS["poll"](matching, lambda row: row and row["status"] == "pending", marker)
    return pending, card


def path_for(card, decision="approve"):
    return f"/approvals/{card['id']}/{decision}"


def read_card(service, card, prefix=""):
    return next(row for row in request(service, prefix + "/approvals") if row["id"] == card["id"])


def audit(service, card, actual, prefix=""):
    rows = request(service, prefix + "/audit?host=poc")
    rewriting = [row for row in rows if row.get("decision") == "approved_rewritten"]
    matching = [row for row in rewriting if row.get("original_command") == card["command"]]
    assert len(matching) == 1, f"expected original command in one rewrite audit row: {matching}"
    assert matching[0]["command"] == actual, matching[0]
    assert matching[0]["exit_code"] == 0, matching[0]


def no_mutation(service, card, prefix=""):
    row = read_card(service, card, prefix)
    assert row["status"] == "pending", row
    assert not row.get("rewritten_command"), row


def configure(service):
    (service.profile / "approval_policies.toml").write_text('''[[policies]]
name = "Expire the M10 test request"
hosts = ["poc"]
command_pattern = "echo M10_EXPIRED*"
requires_approval = true
ttl_secs = 3

[[policies]]
name = "Review M10 fixture requests"
hosts = ["poc", "local"]
command_pattern = "echo M10_*"
requires_approval = true
ttl_secs = 20
''')


def local_cases(service):
    instance = service.health["instance_id"]
    with ThreadPoolExecutor(max_workers=1) as executor:
        pending, card = start_approval(executor, service, "M10_ORIGINAL")
        assert card["context"]["rewritable"] is True
        path = path_for(card)
        replacement = "echo M10_REVISED >> events"
        other = str(uuid.uuid4())
        bad_instance = request(service, path, {"command": replacement}, status=409, instance=other)
        assert bad_instance.get("code") == "approval_instance_changed", bad_instance
        request(service, path, {"command": replacement}, status=401, token=secrets.token_hex(32))
        for invalid in ({"command": None}, {"force": True}):
            error = request(service, path, invalid, status=400, instance=instance)
            assert "invalid approve body" in error["error"], error
        blank = request(service, path, {"command": " \n "}, status=400, instance=instance)
        assert "empty" in blank["error"], blank
        scratch = shlex.quote(str(service.files / "risk-probe-fixture-only"))
        riskier = request(service, path, {"command": f"rm -rf {scratch}"}, status=400, instance=instance)
        assert "riskier" in riskier["error"], riskier
        no_mutation(service, card)
        assert service.markers() == []
        assert request(service, path, {"command": f"  {replacement}  "}, instance=instance)["ok"]
        duplicate = request(service, path, {"command": replacement}, status=400, instance=instance)
        assert "already Approved" in duplicate["error"], duplicate
        assert pending.result(timeout=12)["exit_code"] == 0
        assert service.markers() == ["M10_REVISED"], service.markers()
        settled = read_card(service, card)
        assert settled["command"] == card["command"] and settled["rewritten_command"] == replacement
        audit(service, card, replacement)
        print("PASS local rewrite, blank/malformed/riskier/unauthorized/stale refusal, duplicate prevention and audit", flush=True)

        pending, card = start_approval(executor, service, "M10_REJECTED", expected_status=403)
        assert request(service, path_for(card, "reject"), method="POST", instance=instance)["ok"]
        assert "rejected" in pending.result(timeout=12)["error"].lower()
        assert read_card(service, card)["status"] == "rejected"
        assert service.markers() == ["M10_REVISED"], service.markers()

        pending, card = start_approval(executor, service, "M10_EXPIRED", expected_status=408)
        assert "timed out" in pending.result(timeout=10)["error"].lower()
        expired = request(service, path_for(card), {"command": replacement}, status=400, instance=instance)
        assert "timed out" in expired["error"], expired
        assert read_card(service, card)["status"] == "timed_out"
        assert service.markers() == ["M10_REVISED"], service.markers()

        local_file = service.files / "fixed-locally"
        pending, card = start_approval(executor, service, "M10_FIXED", expected_status=403,
                                       route="/local-exec", local_file=local_file)
        assert not card["context"].get("rewritable"), card
        fixed = request(service, path_for(card), {"command": replacement}, status=400, instance=instance)
        assert "cannot be rewritten" in fixed["error"], fixed
        no_mutation(service, card)
        assert request(service, path_for(card, "reject"), method="POST", instance=instance)["ok"]
        assert "rejected" in pending.result(timeout=12)["error"].lower()
        assert not local_file.exists()
        assert service.markers() == ["M10_REVISED"], service.markers()
        print("PASS rejection, expiry, fixed local approval and no execution", flush=True)


def register_services(local, peer, old):
    local.register(peer)
    scope_token = secrets.token_hex(32)
    tokens = peer.profile / "daemon_tokens.toml"
    tokens.touch(mode=0o600)
    tokens.write_text(f'[[tokens]]\nname = "m10-scoped"\ntoken = "{scope_token}"\n'
                      '[tokens.scope]\nallowed_hosts = ["poc"]\n')
    with (local.profile / "remotes.toml").open("a") as registry:
        registry.write(
            f'\n[[remotes]]\nalias = "scoped-token"\nurl = "{peer.url}"\ntoken = "{scope_token}"\n'
            f'\n[[remotes]]\nalias = "scoped-registration"\nurl = "{peer.url}"\ntoken = "{peer._token}"\n'
            '[remotes.scope]\nallowed_hosts = ["poc"]\n'
        )
        if old:
            registry.write(f'\n[[remotes]]\nalias = "old-peer"\nurl = "{old.url}"\ntoken = "{old._token}"\n')


def remote_cases(local, peer, old):
    binding, prefix = OPERATIONS["bind"](local)
    instance = binding["health"]["instance_id"]
    assert binding["non_file"] and CAPABILITY in binding["health"]["capabilities"]
    scoped = [OPERATIONS["bind"](local, alias) for alias in ("scoped-token", "scoped-registration")]
    with ThreadPoolExecutor(max_workers=1) as executor:
        pending, card = start_approval(executor, local, "M10_PEER_ORIGINAL", prefix=prefix)
        assert card["context"]["rewritable"] is True
        assert all(row["id"] != card["id"] for row in request(local, "/approvals"))
        path = path_for(card)
        replacement = "echo M10_PEER_REVISED >> events"
        for scope_binding, scope_prefix in scoped:
            assert not scope_binding["non_file"]
            error = request(local, scope_prefix + path, {"command": replacement}, status=403, instance=instance)
            assert error.get("code") == "remote_workflow_scoped", error
        stale = request(local, prefix + path, {"command": replacement},
                        status=409, instance=str(uuid.uuid4()))
        assert stale.get("code") == "approval_instance_changed", stale
        request(local, prefix + path_for(card, "reject"), {"command": replacement}, status=400, instance=instance)
        request(local, prefix + path, {"command": None}, status=400, instance=instance)
        invalid = request(local, prefix + path, {"command": " "}, status=400, instance=instance)
        assert "empty" in invalid["error"], invalid
        no_mutation(local, card, prefix)
        assert peer.markers() == []
        assert request(local, prefix + path, {"command": replacement}, instance=instance)["ok"]
        assert pending.result(timeout=12)["exit_code"] == 0
        assert peer.markers() == ["M10_PEER_REVISED"] and local.markers() == ["M10_REVISED"]
        audit(local, card, replacement, prefix)
        print("PASS registered-service rewrite, both scopes, reject and instance restrictions, correct target and audit", flush=True)

        if old:
            binding, prefix = OPERATIONS["bind"](local, "old-peer")
            assert binding["non_file"] and CAPABILITY not in binding["health"]["capabilities"]
            instance = binding["health"]["instance_id"]
            pending, card = start_approval(executor, local, "M10_LEGACY_ORIGINAL", prefix=prefix)
            path = prefix + path_for(card)
            denied = request(local, path, {"command": "echo never >> events"}, status=412, instance=instance)
            assert denied.get("code") == "remote_workflow_approval_rewrite_unsupported", denied
            no_mutation(local, card, prefix)
            assert old.markers() == []
            assert request(local, path, method="POST", instance=instance)["ok"]
            assert pending.result(timeout=12)["exit_code"] == 0
            assert old.markers() == ["M10_LEGACY_ORIGINAL"]
            print("PASS old registered service refuses rewrite and still approves an original command", flush=True)


def main():
    parser = ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--app", type=Path, help="native candidate bundle")
    source.add_argument("--helpers", type=Path, help="directory containing candidate CLI and daemon")
    parser.add_argument("--old-app", type=Path, help="optional pre-M10 baseline bundle for compatibility")
    args = parser.parse_args()
    helpers = (args.helpers or args.app / "Contents/Helpers").resolve(strict=True)
    old_helpers = (args.old_app / "Contents/Helpers").resolve(strict=True) if args.old_app else None

    with tempfile.TemporaryDirectory(prefix="a2s-m1001-", dir="/private/tmp") as directory, ExitStack() as stack:
        root = Path(directory)
        local = ENDPOINT(stack, helpers, root, "local")
        peer = ENDPOINT(stack, helpers, root, "peer")
        old = ENDPOINT(stack, old_helpers, root, "old") if old_helpers else None
        try:
            register_services(local, peer, old)
            for service in filter(None, (local, peer, old)):
                configure(service)
                service.start()
            assert CAPABILITY in local.health["capabilities"], "candidate daemon lacks M10 rewrite capability"
            local_cases(local)
            remote_cases(local, peer, old)
        except BaseException:
            for service in filter(None, (local, peer, old)):
                print(f"--- {service.label} fixture diagnostic ---", flush=True)
                print((service.root / "service.log").read_text(errors="replace")[-3500:], flush=True)
            raise


if __name__ == "__main__":
    main()
