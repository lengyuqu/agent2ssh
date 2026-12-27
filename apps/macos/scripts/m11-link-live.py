#!/usr/bin/env python3
"""Exercise file-only attachments for local and registered services."""
import argparse
from pathlib import Path
import runpy
import stat
import subprocess

scripts = Path(__file__).resolve().parent
pair = runpy.run_path(str(scripts / "m5-remote-workflow.py"))["isolated_pair"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    args = parser.parse_args()
    with pair(args.app.resolve() / "Contents/Helpers") as (local, peer):
        for service in (local, peer):
            file = service.files / "browser.txt"
            file.write_text("M11 isolated file\n")
            file.chmod(0o600)
            wrapper = service.root / "fixture-shell"
            wrapper.write_text(wrapper.read_text().replace("echo PTY-", "touch shell-opened; echo PTY-"))
        subprocess.run(["swift", "test", "--package-path", scripts.parent, "--jobs", "3",
                        "--disable-automatic-resolution", "--filter", "BrowserLinkLiveTests"],
                       env=local.env | {"AGENT2SSH_M11_LINK_FIXTURE": str(local.root.parent)},
                       timeout=700, check=True)
        for service, mode in [(local, 0o644), (peer, 0o640)]:
            file = service.files / "browser.txt"
            assert stat.S_IMODE(file.stat().st_mode) == mode
            assert file.read_text() == "M11 isolated file\n"
            assert not (service.files / "shell-opened").exists()
        print("PASS local 0644 and registered 0640, content intact, no PTY")


if __name__ == "__main__":
    main()
