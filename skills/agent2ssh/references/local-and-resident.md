# Local execution and resident sessions

Part of the agent2ssh skill. `SKILL.md` has the overview and the rules that always
apply; this file is the detail for one area.

## Local Execution

Not every command belongs on a remote host. `local_exec` runs one command on
the machine the daemon itself runs on, in a named terminal environment, and
returns the same bounded-capture shape as an SSH exec (`stdout`, `stderr`,
`exit_code`, `truncated`, `dropped_bytes`):

```bash
agent2ssh local exec --host local            "uname -a" --json
agent2ssh local exec --host local:pwsh       "Get-Process | Select -First 5" --json
agent2ssh local exec --host local:vs         "where.exe cl" --json
agent2ssh local exec --host local:wsl:Ubuntu "cd /tmp && pwd" --json
agent2ssh local exec --host local:docker:abc123 "cat /etc/os-release" --json
# MCP: local_exec  host: "local:gitbash"  command: "..."
```

The environment rides in `host` — `local`, `local:<environment>` for a shell
of this machine's OS (Windows: `pwsh`, `cmd`, `gitbash`, `vs`,
`wsl[:<distribution>]`; macOS: `zsh`, `bash`, `sh`, `pwsh`; Linux: `bash`,
`sh`, `dash`, `zsh`, `pwsh`), a user-defined `local:<id>` from
`~/.agent2ssh/environments.toml`, or `local:<runtime>:<container-id>` for
capture exec inside a container. Because it is still a host id, scope,
approval host patterns and the audit log can each name it without learning a
new concept. The examples above that name `pwsh`, `vs` or `wsl` are Windows
shells.

### Running in a project directory

Pass the confirmed project directory in `cwd` to `local_exec` or
`resident_session_open`. An MCP server can start in a different directory
from the editor. The directory must exist on the daemon machine. On the
local CLI, `--cwd .` resolves the caller's current directory before dispatch.

```bash
agent2ssh local exec --host local:pwsh --cwd . "git status --short" --json
agent2ssh resident open --host local:wsl:Ubuntu --wsl-cwd /home/dev/project --json
```

Use either a host path in `cwd` or a distribution path in `wsl_cwd`.
An explicit directory overrides the environment's starting directory.
Profiles and preludes can still change it. Subsequent commands in a resident
session keep any directory changes. Containers do not accept these fields.
If the daemon lacks the required capability, keep the directory constraint
and upgrade the daemon before sending the command.

For a named WSL directory, a failure to enter the directory inside the
distribution stops the launcher before the user command runs. Check the
diagnostic on stderr together with the launcher exit code (125). An
application can return 125 independently.

### Choosing a shell executable

Use the admin tool `local_environment_inspect` with `host` and optional
`probe_version: true`, or run
`agent2ssh local-environments inspect -H local:pwsh --probe-version --json`.
The response shows the selected executable and candidates. To select a
candidate, use its absolute path in `program`. To require a previously
observed executable, set `expected_program`. A mismatch stops the launch.
Both fields require `local.exec.environment_info`. Ordinary execution can
use the existing defaults without requesting the admin catalog.

### Execution behavior

- **It is authorized like an SSH exec, not like a local shell.** The daemon
  runs the same preflight chain (scope, gate, limits, risk, approval) keyed on
  the environment's host id. Only the daemon can prompt for approval, so this
  route fails closed from a CLI or MCP process that has no daemon.
- **A timed-out command is reaped, not abandoned.** The whole process group is
  killed — unlike the SSH path, where a pty-less exec channel cannot be reaped
  remotely.
- **A request carrying `stdin` is refused for container targets** rather than
  silently dropped, because the capture exec binds no interactive stdin.

---

## Resident Sessions

When the point is that shell state survives between commands — a Visual Studio
developer shell whose bootstrap costs seconds, a `cd` you want to keep, an
exported variable — open a resident session instead of paying that cost per
command:

```bash
agent2ssh resident open --host local:vs --json    # blocks until the shell is warm
agent2ssh resident exec <session-id> "where.exe cl" --json
agent2ssh resident exec <session-id> "cd /src && export A2S=1" --json
agent2ssh resident list --json
agent2ssh resident close <session-id>
# MCP: resident_session_open / resident_session_exec / resident_session_close
```

