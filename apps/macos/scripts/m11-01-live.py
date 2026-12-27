#!/usr/bin/env python3
"""Drive M11-01 in a disposable native app with two local daemons and loopback SSH."""
from argparse import ArgumentParser
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import json
from pathlib import Path
import plistlib
import runpy
import shlex
import shutil
import subprocess
import tempfile
import time
import uuid
from urllib.error import HTTPError
from urllib.request import Request

from smoke import release


HERE = Path(__file__).resolve().parent
OPERATIONS = runpy.run_path(str(HERE / "m6-remote-operations.py"))
ENDPOINT = OPERATIONS["FIXTURE"]["Endpoint"]
FOREGROUND = runpy.run_path(str(HERE / "m8-04-live.py"))["foreground"]


def setup(endpoint):
    (endpoint.profile / "approval_policies.toml").write_text(
        '[[policies]]\nname="Review M11 fixture"\nhosts=["poc","local"]\n'
        'command_pattern="echo M11_*"\nrequires_approval=true\nttl_secs=180\n'
    )
    (endpoint.profile / "copy_redact_rules.json").write_text(
        json.dumps([{"pattern": "M11_SECRET", "replacement": f"[{endpoint.label} redacted]"}])
    )
    (endpoint.profile / "native-lifecycle.json").write_text('{"showStatusItem":false}')


def post(endpoint, path, body):
    request = Request(endpoint.url + path, data=json.dumps(body).encode(), method="POST",
                      headers={"Content-Type": "application/json",
                               "Authorization": f"Bearer {endpoint._token}"})
    try:
        response = endpoint.opener.open(request, timeout=200)
    except HTTPError as error:
        response = error
    with response:
        return response.status, json.load(response)


def queue(pool, endpoint, marker, *, fixed=False):
    target = "local" if fixed else "poc"
    destination = endpoint.files / "fixed-events" if fixed else "events"
    command = f"echo {marker} >> {shlex.quote(str(destination))}"
    path = "/local-exec" if fixed else "/exec"
    future = pool.submit(post, endpoint, path, {"host": target, "command": command})

    def read():
        return next((row for row in endpoint.request("/approvals") if row["command"] == command), None)

    row = OPERATIONS["poll"](read, lambda row: row and row["status"] == "pending", command)
    assert bool(row["context"].get("rewritable")) != fixed, row
    return row, future, read


@contextmanager
def app_process(bundle, endpoint, evidence, case):
    isolated = endpoint.root / f"M11-01 {case}.app"
    shutil.copytree(bundle, isolated, symlinks=True)
    info = isolated / "Contents/Info.plist"
    plist = plistlib.loads(info.read_bytes())
    plist["CFBundleIdentifier"] = f"org.agent2ssh.native.m1101-{uuid.uuid4().hex}"
    info.write_bytes(plistlib.dumps(plist))
    subprocess.run(["codesign", "--force", "--sign", "-", isolated], check=True, timeout=30)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", isolated], check=True, timeout=30)
    with (evidence / f"{case}.app.log").open("wb") as log:
        process = subprocess.Popen(
            [isolated / "Contents/MacOS/Agent2SSHNative", "-AppleLanguages", "(en)"],
            env=endpoint.env | {"AGENT2SSH_NATIVE_CLI": str(isolated / "Contents/Helpers/agent2ssh")},
            cwd=endpoint.root, stdout=log, stderr=subprocess.STDOUT,
        )
        try:
            yield process, isolated
        finally:
            release(process)


def pending(*cases):
    for row, future, read in cases:
        assert not future.done() and read()["status"] == "pending", row["id"]


def settle(case, decision):
    row, future, read = case
    status, result = future.result(timeout=12)
    if decision == "approved":
        assert status == 200 and result["exit_code"] == 0, (status, result)
    else:
        assert status == 403 and "rejected" in result["error"].lower(), (status, result)
    assert read()["status"] == decision, row["id"]


def drive(driver, process, bundle, phase, row, *extra):
    subprocess.run([driver, str(process.pid), bundle, phase, row["id"], row["command"], *extra],
                   check=True, timeout=105)


