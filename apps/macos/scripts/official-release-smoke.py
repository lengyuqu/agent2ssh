#!/usr/bin/env python3
"""Offline ZIP, manifest, signing-class and rollback smoke using a copied ad hoc app."""

import argparse
import importlib.util
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile


SCRIPT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("native_update_fixture", SCRIPT / "native-update-fixture.py")
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


def run(*args, failure=False):
    result = subprocess.run(args, capture_output=True, text=True)
    if (result.returncode != 0) != failure:
        raise RuntimeError(result.stderr or result.stdout)
    return result.stdout


def metadata(app):
    return plistlib.loads((app / "Contents/Info.plist").read_bytes())


def run_offline(app, tool, root):
    for name in ("home", "profile", "temp"):
        (root / name).mkdir(mode=0o700)
    os.environ.update(HOME=str(root / "home"), CFFIXED_USER_HOME=str(root / "home"),
                      AGENT2SSH_CONFIG_DIR=str(root / "profile"), TMPDIR=str(root / "temp"))
    source = root / "source"
    source.mkdir()
    key = root / "secret"
    # The fixture will never start its server or launch an app. Its URL is signed
    # inside the test copy and uses a loopback port only.
    fixture.prepare(app, tool, source, 38427, key)
    old = source / "N1" / fixture.NAME
    new = source / "N2" / fixture.NAME
    for build in (1, 2):
        archive = source / f"Agent2SSH-Native-arm64-{build}.zip"
        manifest = source / f"build-{build}.json"
        run(tool, "verify", archive, manifest)
    archive = source / "Agent2SSH-Native-arm64-2.zip"
    run(tool, "verify", archive, source / "build-1.json", failure=True)
    corrupt = root / archive.name
    shutil.copyfile(archive, corrupt)
    with corrupt.open("ab") as stream:
        stream.write(b"mismatched-complete-archive")
    run(tool, "verify", corrupt, source / "build-2.json", failure=True)

    # Tests only: a valid URL shape without network I/O, unique ephemeral user
    # signing key, and a copied app that still has only an ad hoc signature.
    candidate = root / fixture.NAME
    shutil.copytree(new, candidate, symlinks=True)
    provisional = metadata(candidate)
    provisional.update(CFBundleIdentifier="org.agent2ssh.native-poc",
                       NativeUpdateFeed="https://developer.apple.com/fixture/native-update.json")
    (candidate / "Contents/Info.plist").write_bytes(plistlib.dumps(provisional))
    run("/usr/bin/codesign", "--force", "--sign", "-", candidate)
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", candidate)
    run(tool, "validate-signed", candidate, "TESTTEAM01", failure=True)
    run(tool, "validate", candidate, failure=True)
    provisional_archive = root / "ad-hoc" / archive.name
    provisional_archive.parent.mkdir()
    run("/usr/bin/ditto", "-c", "-k", "--keepParent", candidate, provisional_archive)
    denied = provisional_archive.parent / "native-update.json"
    run(tool, "sign", provisional_archive, key, key.parent / "notes", denied, failure=True)
    if denied.exists():
        raise RuntimeError("The ad hoc package produced an official manifest.")

    installed = root / "installed" / fixture.NAME
    backup = root / "backup" / fixture.NAME
    shutil.copytree(new, installed, symlinks=True)
    shutil.copytree(old, backup, symlinks=True)
    run(tool, "restore", installed, backup)
    if metadata(installed)["CFBundleVersion"] != "1" or metadata(backup)["CFBundleVersion"] != "2":
        raise RuntimeError("The rollback did not exchange the complete app bundles.")
    run(tool, "validate", installed)
    run(tool, "validate", backup)

    other = root / "unrelated-key"
    wrong_key = run(tool, "key", other).strip()
    run(tool, "match-key", key, provisional["NativeUpdatePublicKey"])
    run(tool, "match-key", key, wrong_key, failure=True)
    print("PASS loopback fixture ZIPs, mismatched manifest, altered ZIP, ad hoc production refusal, "
          "private-key match and complete rollback without launching an app.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--tool", required=True, type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="a2s-m406-offline-", dir="/private/tmp") as temp:
        run_offline(args.app.resolve(), args.tool.resolve(), Path(temp))


if __name__ == "__main__":
    main()
