#!/usr/bin/env python3
"""Run AUTH-12D's checks without merging or modifying any review branch."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
BASE = "157977afce2bc945b09a6927d421b62f28e90efe"
AGENT = "ea8bc768e3ad32cc52e9a46b9a53d59ad05e8950"
SHARED = "715e7f99d6d33db186d3fd749f4a36210fe813b7"
TERMINAL = "362ff1f3ef2f8db58326270d63acf1de518031bb"
SUITES = ("agent", "shared", "terminal", "terminal-probe", "clients", "ordinary-ssh")


def git_output(*args):
    return subprocess.check_output(["git", "-C", REPO, *args])


def snapshot(target, heads):
    with subprocess.Popen(["git", "-C", REPO, "archive", BASE], stdout=subprocess.PIPE) as archive:
        subprocess.run(["tar", "-xf", "-", "-C", target], stdin=archive.stdout, check=True)
        if archive.wait():
            raise RuntimeError("git archive failed")
    for head in heads:
        sha = git_output("rev-parse", "--verify", f"{head}^{{commit}}").decode().strip()
        subprocess.run(["git", "-C", REPO, "merge-base", "--is-ancestor", BASE, sha], check=True)
        patch = git_output("diff", "--binary", BASE, sha)
        subprocess.run(["git", "-C", target, "apply", "--check"], input=patch, check=True)
        subprocess.run(["git", "-C", target, "apply"], input=patch, check=True)
        print(f"Applied {sha}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suites", nargs="+", choices=SUITES + ("all",))
    parser.add_argument("--agent", default=AGENT)
    parser.add_argument("--shared", default=SHARED)
    parser.add_argument("--terminal", default=TERMINAL)
    parser.add_argument("--target-dir", type=Path, default=REPO / "src-tauri/target",
                        help="Cargo target directory owned by the D worktree")
    parser.add_argument("--ssh-image", default="a2s-sshd:local",
                        help="local Alpine image with OpenSSH, for ordinary-ssh")
    args = parser.parse_args()
    suites = SUITES if "all" in args.suites else args.suites
    env = {key: value for key, value in os.environ.items()
           if not key.startswith("AGENT2SSH_") and key != "SSH_AUTH_SOCK"}
    target = args.target_dir.resolve()
    with tempfile.TemporaryDirectory(prefix="auth12d-review-") as scratch:
        work = Path(scratch)
        source = work / "source"
        source.mkdir()
        print(f"Base {BASE}", flush=True)
        snapshot(source, (args.agent, args.shared, args.terminal))
        # Code paths that check macOS credential tooling see a failed lookup
        # in this disposable config. They cannot probe the real Keychain.
        shim = work / "no-keychain"
        shim.mkdir()
        security = shim / "security"
        security.write_text("#!/bin/sh\nexit 1\n")
        security.chmod(0o700)
        config = work / "config"
        config.mkdir()
        env.update(
            CARGO_TARGET_DIR=str(target),
            CARGO_TERM_COLOR="never",
            AGENT2SSH_CONFIG_DIR=str(config),
            PATH=f"{shim}{os.pathsep}{env['PATH']}",
        )

        def cargo(operation, *arguments):
            subprocess.run([
                "cargo", operation, "--locked", "--manifest-path", "src-tauri/Cargo.toml",
                "--no-default-features", *arguments,
            ], cwd=source, env=env, check=True)

        if {"agent", "ordinary-ssh"}.intersection(suites):
            cargo("build", "--bin", "agent2ssh", "--bin", "agent2ssh-mcp")
            cli = target / "debug/agent2ssh"
            env.update(
                AGENT2SSH_AUTH12A_CLI_BIN=str(cli),
                AGENT2SSH_AUTH12A_MCP_BIN=str(target / "debug/agent2ssh-mcp"),
            )
        daemon = ("--features", "daemon", "--bin", "agent2ssh-daemon")
        if "agent" in suites:
            cargo("test", *daemon, "exec_tasks::managed::coordinator::tests::", "--", "--nocapture")
        if "shared" in suites:
            cargo("test", "--lib", "prompt_waiter::privilege::credential_use::tests::")
        if "terminal" in suites:
            cargo("test", *daemon, "terminal_input::", "--", "--nocapture")
        if "terminal-probe" in suites:
            # Register an independent child test in the scratch copy only.
            module = source / "src-tauri/src/bin/agent2ssh_daemon"
            probe = (HERE / "terminal_receipt_probe.rs").read_text()
            if "struct ClockSample" in (module / "terminal_credential.rs").read_text():
                # The patched Gate reads the same boot clock again at delivery.
                # Keep the original probe runnable against the first C SHA.
                probe = probe.replace("Instant::now()", "sample(OPENED_MS)")
                probe = probe.replace("let clock = || now;", "let clock = || || Some(now);")
            (module / "terminal_receipt_probe.rs").write_text(probe)
            with (module / "terminal_credential_tests.rs").open("a") as file:
                file.write('\n#[path = "terminal_receipt_probe.rs"]\nmod auth12d_probe;\n')
            cargo("test", *daemon, "auth12d_conflicting_terminal_ack_does_not_enable_resend",
                  "--", "--nocapture")
        if "clients" in suites:
            cargo("test", "--features", "daemon", "--test", "privileged_task_clients",
                  "--test", "auth06_managed_authorization")
        if "ordinary-ssh" in suites:
            subprocess.run(["python3", HERE / "ordinary_ssh.py", cli, "--image", args.ssh_image],
                           env=env, check=True)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        raise SystemExit(error.returncode) from None