def run(args, evidence):
    helpers = args.app / "Contents/Helpers"
    with tempfile.TemporaryDirectory(prefix="a11-01-", dir="/private/tmp") as directory, ExitStack() as stack:
        root = Path(directory)
        peer = ENDPOINT(stack, helpers, root, "peer")
        setup(peer)
        peer.start()
        local = ENDPOINT(stack, helpers, root, "local")
        local.register(peer)
        setup(local)
        local.start()
        binding, prefix = OPERATIONS["bind"](local)
        registry = prefix.split("/")[3]
        assert binding["health"]["instance_id"] == peer.health["instance_id"]
        pool = ThreadPoolExecutor(max_workers=3)
        cases = []
        try:
            fixed = queue(pool, local, "M11_SECRET_FIXED", fixed=True)
            cases.append((local, fixed))
            editable = queue(pool, local, "M11_ORIGINAL")
            cases.append((local, editable))
            remote = queue(pool, peer, "M11_PEER_ORIGINAL")
            cases.append((peer, remote))
            fixture = root / "fixture.json"
            fixture.write_text(json.dumps({"root": directory, "registry": registry,
                                           "fixed": fixed[0]["id"], "remote": remote[0]["id"]}))
            if not args.ui_only:
                with (evidence / "swift-live.log").open("wb") as log:
                    subprocess.run(["swift", "test", "--package-path", HERE.parent, "--jobs", "3",
                                    "--disable-automatic-resolution", "--filter", "M11ApprovalLiveTests"],
                                   env=local.env | {"AGENT2SSH_M11_01_FIXTURE": str(fixture)},
                                   stdout=log, stderr=subprocess.STDOUT, timeout=300, check=True)
                print("PASS original and draft copy through real local/peer rules to a unique pasteboard", flush=True)
            pending(fixed, editable, remote)
            if args.no_ui:
                return

            driver = evidence / "m11-01-ax"
            subprocess.run(["xcrun", "swiftc", HERE / "m11-01-ui.swift", "-o", driver],
                           check=True, timeout=60)
            with FOREGROUND(args.lock_root, 0):
                with app_process(args.app, local, evidence, "candidate") as (process, bundle):
                    drive(driver, process, bundle, "navigation", editable[0], fixed[0]["id"], fixed[0]["command"])
                    drive(driver, process, bundle, "draft", editable[0], fixed[0]["id"], fixed[0]["command"])
                    pending(fixed, editable, remote)
                    assert not local.markers() and not peer.markers() and not (local.files / "fixed-events").exists()
                    drive(driver, process, bundle, "cancel", fixed[0])
                    pending(fixed)
                    drive(driver, process, bundle, "reject", fixed[0])
                    settle(fixed, "rejected")
                    assert not (local.files / "fixed-events").exists()
                    drive(driver, process, bundle, "approve", editable[0])
                    settle(editable, "approved")
                    assert local.markers() == ["M11_ORIGINAL"] and not peer.markers()

                    drive(driver, process, bundle, "peer", remote[0])
                    drive(driver, process, bundle, "cancel", remote[0])
                    pending(remote)
                    drive(driver, process, bundle, "approve", remote[0])
                    settle(remote, "approved")
                    assert peer.markers() == ["M11_PEER_ORIGINAL"]
                    assert local.markers() == ["M11_ORIGINAL"]
                if args.old_app:
                    control = ENDPOINT(stack, args.old_app / "Contents/Helpers", root, "baseline")
                    setup(control)
                    control.start()
                    old_case = queue(pool, control, "M11_BASELINE")
                    cases.append((control, old_case))
                    with app_process(args.old_app, control, evidence, "baseline") as (process, bundle):
                        drive(driver, process, bundle, "baseline", old_case[0])
                    pending(old_case)
        finally:
            for endpoint, (row, _, read) in cases:
                if read()["status"] == "pending":
                    post(endpoint, f"/approvals/{row['id']}/reject", {})
            pool.shutdown(wait=False, cancel_futures=True)


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--old-app", type=Path, help="optional M10 control package")
    parser.add_argument("--lock-root", type=Path,
                        default=HERE.parents[3] / "agent2ssh-mac11-handoff")
    parser.add_argument("--evidence", type=Path)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--no-ui", action="store_true", help="run real copy and review checks without a window")
    modes.add_argument("--ui-only", action="store_true", help="skip the live Swift test, run packaged AX checks")
    args = parser.parse_args()
    args.app = args.app.resolve(strict=True)
    if args.old_app:
        args.old_app = args.old_app.resolve(strict=True)
    if not args.no_ui and not args.lock_root.is_dir():
        parser.error("the UI run requires the existing shared handoff directory")
    if args.evidence:
        evidence = args.evidence.resolve()
        evidence.mkdir(parents=True, exist_ok=False)
    else:
        evidence = Path(tempfile.mkdtemp(prefix="a11-01-evidence-", dir="/private/tmp"))
    print(f"M11-01 evidence: {evidence}", flush=True)
    run(args, evidence)


if __name__ == "__main__":
    main()
