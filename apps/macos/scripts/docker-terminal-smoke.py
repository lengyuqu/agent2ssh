#!/usr/bin/env python3
"""Exercise the packaged Docker row, real Terminal.app, and a stale Docker ID.

Uses two local disposable, network-disabled containers from a cached image.
Run from the repository root on a Mac with no running Terminal.app instance.
The driver will not start an engine, pull an image, or reuse an existing target.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
import uuid
from contextlib import ExitStack

import smoke

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("f43", HERE / "f43-container-terminal-fixture.py")
f43 = importlib.util.module_from_spec(spec)
spec.loader.exec_module(f43)


def output(*args, **kwargs):
    return subprocess.check_output(args, text=True, timeout=60, **kwargs).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--lock-root", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--image", default="alpine:3.20")
    opts = parser.parse_args()
    docker = shutil.which("docker")
    if not docker or os.environ.get("DOCKER_HOST") or os.environ.get("DOCKER_CONTEXT"):
        raise SystemExit("Use a local Docker context without overrides.")
    endpoint = output(docker, "context", "inspect", "--format", "{{.Endpoints.docker.Host}}")
    if not endpoint.startswith("unix://"):
        raise SystemExit("A local Docker socket is required.")
    engine = output(docker, "info", "--format", "{{.ID}}")
    image = output(docker, "image", "inspect", "--format", "{{.Id}}", opts.image)
    app = opts.app.resolve()
    evidence = opts.evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=False)
    run = uuid.uuid4().hex[:12]
    marker = f"/tmp/m4-{run}"
    label = "org.agent2ssh.test=" + run
    with ExitStack() as stack:
        lock = f43.UiLock(opts.lock_root)
        lock.acquire()
        stack.callback(lock.release)
        if f43.screen_locked() or subprocess.run(["pgrep", "-x", "Terminal"], stdout=subprocess.DEVNULL).returncode == 0:
            raise SystemExit("Needs an unlocked screen with Terminal.app closed.")
        tmp = Path(stack.enter_context(tempfile.TemporaryDirectory(dir="/private/tmp", prefix="m4docker-")))
        ax = tmp / "ax"
        subprocess.run(["swiftc", HERE / "f43-container-terminal-ui.swift", "-o", ax], check=True)
        profile = tmp / "profile"
        profile.mkdir(mode=0o700)
        (profile / "hosts.json").write_text('{"schema_version":1,"hosts":[]}')
        addr = f"127.0.0.1:{f43.reserve_port()}"
        env = smoke.fixture_environment(tmp, profile, addr)
        env.update(DOCKER_HOST=endpoint, AGENT2SSH_CONTAINER_AUTOSTART="0", TMPDIR=str(tmp))
        assert output(docker, "info", "--format", "{{.ID}}", env=env) == engine
        fixture = tmp / "QA.app"
        shutil.copytree(app, fixture, symlinks=True)
        executable = "Contents/MacOS/Agent2SSHNative"
        assert (app / executable).read_bytes() == (fixture / executable).read_bytes()
        subprocess.run(["/usr/libexec/PlistBuddy", "-c", "Set :CFBundleIdentifier org.agent2ssh.docker-" + run,
                        fixture / "Contents/Info.plist"], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", fixture], check=True)
        subprocess.run(["codesign", "--verify", "--strict", "--deep", fixture], check=True)
        helpers = fixture / "Contents/Helpers"
        env["AGENT2SSH_NATIVE_CLI"] = str(helpers / "agent2ssh")
        log = stack.enter_context((tmp / "process.log").open("w"))

        def launch(path, *args):
            process = subprocess.Popen([path, *args], env=env, stdout=log, stderr=log)
            stack.callback(smoke.release, process)
            time.sleep(.3)
            assert Path(output("ps", "-p", str(process.pid), "-o", "comm=")).resolve() == path.resolve()
            return process

        def create(name):
            target = output(docker, "run", "--pull=never", "--network=none", "--label", label,
                            "--hostname", name, "--name", name, "-d", image, "sleep", "600", env=env)
            assert re.fullmatch("[0-9a-f]{64}", target)
            stack.callback(subprocess.run, [docker, "rm", "-f", target], env=env,
                           timeout=30, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return target

        daemon = launch(helpers / "agent2ssh-daemon")
        f43.wait_daemon(daemon, "http://" + addr, profile)
        first = f"a2s-{run}-a"
        second = f"a2s-{run}-b"
        a, b = create(first), create(second)
        gui = launch(fixture / executable, "-AppleLanguages", "(zh-Hans)")
        time.sleep(2)
        print(f"GUI {gui.pid}, daemon {daemon.pid}, profile {profile}, targets {a[:12]} {b[:12]}", flush=True)

        def drive(mode):
            subprocess.run([ax, mode, str(gui.pid), evidence, "docker_exec:local:" + a[:12],
                            "docker_exec:local:" + b[:12]], check=True, timeout=65)
            return json.loads((evidence / f"f43-ui-{mode}.json").read_text())

        assert not f43.terminal_windows()
        assert first in drive("docker-open-row")["notice"]
        f43.wait_until("single terminal prompt", 20, lambda: f43.terminal_windows() == 1 and
                       "/ #" in output(ax, "terminal-text"))
        assert output(docker, "info", "--format", "{{.ID}}") == engine
        terminal_pid = output("pgrep", "-x", "Terminal")
        if not terminal_pid.isdigit() or f43.terminal_windows() != 1:
            raise RuntimeError("Expected exactly one new Terminal window")
        output(ax, "terminal-type", "hostname", "1")
        f43.wait_until("target hostname", 10, lambda: first in output(ax, "terminal-text"))
        if output("pgrep", "-x", "Terminal") != terminal_pid or f43.terminal_windows() != 1:
            raise RuntimeError("Terminal ownership changed")
        stack.callback(output, ax, "quit-empty-fixture-terminal", terminal_pid)
        command = f'[ "$(hostname)" = "{first}" ] && echo {run} > {marker}'
        output(ax, "terminal-type", command, "1")
        f43.wait_until("marker on A", 12, lambda: subprocess.run(
            [docker, "exec", a, "test", "-f", marker], env=env, timeout=5).returncode == 0)
        assert output(docker, "exec", a, "cat", marker, env=env) == run
        subprocess.run([docker, "exec", b, "test", "!", "-e", marker], env=env, check=True)
        assert not Path(marker).exists()
        print("PASS marker only on A", flush=True)
        assert f43.terminal_windows() == 1 and run in output(ax, "terminal-text")
        output(ax, "terminal-type", "exit", "1")
        time.sleep(1)
        if f43.terminal_windows() == 1 and run in output(ax, "terminal-text"):
            output(ax, "terminal-close")
        assert not f43.terminal_windows()
        output(docker, "rm", "-f", b, env=env)
        replacement = create(second)
        assert replacement != b
        refusal = drive("stale-row-b")
        assert "未请求打开终端" in refusal["error"] and not f43.terminal_windows()
        assert smoke.fixture_daemon("http://" + addr, profile) == daemon.pid
        print("PASS stale row refused after same-name recreation", flush=True)
    assert not output(docker, "ps", "-aq", "--filter", "label=" + label)
    print("PASS disposable targets removed")


if __name__ == "__main__":
    main()