Read `command_status` on each resident result. PowerShell reports the
last statement's success independently of `exit_code`, which records the
last native exit code from that submission. A cmdlet can succeed or fail
with a null native code. A native failure followed by a successful cmdlet
can return `succeeded` and a nonzero native code together. Inspect
`command_status_source` when diagnosing a result. Treat an unknown or
missing status as inconclusive.

- **State persists by design** — cwd, exported variables and the warmed
  environment survive across commands, which is the whole reason to use one.
- **A command that outlives its timeout kills the session.** A shell without a
  console cannot be interrupted, so honesty beats a fake resume; long-running
  work that needs polling belongs in `local_task`.
- **A command that exits the shell kills the session too**, and reports the
  shell's exit code — `exit` is an authorized command that does what it says.
- **Open and every command pay the same preflight chain** as a one-shot exec,
  keyed on the session's own `local:<id>` host. Containers are refused at open:
  they are one-shot exec targets.
- **State is daemon-owned.** CLI, MCP and the desktop panel are thin clients
  over `/resident-sessions`; there is deliberately no process-local fallback, so
  a call with no daemon running fails with an error naming what to start.

### Reusing a resident session

Choose a task-specific `reuse_key` on `resident_session_open`. Within one
MCP process, repeating that open with the same host, initial directory and
launch configuration returns the existing `id` and `reused: true`. The shell
keeps changes made by `cd` and previous commands. Omit the key for a fresh
shell. With a CLI, choose a namespace and use it on every related request.

```bash
agent2ssh resident --client-namespace build42 open -H local:pwsh --cwd . --reuse-key compile --json
agent2ssh resident --client-namespace build42 list --json
```

Use the returned ID for exec and close. To require continuity, include
`expected_session_id` on the next keyed open (CLI `--expected-session-id`).
If the daemon reports lost state or changed configuration, inspect the task
before opening a new shell. A new MCP process has a new namespace. CLI
processes sharing credentials and a namespace can access the same keyed
sessions. Reuse requires `resident.reuse`.

For a command backgrounded inside the shell (`(sleep 1; ls) &`), read the
session's rolling buffer without consuming it — this consumes nothing, counts
no idle activity, and reports `dead` for a shell that exited on its own, so a
collector can stop polling before the idle reaper runs:

```bash
curl -H "Authorization: Bearer $(cat ~/.agent2ssh/daemon.token)" \
  http://127.0.0.1:7722/resident-sessions/<session-id>
```

Bounds: `AGENT2SSH_MAX_RESIDENT_SESSIONS` (default 8) and
`AGENT2SSH_RESIDENT_IDLE_TTL_SECS` (default 600, reaped by a daemon sweep).

## Local background tasks

Use `local_task` for an independent command that should keep running when
a client disconnects. The daemon must advertise `local.tasks`. The task
has its own process and does not inherit a resident shell's variables or
directory. Pass the project directory and any shell constraints on start.
Container targets are unsupported.

```bash
# Use a fresh request ID for each intended build. Keep it until the task is resolved.
agent2ssh local task start -H local:pwsh --cwd . --request-id build-42 --timeout-secs 1800 "cargo build" --json
agent2ssh local task lookup build-42 --json
agent2ssh local task list --json
```

1. Save the request ID before calling `start`. A response can arrive while
   approval is pending. Save the returned `task_id` for later operations.
2. After a lost start reply, call `lookup` with the same request ID, source
   and principal. Read `task` when the state is `available`. Neither an
   unavailable reservation nor an unavailable result proves that the job
   did not run. Check the intended effects before considering another start.
   Completed tasks are retained for one hour. Receipts normally last 24 hours
   and stay reserved while the task is retained. Starting with an expired
   ID can run the command again.
3. Call `poll` with `task_id`, `stdout_offset` and `stderr_offset`. Each
   stream returns its own `next_offset`. Only the latest 1 MiB of each
   stream is retained. A `gap` identifies lost bytes. Decode `content_base64`
   when a page ends in a partial UTF-8 sequence.
4. Use `status` to check `finished`, then `result` for the command output or
   failure. After `stop`, wait for a terminal state. If the status is
   `unknown`, inspect the actual process or output before taking further action.
