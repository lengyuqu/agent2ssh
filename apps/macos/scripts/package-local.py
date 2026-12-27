#!/usr/bin/env python3
"""Package a built local arm64 app or its existing release ZIP."""

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile


APP_NAME = "Agent2SSH Native.app"
ZIP_NAME = "Agent2SSH-Native-arm64.zip"
DMG_NAME = "Agent2SSH-Native-arm64.dmg"
BINARIES = (
    "Contents/MacOS/Agent2SSHNative",
    "Contents/Helpers/agent2ssh",
    "Contents/Helpers/agent2ssh-daemon",
    "Contents/Helpers/agent2ssh-mcp",
    "Contents/Helpers/NativeInstaller",
)


def run(*command):
    return subprocess.run(command, check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True).stdout.strip()


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(block)
    return sha.hexdigest()


def verify_app(app, revision):
    if not app.is_dir() or app.is_symlink():
        raise ValueError(f"Missing application bundle: {app}")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if (info.get("CFBundleIdentifier") != "org.agent2ssh.native-poc"
            or info.get("CFBundleExecutable") != "Agent2SSHNative"
            or info.get("CFBundlePackageType") != "APPL"):
        raise ValueError("The candidate is not the Agent2SSH Native application.")
    if info.get("Agent2SSHSourceRevision") != revision:
        raise ValueError(f"Expected source revision {revision}, found {info.get('Agent2SSHSourceRevision')!r}.")
    if info.get("Agent2SSHSourceDirty") is not False:
        raise ValueError("A verifiable package requires a candidate built from clean sources.")
    if info.get("NativeUpdateFeed") != "" or info.get("NativeUpdatePublicKey") != "":
        raise ValueError("The candidate must have empty native update configuration.")

    version = info.get("CFBundleShortVersionString", "")
    build = info.get("CFBundleVersion", "")
    minimum = info.get("LSMinimumSystemVersion", "")
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("The candidate has no valid native version.")
    if not isinstance(build, str) or not re.fullmatch(r"[1-9][0-9]{0,18}", build) or int(build) > 2**63 - 1:
        raise ValueError("The candidate has no valid native build number.")
    if not isinstance(minimum, str) or not re.fullmatch(r"[0-9]+\.[0-9]+", minimum):
        raise ValueError("The candidate has no valid macOS deployment target.")

    binaries = {}
    for relative in BINARIES:
        binary = app / relative
        if run("/usr/bin/lipo", "-archs", binary) != "arm64":
            raise ValueError(f"Expected arm64 binary: {relative}")
        binaries[relative] = digest(binary)
    return {
        "version": version, "build": int(build), "revision": revision,
        "architecture": "arm64", "minimum_macos": minimum, "binary_sha256": binaries,
    }


def unpack_app(archive, destination):
    # ditto preserves the resource forks and mode bits of our existing ZIPs.
    with zipfile.ZipFile(archive) as package:
        for member in package.infolist():
            parts = PurePosixPath(member.filename).parts
            if (not parts or parts[0] not in (APP_NAME, "__MACOSX") or ".." in parts):
                raise ValueError(f"Unexpected ZIP member: {member.filename!r}")
    run("/usr/bin/ditto", "-x", "-k", archive, destination)
    return destination / APP_NAME


def verify_copy(original, copied, revision, expected):
    if verify_app(copied, revision) != expected:
        raise ValueError(f"The copied application metadata or binary hashes differ: {copied}")
    run("/usr/bin/diff", "-qr", original, copied)


def package(args):
    output = args.output.parent.resolve(strict=True) / args.output.name
    if output.exists() or output.is_symlink():
        raise ValueError(f"Use a new output directory: {output}")

    with tempfile.TemporaryDirectory(prefix=".agent2ssh-local-", dir=output.parent) as name:
        scratch = Path(name)
        result = scratch / "artifacts"
        result.mkdir()
        archive = result / ZIP_NAME
        if args.app is not None:
            original = args.app.resolve(strict=True)
            expected = verify_app(original, args.revision)
            source = scratch / "source" / APP_NAME
            run("/usr/bin/ditto", original, source)
            run("/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", source, archive)
        else:
            shutil.copyfile(args.zip, archive)

        zip_sha = digest(archive)
        if args.sha256 is not None and args.sha256.lower() != zip_sha:
            raise ValueError(f"The candidate ZIP SHA-256 differs: {zip_sha}")

        unpacked = unpack_app(archive, scratch / "unpacked")
        if args.app is None:
            expected = verify_app(unpacked, args.revision)
        else:
            verify_copy(original, unpacked, args.revision, expected)

        disk_image = result / DMG_NAME
        run("/usr/bin/hdiutil", "create", "-quiet", "-fs", "HFS+", "-format", "UDZO",
            "-volname", "Agent2SSH Native", "-srcfolder", unpacked.parent, disk_image)
        run("/usr/bin/hdiutil", "verify", "-quiet", disk_image)
        mount = scratch / "mounted"
        mount.mkdir()
        run("/usr/bin/hdiutil", "attach", "-quiet", "-readonly", "-nobrowse",
            "-noautoopen", "-mountpoint", mount, disk_image)
        try:
            copied = scratch / "copied" / APP_NAME
            run("/usr/bin/ditto", mount / APP_NAME, copied)
            verify_copy(unpacked, copied, args.revision, expected)
        finally:
            try:
                run("/usr/bin/hdiutil", "detach", "-quiet", mount)
            except subprocess.CalledProcessError:
                run("/usr/bin/hdiutil", "detach", "-quiet", "-force", mount)

        info = result / "build-info.json"
        info.write_text(json.dumps(expected, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        (result / "SHA256SUMS").write_text(
            f"{zip_sha}  {ZIP_NAME}\n{digest(disk_image)}  {DMG_NAME}\n{digest(info)}  {info.name}\n",
            encoding="utf-8",
        )
        result.rename(output)
    print(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--app", type=Path, help="built local Agent2SSH Native app")
    source.add_argument("--zip", type=Path, help="existing ZIP to copy without rebuilding or rewriting")
    parser.add_argument("--sha256", help="expected SHA-256 of the input ZIP")
    parser.add_argument("--revision", required=True, help="expected full Git source revision")
    parser.add_argument("--output", type=Path, required=True, help="new directory for verified artifacts")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.revision):
        parser.error("--revision requires the full lowercase Git SHA")
    if args.sha256 is not None and (args.zip is None or not re.fullmatch(r"[0-9a-fA-F]{64}", args.sha256)):
        parser.error("--sha256 requires a 64-digit hex digest and --zip")
    try:
        package(args)
    except subprocess.CalledProcessError as exc:
        print(exc.stderr.strip() or exc.stdout.strip() or str(exc), file=sys.stderr)
        return 1
    except (OSError, ValueError, plistlib.InvalidFileException, zipfile.BadZipFile) as exc:
        print(exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
