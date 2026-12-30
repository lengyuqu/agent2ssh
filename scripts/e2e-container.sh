#!/usr/bin/env bash
#
# K4 — real-SSH end-to-end test against a containerized OpenSSH server.
#
# Unlike the mock/embedded smokes (e1/e2/e2e-local), this exercises the real SSH
# transport against a real sshd: key-based auth, remote exec, an SFTP
# round-trip (upload → download → byte-compare), recursive directory transfer
# (J4: build a tree remotely + pull it back), resume (K6), mkdir/ls, and the
# exec runtime suite (src-tauri/tests/exec_fixture.rs: stderr drain, the timeout
# deadline, the timeout audit entry, and a health snapshot). It is the regression that closes the
# "runtime-unverified" gaps (native transfer paths, recursive transfer, exec
# deadline handling).
#
# Requires: a container runtime, a release build of the CLI (built here if
# missing), and a Rust toolchain to compile the exec runtime suite. Auth is
# key-based on purpose — no password means the encrypted credential-store path
# (K1) is never involved, so the test is deterministic across the separate CLI
# processes it spawns.
#
# ## Why the client key comes from `agent2ssh keys generate`
#
# Not from `ssh-keygen`. The key the app hands a user has to be a key the app can
# authenticate with, and asserting that with the app's own generator makes every
# step below — and the whole exec runtime suite — a regression test for it: the
# app's public-key encoding gets checked against a real sshd when the key is
# authorized through `PUBLIC_KEY`, and its private-key writer gets checked at
# the same time. The transport (`russh`) parses the OpenSSH container itself on
# every platform, so the format is no longer platform-dependent — but "we
# generate it, we can use it" is still a property worth holding.
#
# ## Which sshd image?
#
# `AGENT2SSH_E2E_IMAGE` defaults to the newest release of the fixture image —
# currently OpenSSH 10.3 — and that default is what should be exercised, because
# every platform this repository builds runs the same transport and therefore
# offers the same modern key-exchange set.
#
# The default *registry* follows the container runtime. Apple container rejects
# lscr.io's cross-registry token exchange (`authorization server ghcr.io is not
# in the same registrable domain as registry lscr.io`), so an Apple-container run
# pulls the same image from `ghcr.io/linuxserver/openssh-server`; Docker and
# wslc keep `lscr.io`. `AGENT2SSH_E2E_IMAGE` overrides both, registry included.
#
# The override exists for a server, not for a build. An old server that only
# offers MODP Diffie-Hellman cannot negotiate with this client at all, since the
# transport's defaults are modern by design (see `ssh_algo::safe_defaults`); the
# supported way to talk to such a host is `agent2ssh algo set` on that host
# profile, not a different client. To point the fixture at an OpenSSH 9.x server
# anyway (the repo follows the runtime as described above; `lscr.io` shown here,
# use `ghcr.io/linuxserver/openssh-server` on an Apple-container host):
#
#   AGENT2SSH_E2E_IMAGE=lscr.io/linuxserver/openssh-server:version-9.9_p2-r0 \
#     scripts/e2e-container.sh
#
# ## Which runtime?
#
# Not decided here. The script asks `agent2ssh containers runtime`, so the e2e
# harness and the app share one policy — see src-tauri/src/container_runtime.rs:
# explicit request, else AGENT2SSH_CONTAINER_RUNTIME, else the first installed
# runtime in Docker → wslc → Apple container order. Anything more would be a
# second copy of the selection rule, and the two copies would drift.
#
# The three runtimes accept the same verbs this script needs — `run -d --name
# -e -p <image>`, `logs`, and `rm -f` (wslc documents `rm`/`delete` as aliases of
# `remove`, Apple's reference titles its command "delete (rm)") — so only the
# binary path differs. Docker's `--format json` template and wslc's/Apple's JSON
# differ, but the *app* is what parses container output here, never this script.
#
# Usage: scripts/e2e-container.sh
#   AGENT2SSH_CONTAINER_RUNTIME=wslc scripts/e2e-container.sh   # pin a runtime
#   AGENT2SSH_E2E_IMAGE=<image> scripts/e2e-container.sh        # pin the sshd
#   AGENT2SSH_E2E_PORT=22123 scripts/e2e-container.sh           # choose a free host port
#
# The first run on a fresh runtime also pulls the sshd image, which can take a
# few minutes.
set -euo pipefail

