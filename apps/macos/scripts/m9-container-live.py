#!/usr/bin/env python3
"""Interactive container transport across two real isolated daemons.
By default both runtimes are fixtures. --docker creates only an ephemeral
network-disabled, read-only Alpine probe from a preexisting local image.
"""
import argparse
import base64
from contextlib import ExitStack
import json
from pathlib import Path
import runpy
import shlex
import shutil
import subprocess
import tempfile
import time
import websocket
from smoke import DEFAULT_APP

Service = runpy.run_path(str(Path(__file__).with_name("m8-01-live.py")))["Service"]


def runtime(peer, stack, real):
    apple = peer.root / "bin/container"
    marker = shlex.quote(str(peer.root / "runtime-up"))
    apple.write_text(f"""#!/bin/sh
case "$*" in
  'system status') test -f {marker} ;;
  'system start') echo started >> {marker} ;;
  *) exit 2 ;;
esac
""")
    apple.chmod(0o700)
    docker = peer.root / "bin/docker"
    if real:
        sock = subprocess.check_output(["docker", "context", "inspect", "--format",
                                       "{{.Endpoints.docker.Host}}"], text=True).strip()
        assert sock.startswith("unix://")
        docker.unlink()
        docker.symlink_to(shutil.which("docker"))
        peer.env["DOCKER_HOST"] = sock
        cid = subprocess.check_output(["docker", "run", "--pull=never", "--rm", "--read-only",
                                       "--network=none", "-d", "alpine:3.22", "sleep", "150"], text=True).strip()
        assert len(cid) == 64
        stack.callback(subprocess.run, ["docker", "rm", "-f", cid], check=True, stdout=subprocess.DEVNULL)
        peer.container_id = cid[:12]
    else:
        docker.write_text(docker.read_text().replace("exec)\n", """exec)
  [ "$2" = '-it' ] && [ "$3" = '""" + peer.container_id + """' ] && exec /bin/sh -i
"""))


def exercise(stack, root, helpers, real):
    broker = Service(stack, root, "broker", helpers)
    peer = Service(stack, root, "peer", helpers)
    runtime(peer, stack, real)
    broker.register([("alpha", peer, ""), ("limited", peer, '[remotes.scope]\nallowed_hosts = ["none"]\n')])
    peer.start()
    broker.start()
    binding, prefix = broker.bind("alpha")
    assert binding["container_terminal"]
    limited, short = broker.bind("limited")
    assert not limited["container_terminal"]
    action = "/containers/start-service"
    for expected in (True, False):
        assert broker.request(prefix + action, {"runtime": "apple"})["started"] is expected
    assert (peer.root / "runtime-up").read_text().splitlines() == ["started"]
    assert not (broker.root / "runtime-up").exists()
    broker.request(short + action, {"runtime": "apple"}, status=403)
    print("PASS selected runtime explicit start, idempotent recheck, scoped refusal (fixture)")
    targets = broker.request(prefix + "/containers?includeStopped=true&runtime=docker")["containers"]
    t = next(t for t in targets if t["container_id"].startswith(peer.container_id))
    fields = ("platform", "context", "container_id", "namespace", "instance_id", "exec_binary", "exec_args")
    selected = {key: t.get(key) for key in fields} | {"target_id": t["id"]}

    def connect(route, selection):
        data = base64.b64encode(json.dumps(selection).encode()).decode()
        return websocket.create_connection(broker.url.replace("http:", "ws:") + route +
            "/terminal?host=local:docker:" + t["container_id"], timeout=12, suppress_origin=True,
            header={"Authorization": "Bearer " + broker.token, "X-Agent2SSH-Container-Target": data})

    for route, request, code in [(short, selected, 403), (prefix, dict(selected, context="changed"), 409)]:
        try:
            connect(route, request).close()
        except websocket.WebSocketBadStatusException as error:
            assert error.status_code == code, error.status_code
        else:
            raise AssertionError("stale or scoped terminal accepted")
    ws = connect(prefix, selected)
    stack.callback(ws.close)
    connected = json.loads(ws.recv())
    assert connected["type"] == "connected", connected
    ws.send(json.dumps({"type": "resize", "cols": 97, "rows": 31}))
    time.sleep(0.4)
    ws.send_binary(b"printf 'M9-%s-%s\\n' interactive ok; stty size\r")
    output = b""
    for _ in range(30):
        chunk = ws.recv()
        assert isinstance(chunk, bytes) and chunk, chunk
        output += chunk
        if b"M9-interactive-ok" in output and b"31 97" in output:
            break
    assert b"M9-interactive-ok" in output and b"31 97" in output
    ws.send_binary(b"exit\r")
    ws.close()
    print("PASS scoped and stale target rejected, PTY input, output, resize 97x31, close", "Docker" if real else "fixture")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--helpers", type=Path)
    parser.add_argument("--docker", action="store_true")
    opts = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="a2s-m9-") as temp, ExitStack() as stack:
        exercise(stack, Path(temp), (opts.helpers or opts.app / "Contents/Helpers").resolve(), opts.docker)
    print("PASS probe cleanup")
