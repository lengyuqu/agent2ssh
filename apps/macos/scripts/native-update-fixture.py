"""F82 isolated complete app upgrade. Run from the repo root with --lock-root."""
import argparse
from contextlib import contextmanager
import hashlib
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import plistlib
import select
import shutil
import signal
import stat
import socket
import subprocess
import tempfile
import threading
import time
import uuid

import smoke

SCRIPT = Path(__file__).resolve().parent
NAME = "Agent2SSH Native.app"
GUI = "Contents/MacOS/Agent2SSHNative"
HELPERS = "Contents/Helpers"
FILES = [GUI] + [f"{HELPERS}/{name}" for name in
                 ("agent2ssh", "agent2ssh-daemon", "agent2ssh-mcp", "NativeInstaller")]


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def verify(app):
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    print("App", app, info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"])
    hashes = {}
    for path in FILES + ["Contents/Resources/icon.icns"]:
        hashes[path] = hashlib.sha256((app / path).read_bytes()).hexdigest()
    for table in sorted(app.rglob("Localizable.strings")):
        hashes[str(table.relative_to(app))] = hashlib.sha256(table.read_bytes()).hexdigest()
    assert sum(name.endswith("Localizable.strings") for name in hashes) == 2
    print(json.dumps(hashes))
    return hashes


@contextmanager
def desktop(root):
    lock = root / "ui.lock"
    owner = lock / "owner"
    value = f"{os.getpid()} {socket.gethostname()} F82 {time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}"
    deadline = time.monotonic() + 1800
    while True:
        try:
            lock.mkdir()
            break
        except FileExistsError:
            if time.monotonic() >= deadline:
                raise
            time.sleep(1)
    owner.write_text(value)
    try:
        assert not smoke_screen_locked(), "screen locked"
        yield
    finally:
        if owner.read_text() == value:
            owner.unlink()
            lock.rmdir()


def smoke_screen_locked():
    data = subprocess.check_output(["ioreg", "-n", "Root", "-d", "1", "-a"])
    return b"<key>IOConsoleLocked</key>\n\t<true/>" in data or b"CGSSessionScreenIsLocked</key>\n\t\t\t<true/>" in data


def wait(test, timeout=30):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        result = test()
        if result:
            return result
        time.sleep(.15)
    raise TimeoutError(test)


def path_of(pid):
    result = subprocess.run(["ps", "-p", str(pid), "-o", "comm="], capture_output=True, text=True)
    return result.stdout.strip()


def gui_pid(app):
    path = (app / GUI).resolve()
    lines = output("ps", "-ax", "-o", "pid=,comm=").splitlines()
    for line in lines:
        parts = line.strip().split(maxsplit=1)
        if len(parts) == 2 and parts[1].endswith("/" + GUI) and Path(parts[1]).resolve() == path:
            return int(parts[0])


def mcp_request(process, request_id, method, params=None):
    request = dict(jsonrpc="2.0", id=request_id, method=method)
    if params is not None:
        request["params"] = params
    process.stdin.write(json.dumps(request) + "\n")
    process.stdin.flush()
    if not select.select([process.stdout], [], [], 10)[0]:
        raise TimeoutError(f"MCP {method} timed out")
    response = json.loads(process.stdout.readline())
    assert response["id"] == request_id and "result" in response, response
    return response["result"]


def mcp_version(process):
    result = mcp_request(process, 1, "initialize", dict(
        protocolVersion="2024-11-05", capabilities={}, clientInfo=dict(name="F82", version="1")))
    print("MCP", process.pid, result["serverInfo"])


def prepare(base, tool, out, port, private):
    identifier = "org.agent2ssh.native-poc.fixture." + uuid.uuid4().hex
    key = output(tool, "key", private)
    feed = f"http://127.0.0.1:{port}/native-update.json"
    notes = private.parent / "notes"
    notes.write_text("F82 — 完整应用包更新 / Full bundle update")
    hashes = {}
    for build in (1, 2):
        app = out / f"N{build}" / NAME
        shutil.copytree(base, app, symlinks=True)
        path = app / "Contents/Info.plist"
        plist = plistlib.loads(path.read_bytes())
        plist.update(CFBundleIdentifier=identifier, CFBundleVersion=str(build),
                     NativeUpdateFeed=feed, NativeUpdatePublicKey=key)
        path.write_bytes(plistlib.dumps(plist))
        subprocess.run(["codesign", "--force", "--sign", "-", app], check=True)
        hashes[build] = verify(app)
        archive = out / f"Agent2SSH-Native-arm64-{build}.zip"
        subprocess.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive], check=True)
        subprocess.run([tool, "sign", archive, private, notes, out / f"build-{build}.json"], check=True)
        roundtrip = private.parent / f"roundtrip-{build}"
        subprocess.run(["ditto", "-x", "-k", archive, roundtrip], check=True)
        assert verify(roundtrip / NAME) == hashes[build]
    return hashes