# Git Bash rewrites any argument that looks like a POSIX path into a Windows
# path before a native binary sees it. That rewrite is what makes `--key
# "$WORK/..."` and `-i "$WORK/..."` work here — and it is also what turns the
# *remote* path `/config/payload.bin` into `C:/Program Files/Git/config/
# payload.bin`, a path that means something on this machine and nothing on the
# server. The two cannot be told apart by shape, so the container prefix is
# excluded explicitly instead of disabling the rewrite globally. Every remote
# path this script uses is under `/config`; nothing local is.
#
# On Linux and macOS the variable is simply an unused name.
export MSYS2_ARG_CONV_EXCL='/config'

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SSH_PORT="${AGENT2SSH_E2E_PORT:-22122}"
# `IMAGE` is resolved further down, once the container runtime is known: Apple
# container refuses lscr.io's cross-registry token exchange, so it is served the
# same image from ghcr.io instead. See "Which sshd image?" above.
WORK="$(mktemp -d)"
# A run must never remove a container created by someone else. The name is
# unique to this temporary directory. Cleanup uses the runtime-recorded ID;
# some runtimes (including Apple container) may use the name itself as the ID.
CONTAINER="agent2ssh-e2e-${WORK##*/}"
CID_FILE="$WORK/container.cid"
export AGENT2SSH_CONFIG_DIR="$WORK/config"
mkdir -p "$AGENT2SSH_CONFIG_DIR"

CLI="${AGENT2SSH_CLI:-$REPO_ROOT/src-tauri/target/release/agent2ssh}"

