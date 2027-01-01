# Agent2SSH Architecture

## Direction

Agent2SSH is a local SSH workspace for operators, agents, and scripts. The native macOS and Windows clients use a shared local Rust daemon for SSH sessions and management. The CLI and MCP server give scripts and agents access to the same host configuration and execution capabilities.

## Components

| File | Role |
|------|------|
| `src-tauri/src/core.rs` | SSH exec, ping, exec-multi, SFTP wrappers, risk scoring |
| `src-tauri/src/embedded_ssh.rs` | In-process SSH transport, authentication, jump-host direct-tcpip proxying, host-key fingerprint capture, PTY shell, resize, and SFTP/exec helpers |
| `src-tauri/src/execution_control.rs` | Shared execution authorization for scope, effective risk, approval, and rejected audit entries |
| `src-tauri/src/store.rs` | Host profile persistence and audit log storage under `~/.agent2ssh` |
| `src-tauri/src/redaction.rs` | The live redaction rule set: `redact_rules.json`, seeded from the built-in patterns and re-read on every call — deliberately uncached, and fail-closed (a malformed file yields `[REDACTION UNAVAILABLE]`, not a weaker rule set) |
| `src-tauri/src/copy_redact.rs` | Clipboard redaction rules in `copy_redact_rules.json`, applied by `redact_for_clipboard` to text bound for the clipboard |
| `src-tauri/src/highlight.rs` | Terminal highlight rules in `highlight_rules.json` — persistence only; the ANSI decoration happens in the frontend xterm.js layer, never in the PTY byte stream |
| `src-tauri/src/session.rs` | Persistent PTY sessions |
| `src-tauri/src/forward.rs` | SSH port forward tunnel management |
| `src-tauri/src/connection.rs` | SSH connection reuse for exec and SFTP (`open_operation`), with on-demand daemon handshakes, idle expiry and explicit retention with keepalive and reconnect (K5) |
| `src-tauri/src/secrets.rs` | App-managed encrypted credential store (K1): Argon2id master-password KDF + AES-256-GCM in `secrets.enc`; disk holds only a reference marker, no OS keychain |
| `src-tauri/src/sftp_transfer.rs` | SFTP transfer cancellation registry + cancellable copy + resume-offset logic (K6) |
| `src-tauri/src/telemetry.rs` | Opt-in, local-only crash/usage telemetry, off by default (K10) |
| `src-tauri/src/approval.rs` | Approval request queue and response handling |
| `src-tauri/src/policy.rs` | Unified policy-as-code loader for `policy.toml` / `policy.json` |
| `src-tauri/src/risk_config.rs` | Risk rule compatibility layer for legacy `risk_rules.toml` |
| `src-tauri/src/gate.rs` | Daemon execution gate state and source bypass rules |
| `src-tauri/src/limits.rs` | Daemon execution rate and session concurrency limits |
| `src-tauri/src/anomaly.rs` | Audit-window anomaly detection and anomaly event publishing |
| `src-tauri/src/keys.rs` | SSH key generation, import, listing, and deletion |
| `src-tauri/src/playbook.rs` | Playbook loading and sequential execution |
| `src-tauri/src/notify.rs` | Webhook configuration and delivery |
| `src-tauri/src/events.rs` | Local event bus for daemon SSE, activity monitoring, approvals, audit rotation, and SSH operation events |
| `src-tauri/src/remote.rs` | Remote daemon registry and health probing |
| `src-tauri/src/health.rs` | Concurrent host health snapshots over embedded SSH |
| `src-tauri/src/diagnostics.rs` | Shared structured JSONL logging (`app.log`), redaction, rotation, error sink, panic hook, trace-id correlation |
| `src-tauri/src/config_cache.rs` | `(mtime, len)`-keyed single-slot cache for hot-path config file reads |
| `src-tauri/src/daemon_control.rs` | Start/stop/restart and health-check the bundled local daemon sidecar |
| `src-tauri/src/webdav_v2/` | WebDAV dataset sync, encrypted history and restore |
| `src-tauri/src/webdav_sync.rs` | Local configuration snapshots and templates under `~/.agent2ssh/backups/` (V4) |
| `src-tauri/src/mcp_binding.rs` | MCP agent identity binding (source label + binding key verification) |
| `src-tauri/src/integrate.rs` | Agent-client integration: per-OS detection of local AI clients, MCP registration, and Agent Skill install into each harness's own skills directory; shared by the CLI `integrate` command and the desktop MCP/CLI panel |
| `src-tauri/src/types.rs` | Shared types: `HostProfile`, `ExecRequest`, `ExecResult`, `RiskLevel`, etc. |
| `src-tauri/src/tauri_commands.rs` | Tauri IPC commands wrapping the core |
| `src-tauri/src/bin/agent2ssh.rs` | CLI binary |
| `src-tauri/src/bin/agent2ssh-mcp.rs` | MCP stdio server (JSON-RPC 2.0, 104 tools; `tools/list` offers the 36 `core` ones by default — `agent2ssh_mcp/catalog.rs` holds each tool's group and annotations, `AGENT2SSH_MCP_TOOLS` widens the listing) |
| `src-tauri/src/bin/agent2ssh-daemon.rs` | Local HTTP, WebSocket, and SSE service for native clients and automation, and the browser console server |
| `apps/macos/` | Native SwiftUI/AppKit client with Ghostty VT, daemon management, terminals, SFTP, approvals, and audit |
| `apps/windows/` | Native WinUI 3 client with Ghostty VT and Win2D, daemon management, terminals, SFTP, approvals, and audit |
| `src/App.tsx` | Cross-platform Tauri desktop console |
| `src-tauri/web/console.html` | Daemon-served browser console |
| `skills/agent2ssh/SKILL.md`, `skills/agent2ssh/references/*.md` | Operational guidance for agents using the CLI or MCP: `SKILL.md` is the small entry file (what always applies, a "what to read" table, risk levels, a quick reference); each area's detail is a reference file the agent reads on demand |

## Surfaces

```mermaid
flowchart TB
    Mac["macOS native client"]
    Windows["Windows 11 native client"]
    Browser["Browser console"]
    Tauri["Tauri desktop"]
    CLI["CLI · agent2ssh"]
    MCP["MCP · agent2ssh-mcp"]
    Daemon["Local Rust daemon · agent2ssh-daemon"]
    Core["Shared Rust library"]
    Remote["SSH hosts"]

    Agent["Agent"] -->|stdio| MCP
    Shell["Shell or script"] --> CLI
    Mac -->|HTTP · WebSocket · SSE| Daemon
    Windows -->|HTTP · WebSocket · SSE| Daemon
    Browser --> Daemon
    Tauri -->|Daemon-backed features| Daemon
    CLI -->|Daemon-backed commands| Daemon
    MCP -->|Daemon-first operations| Daemon

    Daemon --> Core
    Tauri -->|Tauri IPC| Core
    CLI -->|In-process commands| Core
    MCP -->|In-process tools and fallbacks| Core
    Core -->|Embedded SSH via russh| Remote
```

The native clients use HTTP for host and credential management, SFTP, and approval decisions. They use the `/terminal` WebSocket for PTY bytes and resize messages, and `/events/stream` (SSE) for approvals and activity. Ghostty VT handles terminal state in each native client. The daemon owns the corresponding SSH connections. [Daemon API](api.yaml)

The Rust library is linked into the daemon, Tauri app, CLI, and MCP server. The daemon owns its live state, including approval requests, PTYs, and resident shells. Ordinary `agent2ssh exec` runs in the CLI process by default. MCP `ssh_exec` prefers the local daemon and falls back to its own process when the daemon token is unavailable or the connection attempt fails. Interactive approvals are available through the daemon. [CLI quickstart](guides/cli-quickstart.md) · [MCP tool reference](skills.md)

## Local Activity Visibility

Agent2SSH is also a local observation surface for agent-driven SSH activity. The daemon exposes an authenticated SSE endpoint at `/events/stream`, and the desktop app subscribes to it through the Live Agent Activity panel.

Current live events cover daemon-managed PTY session open/write/read/close, WebSocket exec start/output/exit, approvals, audit rotation, execution gate changes/rejections, execution limit rejections, and anomaly detections. `HostConnected`, `HostDisconnected` and `ConfigChanged` exist in the event enum and the desktop notification filters know them, but **nothing publishes them today** — `docs/api.yaml` and `docs/guides/daemon-api-quickstart.md` say the same, so do not wait on them. The panel also polls recent audit records, so completed CLI/MCP execs that write to the same config directory are visible even when they did not originate from the desktop UI.

MCP PTY sessions route to the local daemon registry by default when the daemon is reachable and the local token is available. If the daemon is unavailable, MCP falls back to the process-local session store so basic PTY usage still works. Both daemon-managed and process-local sessions use the embedded SSH terminal worker, so password, key-file, ssh-agent, and jump-host authentication do not require system `ssh` or `sshpass`. The desktop Session panel also connects to the daemon session registry, so daemon-managed MCP sessions can be listed, attached, tailed, read, written to, and closed from the UI. Read-only attach and high-risk input confirmation provide a conservative default for observing externally created PTY sessions.

The daemon also exposes `/terminal` as an authenticated WebSocket endpoint for an interactive terminal. It streams terminal bytes directly, accepts resize control messages, and emits a connection metadata frame containing the host-key SHA256 fingerprint, host-key algorithm, address, username, an ephemeral `terminal_id`, and a `recording_id` that is null unless recording is on, before shell output. The pre-authentication banner is deliberately absent from that frame — it names the SSH implementation and its version — and the transport keeps it only to pick an SFTP write size. Completed input lines are checked through the same authorization path as REST session writes before the bytes are forwarded to the remote PTY.

The native macOS and Windows terminal file panels use `/sftp/terminal/{id}` with the active pane's `terminal_id`. After the PTY opens, the daemon associates the ID and authenticated principal with that exact SSH connection. File operations lease separate blocking settings and open a separate SFTP subsystem channel, so navigation or a file copy can run while the PTY remains active. They use the existing SFTP authorization and audit path. Each transfer stages a sibling file before publishing, and its progress and cancellation routes are tied to the same terminal. The WebSocket cleanup removes the attachment and signals in-flight transfers. Both native apps keep browsing and transfer state on the pane, and use OSC 7 from its output as an optional shortcut to the reported terminal directory.

Connected WebSocket terminals receive an ephemeral `terminal_id`. The desktop can preview and run a multi-terminal broadcast through `/terminal/broadcast/preview` and `/terminal/broadcast`. The registry binds each ID to the exact authenticated token and connection lifetime. The daemon freezes and deduplicates explicit targets, performs scope/gate/risk/rate-limit/approval checks for every target before any enqueue, rejects control characters, appends Enter server-side, and audits every target with a shared broadcast ID. The default is authorization all-or-nothing; remote shells are independent, so enqueue and remote execution are not transactional.

### Diagnostics And Exception Logging

`diagnostics.rs` is the shared structured-log core. `append_diagnostic_log(level, component, message, fields)` writes one redacted JSONL record per line to `~/.agent2ssh/app.log`, rotating inline at 5 MB (3 generations). All four surfaces feed it:

- **Frontend** routes uncaught errors, unhandled promise rejections, and a top-level React `ErrorBoundary` (plus per-panel `catch` blocks via the `reportError` helper in `src/api.ts`) into the backend `write_diagnostic_log` command.
- **MCP** logs every failed tool dispatch (method + tool name) before answering. A tool that failed answers with a result carrying `isError` and a stable code, not a JSON-RPC error — see "Result contract" in `docs/skills.md`; only a request the server cannot dispatch (unknown method or tool, malformed params) is a JSON-RPC error.
- **Daemon** composes a `tracing` layer that forwards `WARN`/`ERROR` events whose target starts with `agent2ssh` into `app.log`, so the daemon's structured logs are observable even when its stdout/stderr are not captured. Setting `AGENT2SSH_BRIDGE_DEPS` additionally bridges dependency-layer (`hyper`/`reqwest`/`russh`/…) warnings/errors for debugging transport issues (`1`/`true`/`all` = built-in prefix set, or a comma-separated custom list); those dependency entries are written via `append_diagnostic_log_no_sink` so they never re-enter the error-alert path (the webhook itself uses `reqwest`, which would otherwise loop). Its redirected stdout/stderr still land in `daemon.log`, which `daemon_control.rs` rotates at (re)start time. That file is the raw `tracing` output: `fmt::layer()` carries no redaction filter, so a field value logged at `info` level — the four exec handlers each log `command = %…` — appears verbatim, where the same text crossing the `WARN`/`ERROR` bridge into `app.log` would have gone through `redact_sensitive_text`.
- **All binaries** install a process-wide panic hook (`install_panic_hook`) that records panics to `app.log` before the default stderr behavior.

Error-level entries also fan out to an optional sink: the daemon registers one via `set_error_sink` that (a) fires the `diagnostic_error` notify webhook (opt-in through the webhook `events` list) and (b) feeds `anomaly::record_diagnostic_error`, a sliding-window detector that raises a single aggregate `anomaly_detected` alert when the error rate spikes (`diagnostic_error_threshold` within `window_secs`, gated by `diagnostic_cooldown_secs`) instead of one webhook per error. The desktop Settings → Diagnostics panel lists, exports (bundle), and clears these logs.

**Correlation IDs.** A `trace_id` ties one logical operation across surfaces. The CLI and MCP seed a thread-local from `AGENT2SSH_TRACE_ID` at startup (`seed_trace_id_from_env`, which calls `set_trace_id`), auto-stamped onto each diagnostic entry. The desktop process does not: `run_tauri()` installs the panic hook and nothing else, so that variable reaches no thread-local there — which is why `AGENT2SSH_TRACE_ID` is scoped to CLI and MCP in the configuration guide. The daemon binds a per-request id through `trace_id_middleware` (reusing an inbound `X-Agent2SSH-Trace-Id` header or minting one), carries it in a task-local, and echoes it on the response.

Where the id actually lands, and where it does not:

- **`app.log` only, on the daemon side.** `DiagnosticBridgeLayer` copies an event's `trace_id` out of the task-local into the `app.log` entry, but it forwards only `WARN` and `ERROR` (`trace.rs:114-116`). A successful `info`-level request line never crosses the bridge. `daemon.log` is the plain `fmt::layer()` sink, which does not read the task-local, so **no line in `daemon.log` carries a `trace_id`** — the two daemon-owned files cannot be joined on the id, only on time and host.
- **The desktop frontend's id is per process, not per session.** `SESSION_TRACE_ID` (`src/api.ts:81-85`) is a module-level `const`, minted once when the bundle loads; every SSH session, terminal tab and request in that app process shares it, and a WebView reload mints a new one. It is stamped as a `trace_id` field on every frontend diagnostic (which all funnel through `write_diagnostic_log`) and sent as `X-Agent2SSH-Trace-Id` on the direct daemon calls that build their own headers.
- **The id travels one way.** Nothing in `src/` reads the echoed `X-Agent2SSH-Trace-Id` response header, so a user cannot recover the id from the UI; correlating a frontend action with daemon-side lines means going to `app.log` and filtering on the id there.
- **Desktop-side Rust diagnostics mostly have none.** Of the 13 `append_diagnostic_log` call sites in `tauri_commands.rs`, only `write_diagnostic_log` (`:1546-1551`) carries a caller-supplied `fields`, which is how the frontend's `trace_id` gets in. The other 12 pass `fields` without any `trace_id`, so the desktop's own warnings and errors — daemon start/stop, panel failures — are outside the correlation chain.

The MCP server forwards its id the same way when proxying to the local daemon.

## Safety Model

Execution entry points resolve an effective risk before running remote work:

| Level | Examples | Behaviour |
|-------|----------|-----------|
| `low` | `ls`, `cat`, `ps`, `df`, `grep` | Executes freely |
| `medium` | `apt install`, `sed -i`, `git push`, `chmod` | Executes; shown in UI with badge |
| `high` | `sudo`, `rm -rf`, `kill -9`, `iptables` | The daemon asks by default. Interactive terminals always ask. In-process execution requires force. |
| `blocked` | `shutdown`, `mkfs`, `rm -rf /`, fork-bomb | Ordinary daemon commands require a fresh human decision. Explicit prohibitions and in-process execution still reject. |

Effective risk is calculated from the built-in classifier plus user policy rules. User rules from `policy.toml` / `policy.json` or legacy `risk_rules.toml` can only raise the built-in risk. Host and playbook `risk_override` settings are trusted overrides for non-blocked commands, and cannot lower a built-in `blocked` classification. Approval policies live in the same unified policy file, with legacy `approval_policies.toml` supported when no unified policy file exists.

Executions, completed mutation operations, and rejected attempts are appended to `~/.agent2ssh/audit.jsonl` with the risk level and source recorded. SFTP, PTY session open/write/close, port-forward add/remove, connection operations, and playbook steps are represented as operation command strings until they gain first-class policy types, so mutation paths pass through the same authorization and audit machinery. Read/list-style observation paths remain event/scope controlled and do not create operation audit entries by default.

PTY session and WebSocket terminal writes are authorized at completed-line boundaries by combining any buffered pending input with the new write. Daemon-managed sessions and desktop-local sessions both use this line buffer and append operation-level audit entries for completed input. This keeps fragmented input under the same review as a complete line. Interactive applications can interpret those keystrokes differently from a shell.

The daemon keeps a single-use permission for a built-in critical command in the invocation's task context, keyed by target and exact command. Multi-host workers inherit that context and playbook steps have separate contexts. SSH and local exec consume the permission during their second risk check. The wire request cannot supply this permission. PTY input waits on the original frame. The desktop shows pending high and critical approvals in the current window and verifies the daemon instance and pending row before sending a decision. Managed privilege tasks retain their dedicated review flow.

## Execution Control Flow

`execution_control.rs` centralizes the common authorization path used by CLI, MCP, Tauri, and daemon surfaces:

1. Resolve the host target, tags, and optional host/playbook `risk_override`.
2. Enforce daemon or remote-token scope restrictions before approval is requested.
3. Calculate effective risk from built-in rules, user rules, and trusted overrides.
4. Reject explicit prohibitions, blocked non-command operations and blocked requests without an approval handler. Ordinary daemon shell commands classified as `blocked` by built-in rules require a human decision even under `full` or `force`.
5. Enforce approval policy or high-risk approval/force requirements.
6. Execute the operation with approved-host or approved-step force only where applicable, then append the final audit entry for exec/mutation paths.

The daemon approval handler creates an approval request and waits for approval, rejection, or timeout. It is the only approval handler in the repo: every daemon route authorizes through `authorize_command_inner`, which passes `request_and_wait_for_approval`, while the CLI, the MCP server and the desktop authorize through `*_without_approval_handler` and fail closed. So the instruction each of them prints names only what that path can actually do: `--force` for the high-risk branch where the subcommand has the flag, a remote `--daemon` alias where one works (`exec` forwards its work, `session` and `forward` always run on a daemon — local by default, remote with the alias, and MCP's `ssh_exec` and `ssh_exec_multi` forward to the local daemon when it is reachable, falling back to the in-process fail-closed path only when it is not — never after the request has reached the daemon, since the command may already have run), and a daemon's own HTTP route where neither does. A local daemon is not part of the CLI `exec` path even when it is running. WebSocket exec streaming uses the same embedded SSH transport as non-streaming exec, so password, key, jump-host, and fingerprint behavior stay aligned.

## SSH Transport Status

Command execution against an SSH host, SFTP, ping/health probes, WebSocket exec streaming, the WebSocket terminal, persistent PTY sessions, HTTP/SOCKS5 proxy dialing, jump-host proxying, retained connections, and port forwards use the in-process `russh` transport (`transport/russh_impl/`, driven from `embedded_ssh.rs`). The one exec target that does not is the local one, described below the matrix. The embedded transport records connection diagnostics including authentication method, host-key algorithm, SHA256 host-key fingerprint, and jump-host alias when present. The pre-authentication banner is captured but neither recorded nor exposed: it names the SSH implementation and version, and its only consumer is the SFTP write-size heuristic. SSH host fingerprints are trusted automatically on first use in `~/.agent2ssh/known_hosts.json`; later algorithm or fingerprint changes for the same `host:port` identity are rejected. The terminal/session path requests a remote PTY and forwards resize changes through the embedded SSH channel rather than relying on a local system PTY process. HTTP proxies use CONNECT, SOCKS5 proxies support no-auth and username/password authentication, and jump hosts are implemented by opening an embedded `direct-tcpip` channel through the bastion and using that channel as the transport for the target SSH session.

Runtime SSH transport and local Ed25519 key generation do not depend on system `ssh`, `scp`, `sshpass`, or `ssh-keygen`. Key generation is implemented in Rust and reads entropy from the operating system CSPRNG. Daemon lifecycle status/stop checks use Rust process APIs and HTTP clients instead of shelling out to `kill`, `taskkill`, `tasklist`, or `curl`. SSH config import/export reads and writes local config text, but connection execution remains embedded.

| Path | Current backend |
|------|-----------------|
| Exec, exec-multi, ping, and health snapshots (SSH hosts) | Embedded `russh` |
| `/local-exec` (`local`, `local:<environment>`, `local:<runtime>:<container-id>`) | Local process spawn with bounded capture (`local_exec.rs` + `exec_capture.rs`); a container id spawns the runtime CLI's non-TTY exec |
| `/resident-sessions` (long-lived `local:<environment>` shells) | Resident shell process in `resident_session.rs`: commands over stdin, per-command sentinel demarcation, rolling bounded capture |
| SFTP list/stat/mkdir/upload/download | Embedded `russh-sftp` over `russh` |
| WebSocket `/exec/stream` | Embedded `russh` exec channel |
| WebSocket `/terminal` and REST/MCP/Tauri PTY sessions | Embedded `russh` terminal worker |
| HTTP CONNECT / SOCKS5 proxy connections | Embedded TCP proxy handshake before SSH session handshake |
| Jump-host / ProxyJump-style connections | Embedded `direct-tcpip` bastion channel |
| Connection status/connect/disconnect | The daemon shares authenticated `russh` connections across exec and SFTP. Each operation opens a separate channel. Explicitly retained connections use the supervisor, automatic connections expire after 120 idle seconds. |
| Local port forwards | Each rule keeps the authenticated startup connection. IPv4 and IPv6 clients lease separate `direct-tcpip` channels with independent I/O settings. A closed transport is replaced on the next lease. |
| Remote port forwards | The SSH server listens for incoming connections and forwards them over the rule’s SSH session. |
| Local SSH key generation | Embedded Rust key generator + OS CSPRNG |
| Daemon process status/stop and health check | Rust process APIs + Rust HTTP client |

`/local-exec` is the second exec target, and the only one that does not go over the wire: it spawns a shell on the machine the daemon itself runs on, in a named terminal environment (`pwsh`, `cmd`, `gitbash`, `vs` for a Visual Studio developer shell, or `wsl[:<distribution>]` for a WSL login shell). The environment rides in the request's `host` id — `local` or `local:<environment>` — so the token scope's allowed hosts, the approval policy's host patterns and the audit log can each name one without learning a new concept. It shares everything that is not the transport: the same `execution_control` authorization chain, the same bounded-capture contract from `exec_capture.rs` (so `truncated` and `dropped_bytes` mean the same thing whichever target produced a result), and the same audit writer. It is also where the two targets genuinely diverge: a timed-out local command has its whole process group killed, whereas the SSH path documents that a pty-less exec channel cannot be reaped remotely at all.

A person can add their own `local:<id>` environments in `~/.agent2ssh/environments.toml` (`local_environments.rs`): a built-in base plus a working directory, process variables and a prelude. They resolve through the same plan builder as the built-ins, so they ride `/local-exec` and `/resident-sessions` unchanged. The registry is re-read when the file's mtime or length changes, before the next command that resolves an environment. The prelude still runs outside the per-command risk check and is classified when the file is read; see the User-defined environments paragraph in `AGENTS.md`.

A container is a local environment under the same rule: `local:<runtime>:<container-id>` (runtime `docker`, `wslc` or `apple`) resolves the runtime CLI and runs its *non-TTY* exec — `exec <id> /bin/sh -c <command>`, no `-i`, no `-t` — through the same spawn, timeout, process-tree and bounded-capture machinery as a local shell, with no new route and no new protocol field. The interactive `-it` argv of `container_discovery`/`container_terminal` remains the only path that bypasses the exec envelope: launching a terminal for a human validates argv and nothing else, which is a different semantic from captured execution and must not be confused with it. A container capture exec kills the runtime CLI client on timeout; the container-side process may outlive it (the CLI's death is not a signal to the exec'd process), the same limitation class the embedded SSH path documents. A request carrying `stdin` is refused for container targets rather than silently dropped, since the capture exec binds no interactive stdin.

A **resident session** (`resident_session.rs`, daemon routes `/resident-sessions`) is the third form a local environment takes: instead of building the environment per command, the daemon keeps the environment's shell alive and feeds it commands over stdin. Each command ends with a sentinel line (`__A2S_DONE_<nonce>:<exit-code>`) the session itself appends, so output capture stays exact — head+tail bounded, `truncated`/`dropped_bytes` meaning the same as on the one-shot targets — and the nonce keeps a command from forging its own completion. What genuinely differs from `/local-exec`: shell state (cwd, variables) persists across commands by design; a command that outlives its timeout kills the session (a shell without a console cannot be interrupted), and so does a command that exits the shell; stdout and stderr arrive merged. Open and every command run through the same preflight chain keyed on the session's `local:<id>` host, so scope, approval policy and audit name resident commands exactly as they name one-shot ones.

## Control Plane

Authentication is enforced centrally by an axum middleware (`auth_middleware`) that runs ahead of every handler: requests to non-public routes must carry a valid admin or scoped token via `Authorization: Bearer` (or a `?token=` query parameter for browser WebSocket/SSE handshakes) and are rejected with 401 otherwise. Only `/`, `/console`, `/health`, and `/metrics` are exempt. Because the gate is a layer rather than a per-handler call, a newly added route is authenticated by default — a forgotten check can no longer silently expose an endpoint. Handlers still resolve their `AuthContext` scope for per-target authorization; the middleware is the gate, not the authorizer.

Scoped tokens are additionally rejected by handlers for global control-plane and sensitive local mutations. Host-scoped list/read surfaces filter by allowed hosts/tags, while audit export, trend metrics, event streams, pending OTP prompts, and SSH sync diff require the unrestricted admin token. Scoped tokens remain valid for host-bound execution and related operation scopes; gate/configuration/approval changes require the unrestricted admin token.

The daemon's listen address is resolved by the shared core helper `local_daemon_addr` (honoring `AGENT2SSH_DAEMON_ADDR`, default `127.0.0.1:7722`), and every client surface dials the same address through `local_daemon_url`/`local_daemon_connect_addr` so a non-default port stays reachable end to end; a wildcard bind (`0.0.0.0`/`::`) is mapped back to loopback for clients, and binding off-loopback emits a `warn` diagnostic. The daemon serves under `with_graceful_shutdown`, draining in-flight requests on Ctrl-C / SIGTERM and removing `daemon.pid` on exit so a signalled shutdown does not leave a stale PID file.

The current control-plane layer is enforced at the daemon/audit boundary rather than only in the desktop UI:

| Capability | Config / entry point | Behaviour |
|------------|----------------------|-----------|
| Execution gate | `agent2ssh pause/resume/status`, `execution_gate.json` | Pauses non-desktop daemon mutation/execution paths and returns HTTP 423 for blocked sources |
| Execution limits | `execution_limits.toml` | Enforces per-source, per-host, and per-tag execution rate plus session concurrency limits; returns HTTP 429 on limit rejection |
| Policy dry-run | `policy.toml` / `policy.json`, `agent2ssh policy validate/test` | Validates policy-as-code and predicts `allow` / `approve` / `block` decisions |
| Anomaly detection | `anomaly.toml` | Detects source bursts, sensitive command patterns, and after-hours high-risk activity from audit windows |

The desktop Settings menu is the operator surface for local recovery and control. It exposes local daemon health from `/health` with version, PID, and last check time; can start, stop, and restart the bundled local daemon sidecar; shows execution gate status as active, paused, or unavailable; supports manual refresh; and links to the daemon Web Console URL. The first-run setup wizard uses the same desktop daemon start command so new users do not need to drop to a terminal before opening the console.

**Quitting the desktop app.** Closing the window hides it to the tray by default. A real quit (tray Quit, Settings → Quit application, the close-window action set to quit, Cmd+Q, or the last window going away) goes through `request_quit`. What that does next depends on the platform, because macOS has no proved local control endpoint (K14).

On macOS, quit does **not** stop the daemon. `stop_owned_daemon` only logs that. If a PID file exists, the PID file cannot be read, or `/health` reports a PID, the quit dialog says activity is unknown — `loginwindow` can still signal an app-started child, and the app does not send the admin token to an unbound endpoint to ask. With no PID record and no health PID, quit proceeds without a dialog.

On other platforms, quit stops only a daemon **this app started**. `daemon_start` records the pid and process start time in `daemon.owner`, and quit checks `daemon_is_owned`. A daemon started by the CLI or an MCP client keeps running. Before stopping an owned daemon the app asks what a stop would end (`daemon_activity::fetch_daemon_activity`: PTY sessions, resident shells, port forwards, pending approvals). A non-empty answer raises a confirmation. An unreadable answer is unknown, not idle, and quit proceeds without asking rather than trapping the user. The stop itself is `stop_daemon_process`: `POST /shutdown` carries `expect_pid`, the daemon drains, the client waits up to 8 s, and only then signals by force (`SIGKILL` on Unix, `TerminateProcess` on Windows) and waits two more seconds. The explicit Stop button and `agent2ssh daemon stop` call the same `stop_daemon_process`. On macOS that is the Mach private port: a missed handshake sends nothing, and a stop that was not observed as an exit is not retried and does not delete the record. On other platforms the HTTP stop never sends `SIGTERM` (an external `kill <pid>` does, and the daemon drains from it); `/health` must name the same PID and the same config directory before anything is sent, and a listener that changed hands refuses with 409. K14 records what this still does not close.

The daemon event stream exposes `gate_rejected`, `limit_rejected`, and `anomaly_detected`, allowing Live Agent Activity and webhook consumers to react while the activity is still local and recent.

For remote daemon routing, client-side `remotes.toml` scope is checked before forwarding. Host allowlists and command patterns are local checks; tag-based scope fetches the target host metadata from the remote daemon so multi-node tag decisions use the remote daemon as the source of truth.

The native macOS settings negotiate separate capabilities for group and proxy writes, managed-key deletion, OpenSSH trust import and removal, and password rotation. The daemon serves admin-only management routes over the same stores as the CLI and Tauri. Proxy updates merge password intent within the configuration write lock. Managed-key deletion holds that lock and the inventory lock until references are checked and the managed files are removed. OpenSSH removal confirms a preview tied to the endpoint, the verified per-user path and the current file bytes. Agent2SSH stores its own trust separately.

## Persistence And Locking

Host configuration, audit, and diagnostic-log writes use cross-process lock files under `~/.agent2ssh/` plus atomic temp-file writes and rename. This keeps concurrent CLI, MCP, daemon, and desktop access from corrupting `hosts.json`, interleaving audit writes, or racing an `app.log` append/rotation. The internal lock files are `.hosts.lock`, `.audit.lock`, and `.app_log.lock`; each writer holds a process-local mutex plus the exclusive file lock (`store::lock_config_file`) for the duration of the write/rotation.

Read-heavy config files (`anomaly.toml`, `execution_limits.toml`, `daemon_tokens.toml`, `webhook.toml`) are read on hot paths — per exec, per authenticated request, per fired event/error. Each is wrapped in a `config_cache::ConfigCache`, a single-slot cache keyed by the file's `(mtime, len)` that memoizes the parsed value and only re-reads when the file changes (or after an in-process `save_*` calls `invalidate`). This removes repeated TOML parsing from those paths while still picking up external edits promptly.

Master-password rotation holds the configuration lock and the credential lock in that order. It derives a new key and salt, while preserving the content generation and the existing tags. Updated clients compare their cached key's salt with the live store and stop using cached plaintext profiles when the salt changes. Empty rotated stores include a second internal encrypted check so older clients that skip the original check cannot write with a stale key. A previously recorded paired snapshot remains restorable using the password that opened that snapshot.

## Desktop builds

The native clients have separate build systems. The macOS build produces an Apple Silicon app bundle, and the Windows 11 build produces a test directory package. Each native build includes the CLI, daemon and MCP server. CI packages macOS arm64 and Windows x64 native clients and a standalone Linux x86-64 daemon. Version 0.7.8 is the last release retaining the Tauri desktop sources; subsequent versions will remove them. [macOS build and verification](../apps/macos/README.md) · [Windows build and verification](../apps/windows/README.md) · [Release procedure](RELEASE.md) · [Known issues](KNOWN-ISSUES.md)