class Server(SimpleHTTPRequestHandler):
    delay = 0

    def copyfile(self, source, target):
        try:
            while data := source.read(65536):
                target.write(data)
                if self.path.endswith(".zip"):
                    time.sleep(self.delay)
        except (BrokenPipeError, ConnectionResetError):
            print("Loopback client canceled the transfer", flush=True)


def run(args, root, server, hashes):
    install = root / "install"
    install.mkdir()
    app = install / NAME
    shutil.copytree(args.out / "N1" / NAME, app, symlinks=True)
    if args.quit_guard:
        with smoke.reserve_port() as port:
            ssh_port = port.getsockname()[1]
            profile, ssh_config = smoke.make_fixture(root, ssh_port)
    else:
        profile = root / "profile"
        profile.mkdir(mode=0o700)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        address = "127.0.0.1:" + str(sock.getsockname()[1])
    env = smoke.fixture_environment(root, profile, address)
    env["TMPDIR"] = str(root)
    env["AGENT2SSH_NATIVE_CLI"] = str(app / HELPERS / "agent2ssh")
    base_url = "http://" + address
    log = (args.out / "gui.log").open("w")
    ax = root / "ax"
    subprocess.run(["swiftc", "-swift-version", "6", SCRIPT / "native-update-ui.swift", "-o", ax], check=True)
    daemon = mcp = gui = sshd = None
    pid = None

    def ui(*steps):
        assert Path(path_of(pid)).resolve() == (app / GUI).resolve()
        subprocess.run([ax, str(pid), args.out, *steps], check=True, timeout=80)

    def launch():
        nonlocal gui, pid
        gui = subprocess.Popen([app / GUI], env=env, stdout=log, stderr=log)
        pid = gui.pid
        wait(lambda: Path(path_of(pid)).resolve() == (app / GUI).resolve())
        print("GUI", pid, app / GUI)

    def health():
        return smoke.fixture_daemon(base_url, profile)

    def cli():
        command = app / HELPERS / "agent2ssh"
        process = subprocess.Popen([command, "daemon", "status", "--json"], env=env,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        print("CLI", process.pid, command)
        raw, _ = process.communicate(timeout=10)
        assert process.returncode == 0 and json.loads(raw)
        print("CLI status OK")

    try:
        if args.quit_guard:
            ssh_log = args.out / "sshd.log"
            with ssh_log.open("w") as ssh_output:
                sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", ssh_config], env=env,
                                        stdout=ssh_output, stderr=ssh_output, start_new_session=True)
            smoke.wait_sshd(sshd, ssh_port, ssh_log)
            subprocess.run([app / HELPERS / "agent2ssh", "known-hosts", "import", "--path", root / "known_hosts"],
                           env=env, check=True)
        daemon = subprocess.Popen([app / HELPERS / "agent2ssh-daemon"], env=env, stdout=log, stderr=log)
        assert wait(health) == daemon.pid and path_of(daemon.pid) == str(app / HELPERS / "agent2ssh-daemon")
        print("Health", address, profile, daemon.pid, path_of(daemon.pid))
        mcp = subprocess.Popen([app / HELPERS / "agent2ssh-mcp"], env=env, stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=log, text=True)
        mcp_version(mcp)
        print("MCP path", path_of(mcp.pid))
        cli()
        launch()
        if args.quit_guard:
            ui("connect")
        ui("about", "version", "status")
        feed = args.out / "native-update.json"
        shutil.copyfile(args.out / "build-1.json", feed)
        ui("check", "current")
        feed.unlink()
        ui("check", "network")
        signed = json.loads((args.out / "build-2.json").read_text())
        signed["signature"] = "A" * len(signed["signature"])
        feed.write_text(json.dumps(signed))
        ui("check", "invalid")
        shutil.copyfile(args.out / "build-2.json", feed)
        ui("check", "available", "download", "progress", "cancel", "cancelled")
        assert gui.poll() is None and verify(app) == hashes[1]
        Server.delay = 0
        archive = args.out / "Agent2SSH-Native-arm64-2.zip"
        with archive.open("r+b") as file:
            first = file.read(1)
            file.seek(0)
            file.write(b"X")
            file.flush()
            try:
                ui("download", "invalid")
            finally:
                file.seek(0)
                file.write(first)
        ui("download", "ready", "status", "capture", "install", "decline", "ready", "later", "cancelled")
        assert gui.poll() is None and verify(app) == hashes[1]
        install.chmod(0o500)
        try:
            ui("download", "destination")
        finally:
            install.chmod(0o700)
        ui("download", "ready")
        if args.quit_guard:
            ui("install", "confirm", "veto", "ready")
            assert gui.poll() is None and verify(app) == hashes[1] and health() == daemon.pid
            print("PASS AppKit close protection veto preserved PID and staged update")
        staged = next(install.glob(".agent2ssh-update-*/" + NAME))
        os.chflags(staged, stat.UF_IMMUTABLE)
        try:
            ui("install", "confirm", *(["quit-session"] if args.quit_guard else []))
            assert gui.wait(timeout=25) == 0
            pid = wait(lambda: gui_pid(app))
            assert pid != gui.pid and verify(app) == hashes[1]
            ui("about", "restored", "version")
            print("PASS failed exchange restarted original bundle")
        finally:
            os.chflags(staged, 0)
        shutil.rmtree(staged.parent)
        old_pid = pid
        ui("check", "available", "download", "ready", "install", "confirm")
        wait(lambda: not path_of(old_pid))
        pid = wait(lambda: gui_pid(app))
        print("Restart", pid, path_of(pid))
        assert pid != old_pid and verify(app) == hashes[2]
        ui("about", "version", "installed", "check", "current")
        shutil.copyfile(args.out / "build-1.json", feed)
        ui("check", "current")
        server.shutdown()
        server.server_close()
        ui("check", "network")
        assert health() == daemon.pid and mcp.poll() is None
        print("Retained daemon", daemon.pid, path_of(daemon.pid), "MCP", mcp.pid, path_of(mcp.pid))
        assert mcp_request(mcp, 2, "ping") == {}
        print("MCP ping OK")
        cli()
        os.kill(pid, signal.SIGTERM)
        wait(lambda: not gui_pid(app))
        backup = next(install.glob(".agent2ssh-update-*/" + NAME))
        assert verify(backup) == hashes[1]
        subprocess.run([args.tool, "restore", app, backup], check=True)
        assert verify(app) == hashes[1]
        launch()
        ui("about", "version")
        print("PASS complete upgrade and rollback")
    finally:
        # Let a faulting installer finish its own recovery before removing its
        # fixture. A relaunched app can appear after the original PID exits.
        matching_installer = str(install)
        try:
            wait(lambda: not any("NativeInstaller" in row and matching_installer in row
                                 for row in output("ps", "-ax", "-o", "command=").splitlines()), 35)
        except TimeoutError:
            print("Install cleanup timed out")
        if gui_pid(app):
            os.kill(gui_pid(app), signal.SIGTERM)
            wait(lambda: not gui_pid(app))
        for process in (gui, mcp, daemon):
            if process:
                smoke.release(process)
        if sshd:
            smoke.release(sshd, group=True)
        log.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--lock-root", type=Path, required=True)
    parser.add_argument("--tool", type=Path, default=SCRIPT.parent / ".build/out/Products/Release/NativeUpdateFeed")
    parser.add_argument("--reuse-source", type=Path, help="copy earlier fixture artifacts and reuse the signed loopback port")
    parser.add_argument("--ui", action="store_true")
    parser.add_argument("--quit-guard", action="store_true", help="also veto an update with a live loopback SSH terminal")
    args = parser.parse_args()
    args.out.mkdir()
    with tempfile.TemporaryDirectory(prefix="a82.", dir="/private/tmp") as tmp:
        root = Path(tmp)
        handler = lambda *a, **kw: Server(*a, directory=str(args.out), **kw)
        port = 0
        if args.reuse_source:
            from urllib.parse import urlparse
            for path in args.reuse_source.iterdir():
                if path.name in {"N1", "N2"}:
                    shutil.copytree(path, args.out / path.name, symlinks=True)
                elif path.suffix == ".zip" or path.name in {"build-1.json", "build-2.json"}:
                    shutil.copyfile(path, args.out / path.name)
            info = plistlib.loads((args.out / "N1" / NAME / "Contents/Info.plist").read_bytes())
            source = urlparse(info["NativeUpdateFeed"])
            assert source.hostname == "127.0.0.1"
            port = source.port
        with ThreadingHTTPServer(("127.0.0.1", port), handler) as server:
            if args.reuse_source:
                hashes = {n: verify(args.out / f"N{n}" / NAME) for n in (1, 2)}
            else:
                private = root / "secret"
                try:
                    hashes = prepare(args.app, args.tool, args.out, server.server_port, private)
                finally:
                    private.unlink(missing_ok=True)
            if args.ui:
                Server.delay = .02
                threading.Thread(target=server.serve_forever, daemon=True).start()
                try:
                    with desktop(args.lock_root):
                        run(args, root, server, hashes)
                finally:
                    server.shutdown()


if __name__ == "__main__":
    main()
