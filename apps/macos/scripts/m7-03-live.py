#!/usr/bin/env python3
"""Run the native health collection and Doctor clients against two loopback daemons."""

import argparse
import importlib.util
import json
from pathlib import Path
import shlex
import subprocess


HERE = Path(__file__).resolve().parent
fixture_spec = importlib.util.spec_from_file_location("m5_workflow", HERE / "m5-remote-workflow.py")
workflow = importlib.util.module_from_spec(fixture_spec)
fixture_spec.loader.exec_module(workflow)


def configure_ssh(service, delay):
    shell = service.root / "fixture-shell"
    shell.write_text(
        "#!/bin/sh\n"
        'case "$SSH_ORIGINAL_COMMAND" in\n'
        '  *===UPTIME===*)\n'
        f"    echo health >> {shlex.quote(str(service.expected))}\n"
        f"    /bin/sleep {delay} ;;\n"
        '  *) exit 31 ;;\n'
        'esac\n'
        'exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"\n'
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--app", type=Path, help="app with agent2ssh and agent2ssh-daemon in Contents/Helpers")
    source.add_argument("--helpers", type=Path, help="directory containing agent2ssh and agent2ssh-daemon")
    args = parser.parse_args()
    helpers = args.helpers if args.helpers else args.app / "Contents/Helpers"
    with workflow.isolated_pair(helpers.resolve()) as (local, peer):
        capability = "health.collect.bound_routes"
        assert all(capability in daemon.health["capabilities"] for daemon in (local, peer))
        configure_ssh(local, 0)
        configure_ssh(peer, 4)
        profile = local.profile / "hosts.json"
        data = json.loads(profile.read_text())
        # The local SSH server accepts only its own fixture's key.
        data["hosts"].append(data["hosts"][0] | {"name": "auth-failure-timeout-alias", "key_path": str(peer.root / "client")})
        profile.write_text(json.dumps(data))
        # Hold a bound, non-listening port so no other process can acquire it.
        with workflow.reserve_port() as unused:
            refused_port = unused.getsockname()[1]
            registry = local.profile / "remotes.toml"
            with registry.open("a") as stream:
                stream.write(
                    f'\n[[remotes]]\nalias = "qa-limited"\nurl = "{peer.url}"\ntoken = "{peer._token}"\n'
                    '[remotes.scope]\nallowed_hosts = ["poc"]\n'
                    f'\n[[remotes]]\nalias = "qa-down"\nurl = "http://127.0.0.1:{refused_port}"\n'
                    f'token = "{peer._token}"\n'
                )
            input_path = local.root.parent / "health-fixture.json"
            input_path.write_text(json.dumps({
                "local_markers": str(local.expected),
                "peer_markers": str(peer.expected),
                "peer_config": str(peer.profile / "hosts.json"),
                "local_port": local.ssh_port,
                "peer_port": peer.ssh_port,
            }))
            command = ["swift", "test", "--package-path", str(HERE.parent), "--disable-automatic-resolution",
                       "--jobs", "3", "--filter", "HealthCollectionTests"]
            subprocess.run(command, env=local.env | {"AGENT2SSH_M7_03_FIXTURE": str(input_path)},
                           check=True, timeout=450)
        assert local.markers() == ["health"]
        assert peer.markers() == ["health", "health"]
        assert set(row["host"] for row in local.request("/health-snapshot")["hosts"]) == {"auth-failure-timeout-alias", "poc"}
        assert set(row["host"] for row in peer.request("/health-snapshot")["hosts"]) == {"poc", "poc-b"}
        print("PASS native bound health collection and Doctor against isolated daemons and two SSH servers")


if __name__ == "__main__":
    main()
