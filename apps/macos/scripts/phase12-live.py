#!/usr/bin/env python3
"""Drive packaged native navigation and YAML with disposable profiles and loopback sshd."""
import argparse
from contextlib import ExitStack
import json
from pathlib import Path
import plistlib
import runpy
import shutil
import subprocess
import tempfile
from uuid import uuid4

from smoke import fixture_daemon, release

HERE = Path(__file__).resolve().parent
Endpoint = runpy.run_path(str(HERE / "m5-remote-workflow.py"))["Endpoint"]
foreground = runpy.run_path(str(HERE / "m8-04-live.py"))["foreground"]


def seed(service, second):
    hosts = service.profile / "hosts.json"
    config = json.loads(hosts.read_text())
    other = json.loads((second.profile / "hosts.json").read_text())["hosts"][0]
    config["hosts"][1] = other | {"name": "poc-b", "tags": ["secondary"]}
    config["proxies"] = [{"id": "fixture-proxy", "name": "Fixture Proxy",
                          "protocol": "socks5", "host": "127.0.0.1", "port": 9911}]
    hosts.write_text(json.dumps(config))
    subprocess.run([service.helpers / "agent2ssh", "known-hosts", "import",
                    "--path", second.root / "known_hosts"], env=service.env, check=True,
                   stdout=service.log, stderr=service.log, timeout=10)
    (service.profile / "native-lifecycle.json").write_text('{"showStatusItem":false}')
    for item in (service, second):
        (item.files / item.label).write_text(item.label)
        shell = item.root / "fixture-shell"
        shell.write_text(shell.read_text().replace("echo PTY-", "touch shell-opened; echo PTY-"))


def drive(args, driver, case, setup=None, check=None, expected_shells=None):
    helpers = args.app / "Contents/Helpers"
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="a12-") as tmp, ExitStack() as stack:
        root = Path(tmp)
        local, beta, peer, remote_beta = endpoints = [
            Endpoint(stack, helpers, root, name) for name in ("local", "beta", "peer", "remote-beta")
        ]
        seed(local, beta)
        seed(peer, remote_beta)
        if setup:
            setup(case, endpoints)
        peer.start()
        local.register(peer)
        local.start()
        if case.startswith("topology"):
            local.request("/forwards", {"host": "poc", "direction": "local", "bind_port": 0,
                                        "target_host": "127.0.0.1", "target_port": 8222})
        if check:
            stack.enter_context(check(case, endpoints))
        app = root / "Navigation Fixture.app"
        shutil.copytree(args.app, app, symlinks=True)
        info = app / "Contents/Info.plist"
        settings = plistlib.loads(info.read_bytes())
        settings["CFBundleIdentifier"] = "org.agent2ssh.fixture.phase12-" + uuid4().hex
        info.write_bytes(plistlib.dumps(settings))
        subprocess.run(["codesign", "--force", "--sign", "-", app], check=True, timeout=20)
        log = stack.enter_context((args.evidence / f"{case}.app.log").open("wb"))
        gui = subprocess.Popen([app / "Contents/MacOS/Agent2SSHNative", "-AppleLanguages", "(zh-Hans)"],
                               env=local.env | {"AGENT2SSH_NATIVE_CLI": str(app / "Contents/Helpers/agent2ssh")},
                               cwd=root, stdout=log, stderr=subprocess.STDOUT)
        stack.callback(release, gui)
        for service in (local, peer):
            assert fixture_daemon(service.url, service.profile) == service.process.pid
        subprocess.run([driver, str(gui.pid), app, case], check=True, timeout=125)
        assert gui.poll() is None
        shells = [item.label for item in endpoints if (item.files / "shell-opened").exists()]
        if expected_shells is not None:
            assert shells == expected_shells.get(case, []), (case, shells)
        elif case == "tabs" and check is not None:
            assert shells == ["peer", "remote-beta"], shells
        elif case == "session-read" and check is not None:
            assert shells == ["peer"], shells
        elif case in ("ping", "peer-ping"):
            assert shells == ["beta" if case == "ping" else "remote-beta"], shells
        else:
            assert not shells, shells
        if case == "yaml":
            saved = next(book for book in local.request("/playbooks/documents") if book["name"] == "phase12")
            assert saved["steps"] == ["echo ALIAS >> events"] * 2, saved["steps"]
            assert saved["x_copy"] == {"number": 13, "retained": True}
            assert saved["x_commands"] == saved["steps"]
            assert saved["x_phase"] == saved["description"] == "preserved"
        for item in endpoints:
            expected = ["ALIAS", "ALIAS"] if case == "yaml" and item is beta else []
            assert item.markers() == expected, (item.label, len(item.markers()))
        print("PASS", case, "verified SSH target and no unintended dispatch", flush=True)


def main(*, suite="phase12", setup=None, check=None, expected_shells=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--lock-root", type=Path, required=True)
    parser.add_argument("cases", nargs="+")
    args = parser.parse_args()
    args.app = args.app.resolve(strict=True)
    args.evidence = args.evidence.resolve()
    args.evidence.mkdir(mode=0o700, parents=True, exist_ok=False)
    if not __debug__ or not all(c.replace("-", "").isalnum() for c in args.cases):
        parser.error("Use valid case names with Python assertions enabled")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", args.app], check=True)
    driver = args.evidence / f"{suite}-ui"
    # Share the AppKit fixture checks, foreground activation and AX helpers.
    source = args.evidence / "main.swift"
    source.write_text((HERE / "navigation-ax.swift").read_text() + "\n" +
                      (HERE / f"{suite}-ui.swift").read_text())
    subprocess.run(["xcrun", "swiftc", source, "-o", driver], check=True, timeout=75)
    failures = []
    with foreground(args.lock_root, 60):
        for case in args.cases:
            print("START", case, flush=True)
            try:
                drive(args, driver, case, setup, check, expected_shells)
            except Exception as error:
                print("FAIL", case, error, flush=True)
                failures.append(case)
    if failures:
        raise SystemExit("Failed cases: " + ", ".join(failures))


if __name__ == "__main__":
    main()
