#!/usr/bin/env python3
"""Verify independent file operations against packaged helpers and isolated SSH services."""
import argparse
import json
from pathlib import Path
import runpy
import shlex
import subprocess

HERE = Path(__file__).resolve().parent
FIXTURE = runpy.run_path(str(HERE / "m5-remote-workflow.py"))


def exercise(app, evidence):
    helpers = app.resolve(strict=True) / "Contents/Helpers"
    with FIXTURE["isolated_pair"](helpers) as (local, registered):
        for endpoint in (local, registered):
            shell = endpoint.root / "fixture-shell"
            marker = shlex.quote(str(endpoint.root / "m11-pty-opened"))
            banner = f"echo PTY-{endpoint.label}"
            original = shell.read_text()
            assert banner in original
            shell.write_text(original.replace(banner, f"touch {marker}; {banner}"))
            (endpoint.files / "m11-editor.txt").write_text("original\n")
            chmod = endpoint.files / "m11-mode.txt"
            chmod.write_text("chmod fixture\n")
            chmod.chmod(0o644)
        with (local.profile / "remotes.toml").open("a") as registry:
            registry.write(
                '\n[[remotes]]\nalias = "qa-restricted"\n'
                f'url = "{registered.url}"\ntoken = "{registered._token}"\n'
                '[remotes.scope]\nallowed_hosts = ["poc"]\n'
            )

        command = ["swift", "test", "--package-path", str(HERE.parent), "--jobs", "3",
                   "--disable-automatic-resolution", "--filter", "M1102FileActionsLiveTests|IndependentFilePaneTests"]
        root = local.root.parent
        env = local.env | {"AGENT2SSH_M11_02_FIXTURE": str(root)}
        result = subprocess.run(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, timeout=900)
        if evidence:
            evidence.mkdir(parents=True, exist_ok=True)
            (evidence / "swift-live.log").write_text(result.stdout)
        if result.returncode or "textEditingAndPermissionsUseTheFrozenFileOnlyRoute() passed" not in result.stdout:
            print(result.stdout)
            raise RuntimeError("The isolated independent file checks did not pass")
        for endpoint in (local, registered):
            assert (endpoint.files / "m11-editor.txt").read_text() == "external changes\n"
            assert (endpoint.files / "m11-mode.txt").stat().st_mode & 0o777 == 0o640
            # SFTP must not run the fixture's interactive SSH shell path.
            assert not endpoint.markers(), endpoint.markers()
            assert not (endpoint.root / "m11-pty-opened").exists()
        summary = {"app": str(app), "local": local.health["instance_id"],
                   "registered": registered.health["instance_id"],
                   "covered": ["multi-directory source paths", "name conflicts", "type filter", "local and registered SFTP",
                               "permissions preview cancellation", "permissions write and readback",
                               "selection changes", "restricted registration", "remote editor save",
                               "external changes and dirty close protection", "no PTY"]}
        print(json.dumps(summary, indent=2))
        if evidence:
            (evidence / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()
    exercise(args.app, args.evidence)


if __name__ == "__main__":
    main()
