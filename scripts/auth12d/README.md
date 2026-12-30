# AUTH-12D independent checks

Run from the AUTH-12D worktree with Python 3, Git, Rust and the three review commits available locally.

```sh
python3 scripts/auth12d/review_snapshot.py agent shared clients
python3 scripts/auth12d/review_snapshot.py terminal terminal-probe
python3 scripts/auth12d/review_snapshot.py ordinary-ssh
```

The runner extracts the pinned AUTH-01–11 baseline into a temporary directory and applies the three pinned diffs. It uses this worktree’s Cargo target directory by default. Use `--target-dir` to select a dedicated build cache. The Agent and terminal Rust checks operate against simulated receivers. The Agent checks also launch actual CLI and MCP processes against test-only loopback routes. The independent terminal probe exercises a contradictory receipt, confirms only one write per gesture and rejects both replay and manual continuation.

The initial AUTH-12C revision should fail the independent probe with `[Unknown, NotSent(RejectedByReceiver), Sent]`. The current revision should result in `[Unknown, Unknown, Unknown]`.

```sh
python3 scripts/auth12d/review_snapshot.py terminal-probe \
  --terminal a9acbe28f5ec10384634db86dc4421be1085dcb2
```

The SSH checks need Docker and OpenSSH client tools. The runner uses the local `a2s-sshd:local` Alpine image with OpenSSH already installed. Pass `--ssh-image` to select an equivalent local image. It overrides the image’s entrypoint and SSH configuration, publishes only a dynamically assigned loopback port, allows two temporary unprivileged users by public key and disables password, keyboard-interactive and root login. The temporary private key stays on the client. The stock OpenSSH client verifies the fixture’s host key and Agent2SSH imports it into a disposable profile. The harness runs ordinary SSH and SFTP and emits JSON lines with counts and versions. It removes the container, profile and key when finished. It can also be run against an already built candidate.

```sh
python3 scripts/auth12d/ordinary_ssh.py src-tauri/target/debug/agent2ssh
```

AUTH-13 owns the production connection between the orchestrator, credential service and native terminal receiver. Actual sudo/su, protected terminal writes, native recording and live GUI acceptance require the assembled candidate and corresponding AUTH-14–17 fixtures.