PASS=0
FAIL=0
SKIP=0
REQUIRED_PASS=0
# How many `ok` calls this script is expected to make. Bump it whenever a
# mandatory section is added — the assertion at the end exists to catch a whole
# section silently not running (a missing daemon, an unbuilt binary), which
# would otherwise leave every remaining check green and the script exiting 0.
EXPECTED_REQUIRED=12
note()  { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }
ok()    { PASS=$((PASS+1)); REQUIRED_PASS=$((REQUIRED_PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
ok_optional() { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()   { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
skip()  { SKIP=$((SKIP+1)); printf '  SKIP %s\n' "$*"; }

# The runtime is resolved in the precondition block below, before any container
# is created; cleanup must therefore tolerate an unset RT_BIN.
cleanup() {
  if [[ -n "${RT_BIN:-}" && -f "$CID_FILE" ]]; then
    local id
    id="$(cat "$CID_FILE")"
    id="${id%$'\r'}"
    if [[ "$id" =~ ^[[:alnum:]][[:alnum:]_.-]*$ ]]; then
      "$RT_BIN" rm -f "$id" >/dev/null 2>&1 || true
    fi
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

# ── Preconditions ─────────────────────────────────────────────────────────────
if [[ ! -x "$CLI" ]]; then
  echo "building release CLI…"
  (cd "$REPO_ROOT/src-tauri" && cargo build --release --no-default-features --bin agent2ssh)
fi

for tool in ssh; do
  # Optional: only the independent cross-check below uses it. Readiness is
  # polled through the app itself, so the script does not need an SSH client to
  # decide whether the fixture is up.
  command -v "$tool" >/dev/null || echo "note: $tool not found; the independent client check will be skipped"
done

note "Resolving container runtime"
if ! RT_BIN="$("$CLI" containers runtime --binary)"; then
  {
    echo "No container runtime is available to this host."
    echo "Install Docker, WSL containers (wslc) or Apple container — then re-run."
    echo "Pin a specific one with AGENT2SSH_CONTAINER_RUNTIME=<docker|wslc|apple>."
    # This block is reached with "unrecognized subcommand 'containers'" when
    # $CLI is an older release build: the check above only builds a *missing*
    # binary, so a stale one is used as-is.
    echo "If the error above says the subcommand is unrecognized, $CLI is stale — rebuild it:"
    echo "  (cd src-tauri && cargo build --release --no-default-features --bin agent2ssh)"
  } >&2
  exit 1
fi
# The runtime id is a bare lowercase word, so the pretty-printed JSON can be
# scraped with one sed; the binary path is asked for separately because it can
# contain backslashes on Windows, which would need unescaping here.
RT_ID="$("$CLI" containers runtime --json | sed -n 's/.*"runtime": "\([a-z]*\)".*/\1/p')"
echo "  runtime: ${RT_ID:-unknown} ($RT_BIN)"

# Apple container refuses lscr.io's cross-registry token exchange
# (`authorization server ghcr.io is not in the same registrable domain as
# registry lscr.io`), so the default repo follows the runtime and Apple gets the
# same image from ghcr.io. `scripts/e2e-ssh-matrix.sh` makes the identical
# choice; `AGENT2SSH_E2E_IMAGE` still overrides both.
if [[ "$RT_ID" == apple ]]; then
  E2E_REPO="ghcr.io/linuxserver/openssh-server"
else
  E2E_REPO="lscr.io/linuxserver/openssh-server"
fi
IMAGE="${AGENT2SSH_E2E_IMAGE:-$E2E_REPO:latest}"

# ── Generate the client keypair with the app ──────────────────────────────────
# The type is whatever `keys algorithm` reports for this build (a property of
# the transport), so the harness and the product cannot disagree about it.
note "Generating the client key with agent2ssh + starting the sshd container"
KEY_TYPE="$("$CLI" keys algorithm --name)"
KEY_DIR="$AGENT2SSH_CONFIG_DIR/keys"
KEY_PATH="$KEY_DIR/e2e-client"
"$CLI" keys generate e2e-client >/dev/null
[[ -f "$KEY_PATH" && -f "$KEY_PATH.pub" ]] || { echo "keys generate reported success but wrote no pair"; exit 1; }
PUBKEY="$(cat "$KEY_PATH.pub")"
echo "  key:      $KEY_TYPE (${KEY_PATH#"$WORK"/})"
# The app already restricts the private key to its owner. Repeat it for the
# benefit of any client that checks permissions itself.
chmod 600 "$KEY_PATH"

# ── Start the OpenSSH container with our pubkey ───────────────────────────────
if "$RT_BIN" run -d --name "$CONTAINER" --cidfile "$CID_FILE" \
  -e PUID=1000 -e PGID=1000 \
  -e USER_NAME=tester \
  -e PUBLIC_KEY="$PUBKEY" \
  -e SUDO_ACCESS=false \
  -e PASSWORD_ACCESS=false \
  -p "$SSH_PORT:2222" \
  "$IMAGE" >/dev/null; then
  id="$(cat "$CID_FILE" 2>/dev/null || true)"
  id="${id%$'\r'}"
  if ! [[ "$id" =~ ^[[:alnum:]][[:alnum:]_.-]*$ ]]; then
    echo "Runtime did not record a usable fixture ID; inspect $CONTAINER manually." >&2
    exit 1
  fi
  echo "  fixture:  $CONTAINER ($id)"
else
  echo "Could not start fixture $CONTAINER; cleanup is limited to its recorded ID." >&2
  exit 1
fi

# ── Register the host, then poll readiness through the app ────────────────────
# The app is the client under test, so it is also the thing that decides whether
# the fixture is up. A system SSH client would add a second code path that could
# pass while the app's own cannot — and on Windows it would fail on temp-dir key
# ACLs before it ever reached the server.
note "Registering host profile and waiting for sshd"
"$CLI" host add e2e --host 127.0.0.1 --user tester --port "$SSH_PORT" --key "$KEY_PATH"
# `grep -q` closes the pipe the moment it matches, and the CLI writes its output
# with `println!`, which panics on EPIPE — a 420-call surface this script is not
# the place to audit. Reading the whole stream keeps the check about the CLI's
# answer instead of about who is reading it.
"$CLI" host list --json | grep '"name": *"e2e"' > /dev/null && ok "host registered" || bad "host registered"

READY=0
for _ in $(seq 1 30); do
  if "$CLI" exec e2e 'true' >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 2
done
if [[ "$READY" != 1 ]]; then
  echo "sshd never became reachable through the app"
  "$RT_BIN" logs "$CONTAINER" | tail -40
  echo "  hint: an old server that only offers MODP Diffie-Hellman shares no"
  echo "        key-exchange algorithm with this client, whose defaults are modern"
  echo "        by design. That is the server's limitation, not the client's: allow"
  echo "        the legacy algorithm on the host profile with 'agent2ssh algo set'."
  echo "        To confirm it is the image rather than the client:"
  echo "        AGENT2SSH_E2E_IMAGE=$E2E_REPO:version-9.9_p2-r0"
  exit 1
fi
ok "sshd reachable with the app-generated key"

# Independent cross-check: a stock OpenSSH client must accept the same private
# key and have it authorized by the same public key. This is what catches a
# malformed public-key line, which the app alone could paper over.
if command -v ssh >/dev/null 2>&1; then
  SSH_CONFIG_NULL=/dev/null
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) SSH_CONFIG_NULL=NUL ;; esac
  if ssh -F "$SSH_CONFIG_NULL" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
       -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none -i "$KEY_PATH" -p "$SSH_PORT" tester@127.0.0.1 true 2>/dev/null; then
    ok_optional "system ssh accepts the app-generated key (independent check)"
  else
    case "$(uname -s)" in
      MINGW*|MSYS*|CYGWIN*)
        # Known Windows trap: ssh.exe refuses a private key whose ACLs look
        # world-readable, which is what a temp directory gives it. The app and
        # the readiness check above already proved the key works.
        skip "system ssh cross-check (Windows temporary key ACL may be rejected)"
        ;;
      *)
        bad "system ssh accepts the app-generated key (independent check)"
        ;;
    esac
  fi
else
  skip "system ssh cross-check (ssh client unavailable)"
fi

# ── 1. Remote exec ────────────────────────────────────────────────────────────
note "exec round-trip"
OUT="$("$CLI" exec e2e 'echo agent2ssh-e2e-$((40+2))' --json)"
echo "$OUT" | grep -q 'agent2ssh-e2e-42' && ok "exec stdout matched" || { bad "exec stdout"; echo "$OUT"; }

# ── 2. SFTP upload → download → byte-compare ──────────────────────────────────
note "SFTP round-trip"
head -c 1048576 /dev/urandom > "$WORK/payload.bin"   # 1 MiB
"$CLI" sftp put e2e "$WORK/payload.bin" /config/payload.bin
"$CLI" sftp get e2e /config/payload.bin "$WORK/payload.out"
if cmp -s "$WORK/payload.bin" "$WORK/payload.out"; then ok "1 MiB round-trip byte-identical"; else bad "round-trip mismatch"; fi

# ── 3. SFTP mkdir + ls ────────────────────────────────────────────────────────
note "SFTP mkdir + ls"
"$CLI" sftp mkdir e2e /config/sub/dir
"$CLI" sftp put e2e "$WORK/payload.out" /config/sub/dir/copy.bin
"$CLI" sftp ls e2e /config/sub/dir --json | grep 'copy.bin' > /dev/null && ok "ls shows uploaded file" || bad "ls missing file"

# ── 4. Recursive transfer (J4): build a remote tree, pull each file back ───────
note "Recursive directory transfer (J4)"
for i in 1 2 3; do
  "$CLI" sftp mkdir e2e "/config/tree/d$i"
  echo "file-$i" > "$WORK/f$i"
  "$CLI" sftp put e2e "$WORK/f$i" "/config/tree/d$i/f$i.txt"
done
RECOK=1
for i in 1 2 3; do
  "$CLI" sftp get e2e "/config/tree/d$i/f$i.txt" "$WORK/got$i.txt"
  grep -q "file-$i" "$WORK/got$i.txt" || RECOK=0
done
[[ "$RECOK" == 1 ]] && ok "recursive tree round-trip" || bad "recursive tree round-trip"

# ── 5. Resume (K6): truncate a partial download then resume it ────────────────
note "Resume interrupted download (K6)"
head -c 524288 "$WORK/payload.bin" > "$WORK/partial.out"   # first 512 KiB only
"$CLI" sftp get e2e /config/payload.bin "$WORK/partial.out" --resume
if cmp -s "$WORK/payload.bin" "$WORK/partial.out"; then ok "resume completed file"; else bad "resume mismatch"; fi

# ── 6. Exec runtime: stderr drain + timeout deadline + health collection ──────
# src-tauri/tests/exec_fixture.rs drives the embedded transport directly, so it
# catches channel-level regressions the CLI-level checks above cannot: a stderr
# flood that deadlocks the shared channel window, a timeout that must return at
# its deadline, and a health snapshot over the same shared capture path. It
# reuses the app-generated key and the container already running here, so every
# one of its tests also proves that key authenticates.
note "Exec runtime regression suite (stderr drain, timeout deadline, health)"
if ( cd "$REPO_ROOT/src-tauri" && \
     AGENT2SSH_TEST_REQUIRE_SSH=1 \
     AGENT2SSH_TEST_SSH_PORT="$SSH_PORT" \
     AGENT2SSH_TEST_SSH_HOST=127.0.0.1 \
     AGENT2SSH_TEST_SSH_USER=tester \
     AGENT2SSH_TEST_SSH_KEY="$KEY_PATH" \
     cargo test --no-default-features --test exec_fixture -- --test-threads=1 ); then
  ok "exec runtime suite (drain + timeout + timeout audit + health)"
else
  bad "exec runtime suite (drain + timeout + timeout audit + health)"
fi

# src-tauri/tests/exec_retained.rs: an exec on a host kept open with `ssh_connect`
# opens a channel on that connection instead of dialling a new one. It counts
# connections through a proxy in front of this sshd, so "no new connection" is a
# number, and it severs and silences connections to prove a dead retained one
# falls back instead of failing the exec. It also pins what must not happen — a
# timeout aborting a connection other commands are using.
note "Retained-connection exec suite (reuse, concurrency, timeout isolation, dead-peer fallback)"
if ( cd "$REPO_ROOT/src-tauri" && \
     AGENT2SSH_TEST_REQUIRE_SSH=1 \
     AGENT2SSH_TEST_SSH_PORT="$SSH_PORT" \
     AGENT2SSH_TEST_SSH_HOST=127.0.0.1 \
     AGENT2SSH_TEST_SSH_USER=tester \
     AGENT2SSH_TEST_SSH_KEY="$KEY_PATH" \
     cargo test --no-default-features --test exec_retained -- --test-threads=1 ); then
  ok "retained-connection exec suite"
else
  bad "retained-connection exec suite"
fi

# Reuse the same real SSH server for the login-order regression and the
# dedicated terminal, SFTP and reconnect paths.
note "SSH login order and shared transport regression suite"
if [[ "$(uname -s)" =~ ^(MINGW|MSYS|CYGWIN) ]]; then
  # The fixture's default-key and agent isolation uses a Unix home and socket.
  EXPECTED_REQUIRED=$((EXPECTED_REQUIRED-1))
  skip "SSH login order fixture requires Unix"
elif ( cd "$REPO_ROOT/src-tauri" && \
     AGENT2SSH_TEST_REQUIRE_SSH=1 \
     AGENT2SSH_TEST_SSH_PORT="$SSH_PORT" \
     AGENT2SSH_TEST_SSH_USER=tester \
     AGENT2SSH_TEST_SSH_KEY="$KEY_PATH" \
     cargo test --no-default-features --test auth02_login -- --test-threads=1 ); then
  ok "SSH login order and shared transport regression suite"
else
  bad "SSH login order and shared transport regression suite"
fi

# src-tauri/tests/mcp_exec_via_daemon.rs drives the real MCP server against the
# real daemon and this sshd: an approval policy raises a card a person answers,
# a rejection and a paused gate come back as coded errors, ssh_connect and
# ssh_exec meet in the daemon (reuse, counted through a proxy), and a daemon that
# drops the request after receiving it is never answered by running the command
# a second time in the MCP process.
note "MCP exec through the daemon (approval cards, gate, retained connections, no double run)"
if ( cd "$REPO_ROOT/src-tauri" && \
     AGENT2SSH_TEST_REQUIRE_SSH=1 \
     AGENT2SSH_TEST_SSH_PORT="$SSH_PORT" \
     AGENT2SSH_TEST_SSH_HOST=127.0.0.1 \
     AGENT2SSH_TEST_SSH_USER=tester \
     AGENT2SSH_TEST_SSH_KEY="$KEY_PATH" \
     cargo test --no-default-features --features daemon --test mcp_exec_via_daemon -- --test-threads=1 ); then
  ok "MCP exec through the daemon"
else
  bad "MCP exec through the daemon"
fi

# src-tauri/tests/sftp_bound_route_e2e.rs exercises the real daemon's route-bound
# /sftp/read and /sftp/write against two throwaway loopback sshd instances: page
# sha256 vs full bytes, mode preservation, CAS conflict, no-recreate on delete,
# and an alias re-pointed during approval returning 409 route_changed with zero
# writes on either server.
note "Route-bound SFTP content (CAS, mode preserve, approval-time route switch)"
if ( cd "$REPO_ROOT/src-tauri" && \
     AGENT2SSH_TEST_REQUIRE_SSH=1 \
     AGENT2SSH_TEST_SSH_PORT="$SSH_PORT" \
     AGENT2SSH_TEST_SSH_HOST=127.0.0.1 \
     AGENT2SSH_TEST_SSH_USER=tester \
     AGENT2SSH_TEST_SSH_KEY="$KEY_PATH" \
     cargo test --no-default-features --features daemon --test sftp_bound_route_e2e -- --test-threads=1 ); then
  ok "Route-bound SFTP content"
else
  bad "Route-bound SFTP content"
fi

# src-tauri/tests/cli_exec_ssh.rs pins `agent2ssh exec` as a script or a harness
# drives it: the remote command's exit status, `--json` exiting 0 with the status
# in the result, Agent2SSH's own failures exiting 1 with `{"ok": false, ...}` on
# stdout under --json, and --stdin-file / --max-output-bytes.
note "CLI exec contract (exit status, --json failures, --stdin-file, --max-output-bytes)"
if ( cd "$REPO_ROOT/src-tauri" && \
     AGENT2SSH_TEST_REQUIRE_SSH=1 \
     AGENT2SSH_TEST_SSH_PORT="$SSH_PORT" \
     AGENT2SSH_TEST_SSH_HOST=127.0.0.1 \
     AGENT2SSH_TEST_SSH_USER=tester \
     AGENT2SSH_TEST_SSH_KEY="$KEY_PATH" \
     cargo test --no-default-features --test cli_exec_ssh ); then
  ok "CLI exec contract"
else
  bad "CLI exec contract"
fi

# The peer deliberately stops reading while a real SSH command streams output.
# This regression uses Unix SO_RCVBUF; Windows coverage remains separate.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) skip "WebSocket backpressure test requires Unix sockets" ;;
  *)
    note "Daemon shutdown under WebSocket backpressure"
    if ( cd "$REPO_ROOT/src-tauri" && \
         AGENT2SSH_TEST_REQUIRE_SSH=1 \
         AGENT2SSH_TEST_SSH_PORT="$SSH_PORT" \
         AGENT2SSH_TEST_SSH_HOST=127.0.0.1 \
         AGENT2SSH_TEST_SSH_USER=tester \
         AGENT2SSH_TEST_SSH_KEY="$KEY_PATH" \
         cargo test --no-default-features --features daemon --test daemon_stop_e2e stop_exits_when_exec_websocket_peer_stops_reading -- --exact ); then
      ok_optional "daemon closes a backpressured WebSocket"
    else
      bad "daemon closes a backpressured WebSocket"
    fi
    ;;
esac

note "Daemon shutdown with an active SSH request"
if ( cd "$REPO_ROOT/src-tauri" && \
     AGENT2SSH_TEST_REQUIRE_SSH=1 \
     AGENT2SSH_TEST_SSH_PORT="$SSH_PORT" \
     AGENT2SSH_TEST_SSH_HOST=127.0.0.1 \
     AGENT2SSH_TEST_SSH_USER=tester \
     AGENT2SSH_TEST_SSH_KEY="$KEY_PATH" \
     cargo test --no-default-features --features daemon --test daemon_stop_e2e shutdown_interrupts_an_active_ssh_request -- --exact ); then
  ok_optional "daemon interrupts active SSH request"
else
  bad "daemon interrupts active SSH request"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
# The independent system-ssh cross-check cannot substitute for a required check.
if [[ "$REQUIRED_PASS" != "$EXPECTED_REQUIRED" ]]; then
  bad "expected $EXPECTED_REQUIRED mandatory checks to pass, got $REQUIRED_PASS"
fi
note "Summary"
printf '  runtime: %s (%s)\n' "${RT_ID:-unknown}" "$RT_BIN"
printf '  image:   %s\n' "$IMAGE"
printf '  key:     %s (generated by agent2ssh)\n' "$KEY_TYPE"
printf '  %d passed (%d mandatory), %d failed, %d skipped\n' "$PASS" "$REQUIRED_PASS" "$FAIL" "$SKIP"
[[ "$FAIL" == 0 ]]
