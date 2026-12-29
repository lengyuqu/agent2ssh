#!/usr/bin/env python3
"""Exercise a packaged daemon with two local shells and a real loopback SSH tab."""
import argparse
from contextlib import ExitStack
import json
from pathlib import Path
import runpy
from urllib.parse import quote
from urllib.request import Request, urlopen
from uuid import UUID, uuid4

import websocket

from smoke import DEFAULT_APP


sftp = runpy.run_path(str(Path(__file__).with_name("sftp-smoke.py")))


def receive_until(ws, marker):
    output = bytearray()
    while marker not in output:
        frame = ws.recv()
        assert isinstance(frame, bytes) and frame, frame
        output.extend(frame)


def run(app, named=False):
    with sftp["fixture"](app) as (root, env, addr, daemon, _, api, relays), ExitStack() as stack:
        health = api("/health")
        assert health["pid"] == daemon.pid and "terminal.local" in health["capabilities"]
        profile = Path(env["AGENT2SSH_CONFIG_DIR"])
        assert Path(health["config_dir"]).resolve() == profile.resolve()
        token = (profile / "daemon.token").read_text().strip()
        auth = {"Authorization": f"Bearer {token}"}
        settings = Request(f"http://{addr}/recordings/config", data=b'{"enabled":true}',
                           headers={**auth, "Content-Type": "application/json"}, method="PUT")
        with urlopen(settings, timeout=4) as response:
            assert json.load(response)["enabled"]

        targets = ["local", "local"]
        if named:
            assert "terminal.local.environments" in health["capabilities"]
            # Both panes use zsh. A client keying them by the executable would
            # broadcast to the wrong pane and misattribute its recording.
            definitions = []
            targets = ["local:alpha", "local:beta"]
            for host in targets:
                name = host.split(":")[1]
                directory = root / f"{name} 中文"
                directory.mkdir()
                definitions.append(f"""[[environment]]
id = "{name}"
base = "zsh"
cwd = "{directory}"
prelude = "export FIRST=$SAMPLE && echo initialized >> starts"
[environment.env]
SAMPLE = "fixture-{name}"
""")
            (profile / "environments.toml").write_text("\n".join(definitions))
            listing = api("/local-environments")
            rows = {e["id"]: e for e in listing["environments"]}
            assert all(rows[host]["terminal_available"] for host in targets)
            assert "fixture-alpha" not in json.dumps(listing)

        def local(host):
            ws = websocket.create_connection(
                f"ws://{addr}/local-terminal?host={quote(host, safe='')}", timeout=10, suppress_origin=True,
                header={**auth, "X-Agent2SSH-Workflow-Instance": health["instance_id"]})
            stack.callback(ws.close, timeout=0.2)
            info = json.loads(ws.recv())
            assert info["type"] == "connected" and info["target_kind"] == "local" and info["host"] == host
            assert info["shell"] and not info["fingerprint_sha256"] and not info["host_key_algorithm"]
            UUID(info["terminal_id"])
            assert info["recording_id"]
            ws.send(json.dumps({"type": "resize", "cols": 101, "rows": 37}))
            ws.send_binary(b"stty size\r")
            receive_until(ws, b"37 101")
            if named:
                name = host.split(":")[1]
                assert info["shell"] == "zsh"
                assert (root / f"{name} 中文/starts").read_text() == "initialized\n"
                ws.send_binary(b'echo "$FIRST" > observed\r')
                observed = root / f"{name} 中文/observed"
                sftp["wait"](lambda: observed.exists() and observed.read_text().strip() == f"fixture-{name}",
                             "variable in the interactive shell")
            return ws, info

        first, first_info = local(targets[0])
        second, second_info = local(targets[1])
        assert first_info["terminal_id"] != second_info["terminal_id"]
        assert first_info["recording_id"] != second_info["recording_id"]
        ssh = sftp["Terminal"](addr, profile, "a")
        stack.callback(ssh.close)
        ssh_id = ssh.route.rsplit("/", 1)[1]
        assert len(api("/sessions/usage")["sessions"]) == 3

        # Only a real SSH terminal owns an SFTP attachment. Exercise it while
        # the other two tabs are alive, without opening a second connection.
        local_route = "/sftp/terminal/" + first_info["terminal_id"]
        sftp["assert_status"](404, lambda: api(local_route, {"operation": "list", "path": "."}),
                              "terminal is no longer connected")
        source, dest = root / "home/send", root / "home/receive"
        source.write_bytes(bytes(range(256)) * 1024)
        remote = root / "a/remote/本机 target.bin"
        for op, path in [("upload", source), ("download", dest)]:
            result = api(ssh.route, {"operation": op, "path": str(remote), "local_path": str(path),
                                     "transfer_id": str(uuid4())})
            assert result["bytes"] == source.stat().st_size
        assert source.read_bytes() == remote.read_bytes() == dest.read_bytes()
        assert [relay.count for relay in relays] == [1, 0]
        print("PASS local tabs have no SFTP attachment, SSH reused one connection for 256 KiB round trip")

        # Quotes make the rendered output distinct from the echoed input.
        request = {"command": 'echo L1_""MIXED', "targets": [
            {"terminal_id": first_info["terminal_id"], "host": first_info["host"]},
            {"terminal_id": ssh_id, "host": "a"}], "all_or_nothing": True}
        route = "/terminal/broadcast"
        preview = api(route + "/preview", request)
        assert not preview["enqueued_any"] and all(t["authorized"] for t in preview["targets"])
        sent = api(route, request)
        assert len(sent["targets"]) == 2 and all(t["sent"] for t in sent["targets"]), sent
        receive_until(first, b"L1_MIXED")
        ssh.expect(b"L1_MIXED")
        first.close(timeout=0.3)
        sftp["wait"](lambda: len(api("/sessions/usage")["sessions"]) == 2, "first local close")
        stale = api(route, {**request, "command": 'echo L1_""STALE'})
        assert not stale["enqueued_any"] and not any(t["sent"] for t in stale["targets"])
        second.send_binary(b'echo L1_""SECOND\r')
        receive_until(second, b"L1_SECOND")
        ssh.close()
        second.close(timeout=0.3)
        sftp["wait"](lambda: not api("/sessions/usage")["sessions"], "session release")

        def replay(info):
            cast = api("/recordings/" + info["recording_id"])
            assert cast["info"]["host"] == info["host"]
            assert cast["info"]["localShell"] == info["shell"]
            events = [json.loads(line) for line in cast["content"].splitlines()[1:]]
            assert any(e[1:] == ["r", "101x37"] for e in events)
            return "".join(data for _, kind, data in events if kind == "o")

        one, two = replay(first_info), replay(second_info)
        if named:
            for name, content in [("alpha", one), ("beta", two)]:
                assert (root / f"{name} 中文/starts").read_text() == "initialized\n"
                assert "export FIRST=" not in content and "fixture-" not in content
            print("PASS named PTYs preserved separate cwd, variables and exact recording IDs")
        assert one.count("L1_MIXED") == 1 and "L1_SECOND" not in one
        assert "L1_MIXED" not in two and "L1_STALE" not in two and "L1_SECOND" in two
        print("PASS mixed broadcast, stale target rejection, per-pane recordings and session cleanup")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--named", action="store_true", help="use two named environments on the same shell")
    args = parser.parse_args()
    run(args.app.resolve(), args.named)
