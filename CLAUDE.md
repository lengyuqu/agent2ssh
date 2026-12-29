# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Priority rule (owner decision, 2026-11-13)

**Experience > Features > Security (体验 > 功能 > 安全).** Pre-1.0, security-only work ranks last: record security defects instead of fixing them, unless one directly blocks a core feature or clearly hurts UX. Full wording in [AGENTS.md](AGENTS.md) → "Product Priorities".

## What this is

Agent2SSH is a local SSH capability layer for general-purpose agents. One Rust core is exposed through four binaries plus a desktop UI:

- `agent2ssh-app` — Tauri desktop app (React/TS frontend in `src/`, Rust commands in `src-tauri/src/tauri_commands.rs`)
- `agent2ssh` — CLI (`src-tauri/src/bin/agent2ssh.rs`)
- `agent2ssh-mcp` — stdio MCP server, 96 tools, of which `tools/list` offers the 35 `core` ones by default (`src-tauri/src/bin/agent2ssh-mcp.rs`; groups and annotations in `agent2ssh_mcp/catalog.rs`, `AGENT2SSH_MCP_TOOLS=all` lists everything)
- `agent2ssh-daemon` — local HTTP/WebSocket/SSE server on `127.0.0.1:7722` (`src-tauri/src/bin/agent2ssh-daemon.rs`)

## Build / check / test

Canonical build/test/dev commands are in [AGENTS.md](AGENTS.md). Key repo-specific context:

```bash
# Each binary compiles under a different Cargo feature set — check them separately:
cargo check --no-default-features --bin agent2ssh --bin agent2ssh-mcp   # CLI + MCP: no features
cargo check --no-default-features --features daemon --bin agent2ssh-daemon
cargo check                                                              # default = "tauri" feature → agent2ssh-app
```

E2E / smoke: `scripts/e2e-local.sh`, `scripts/e1-mcp-client-smoke.py`, `scripts/e2-scale-plan-smoke.py`.

## Frontend (design system)

The React/TS UI in `src/` uses **Tailwind v4** (`@tailwindcss/vite`) with a **shadcn-style token + primitive** system — there is **no global stylesheet** (the old hand-written `styles.css` was removed; all styling is token-driven so light/dark "just works").

- `src/index.css` — design-system entry. Defines semantic CSS variables (`--background`, `--card`, `--primary`, `--muted`, `--border`, `--sidebar`, `--success`/`--warning`/`--destructive`, …) per theme — **six app themes driven by `<html data-theme>`** (Midnight Ops is the default `:root` skin; `light`, `dark`, `dracula`, `nord`, `solarized-light` are `:root[data-theme=…]` blocks; there is no `prefers-color-scheme` branch, the picker lives in `src/theme.tsx`). `@theme inline` maps them onto Tailwind utilities (`bg-card`, `text-muted-foreground`, `rounded-lg`, …). Only Tailwind's `theme` + `utilities` layers are imported, plus a small hand-written `base` layer — **preflight is intentionally not enabled** (so the `ui/` primitives explicitly reset native control styles with `appearance-none`).
- `src/components/ui/` — shadcn-style primitives: `button`, `icon-button`, `card`, `input`, `textarea`, `select`, `badge`, `dialog`, `toast` (title/actions/sticky support), `data-table` (shared TanStack Table sort/column-visibility helpers), `state`. Built with `cva` variants + the `cn()` helper in `src/lib/utils.ts` (clsx + tailwind-merge).
- Every panel in `src/components/` is composed from those primitives + Tailwind utilities that consume the tokens.
- `src/eventsBus.tsx` — one shared `EventsProvider` SSE subscription to the daemon; panels that need live events (LiveActivityPanel, Dashboard, NotificationCenter) consume it instead of opening their own SSE connections.
- `src/i18n.tsx` — `useI18n()` translation hook (zh/en); user-visible strings in panels go through it.
- Heavy deps are lazy-loaded per feature via Vite `manualChunks`: `recharts` (AuditCharts), `@tanstack/react-table` (HostList/AuditPanel), `monaco-editor` (0.58.0, with local syntax definitions and an editor worker), `d3-force` (ConnectionTopology), `diff` (HostDiffView), `js-yaml`.

Conventions when adding/editing UI:
- Use tokens, never hardcoded hex colors, so dark mode keeps working (`bg-card` / `text-foreground` / `border-border` / `text-muted-foreground`, …).
- Reuse the `ui/` primitives instead of restyling raw `<button>`/`<input>`. Form field labels use `className="grid gap-1.5 text-sm font-medium text-foreground/90"`.
- Terminal / console output blocks keep a fixed dark palette (`bg-[#0e1620] text-[#e6edf3]`) regardless of theme.
- The sidebar is always dark; `PingPanel` (rendered inside it) uses fixed light state colors (e.g. `text-emerald-300`) rather than theme tokens.

## Cargo feature gating (important)

`src-tauri/Cargo.toml` defines mutually-relevant feature sets. Getting these wrong is the most common build failure:

- `default = ["tauri"]` — only `agent2ssh-app` needs this; pulls in `tauri`, `tauri-plugin-shell`.
- `daemon` — only `agent2ssh-daemon` needs this; pulls in `axum`, `tower`, `tracing`.
- The CLI and MCP binaries require **no features** — always build/check them with `--no-default-features`.
- Tauri-only code is gated with `#[cfg(feature = "tauri")]` (e.g. `tauri_commands` module in `lib.rs`). Daemon-only code is gated with `#[cfg(feature = "daemon")]`.

## Architecture

**The whole point of the codebase is that all four surfaces share one core.** Business logic lives in `src-tauri/src/` as a library (`lib.rs` re-exports everything); each binary is a thin adapter that parses its own input format (clap args / MCP JSON / HTTP requests / Tauri IPC) and calls the same core functions.

Key conventions:

- Core functions are suffixed `_core` (e.g. `exec_ssh_core`, `list_hosts_core`, `run_playbook_core`). When adding a capability, implement it once in a core module and wire all four binaries to it — do not reimplement logic inside a binary.
- Functions suffixed `_with_source` (e.g. `sftp_upload_core_with_source`) carry the originating client label (`AGENT2SSH_SOURCE` env, or set per surface) so audit entries and the Live Activity panel can attribute who ran what.

**The unified authorization layer is mandatory.** Every mutating entry point (exec, exec-multi, playbooks, SFTP, PTY session open/write/close, port forwards, connection ops) across CLI/MCP/Tauri/daemon must route through `execution_control.rs` (`authorize_command_with_approval`, `effective_command_risk`, `expand_exec_authorization_targets`). This is what enforces risk classification → approval → gate → limits → audit. Bypassing it in a new code path is a security regression.

Safety pipeline (the modules that authorization composes):

- `core.rs::classify_risk` + `risk_config.rs` — built-in risk classification (`low/medium/high/blocked`); user `policy.toml` rules can only **escalate** risk, never downgrade.
- `policy.rs` — unified policy-as-code (`~/.agent2ssh/policy.toml`/`.json`); legacy `risk_rules.toml` / `approval_policies.toml` still read for compat.
- `approval.rs` — approval queue + policies; high-risk commands need approval or `--force`/`force:true`. Multi-host and per-step approvals are scoped — one approval does not cascade to other hosts/steps.
- `gate.rs` — daemon-level execution gate (active/paused) that can block a source entirely.
- `limits.rs` — execution rate / session limits.
- `anomaly.rs` — audit-window anomaly detection → alerts.
- Host/playbook `risk_override` is the only trusted **downgrade** mechanism, and it still cannot unblock `blocked`.

Other core modules: `store.rs` (config + JSONL audit persistence under `~/.agent2ssh/`, write-locked), `embedded_ssh.rs` (in-process SSH transport, exec/SFTP, jump-host direct-tcpip proxying, PTY terminal worker, host-key fingerprints), `connection.rs` (retained embedded SSH connections with a keepalive/health/auto-reconnect supervisor — K5), `secrets.rs` (app-managed encrypted credential store — K1: Argon2id master-password KDF + AES-256-GCM in `~/.agent2ssh/secrets.enc`, no OS keychain; disk holds only a `$agent2ssh-secret$` reference; unlock via desktop dialog or `AGENT2SSH_MASTER_PASSWORD`; `AGENT2SSH_SECRETS_BACKEND=memory` for tests), `sftp_transfer.rs` (SFTP cancel registry + cancellable copy + resume offsets — K6), `telemetry.rs` (opt-in, local-only crash/usage telemetry, off by default — K10), `session.rs` (process-local PTY session registry backed by embedded SSH), `forward.rs` (process-local embedded SSH direct-tcpip port forwards), `keys.rs` (SSH key mgmt, `0600`), `notify.rs` (fire-and-forget HMAC-signed webhooks), `remote.rs` (remote daemon registry + version compat, `PROTOCOL_VERSION`), `events.rs` (in-process event bus feeding daemon SSE/WS and the desktop activity panel), `health.rs`, `daemon_control.rs` (start/stop/restart the bundled daemon sidecar), `webdav_sync.rs` (WebDAV config sync + local config snapshots/templates under `~/.agent2ssh/backups/` — V4 desktop config center), `config_cache.rs` (`(mtime,len)`-keyed cache for hot-path config reads), `diagnostics.rs` (structured JSONL `app.log`, redaction, error sink, trace-id correlation), `integrate.rs` (register the MCP server into local AI-agent clients + install/update/uninstall the embedded Agent Skill from `skills/agent2ssh/SKILL.md`; wired to CLI `agent2ssh integrate` and the desktop MCP Agents panel — the skill is `SKILL.md` plus `references/*.md`, all embedded through `EMBEDDED_SKILL_FILES` and installed together; keep the SKILL.md frontmatter `version:` bumped when *any* of them changes, and keep `SKILL.md` small (it is what loads when the skill triggers — `the_entry_file_stays_small`)).

Note: `session.rs` and `forward.rs` state is **process-local**. MCP routes sessions through the local daemon when it is reachable, so those sessions are visible in the daemon registry and desktop; if MCP falls back to local mode, its sessions remain local to that MCP process. Forwards are still process-local.

SSH transport is embedded-first. Exec against an SSH host, SFTP, WebSocket `/terminal`, persistent PTY sessions, jump-host ProxyJump-style hops, retained connections, and local/remote port forwards use the in-process `russh` transport (`transport/russh_impl/`, entry points `connect_embedded_ssh`, `exec_ssh_embedded`, `spawn_terminal`). Jump hosts are implemented with embedded `direct-tcpip` proxy channels. **Exec also has a second, non-SSH target**: `/local-exec` runs a command on the daemon's own machine inside a named terminal environment (`local`, `local:pwsh`, `local:cmd`, `local:gitbash`, `local:vs`, `local:wsl[:<distro>]`, or `local:<runtime>:<container-id>` for capture exec inside a Docker/wslc/Apple container). It shares the `execution_control` authorization chain and the bounded-capture contract but not the transport — see `local_exec.rs`, `exec_capture.rs`, and the Execution Targets section of `AGENTS.md`. Keep the transport matrix in `docs/architecture.md` in sync when changing this boundary.

## Data & config layout

All runtime state is under `~/.agent2ssh/`: `hosts.json`, `audit.jsonl`, `policy.toml`/`.json`, `playbooks.toml`, `remotes.toml`, `webhook.toml`, `environments.toml` (user-defined `local:<id>` environments — re-read when the file's mtime or length changes), `daemon.token` (admin bearer, auto-`0600`), `daemon.owner` (which daemon the desktop started — quit stops only that one), `daemon_tokens.toml` (scoped tokens), `secrets.enc` (K1 app-managed encrypted credential store, `0600`), `keys/` (`0600`). See `docs/guides/configuration-guide.md` for the full format.

## Docs worth reading before changing related code

- `docs/README.md` — index of the documents that are still in the tree
- `docs/architecture.md` — system design; keep the transport matrix here in sync with the Execution Targets section below
- `docs/api.yaml` — daemon REST/WS contract; `api_yaml_documents_every_daemon_route` fails in both directions, so a new route and its spec entry have to land together
- `docs/skills.md` — full reference for the 96 MCP tools; `mcp_tools_match_skills_md_documentation` and `mcp_tool_list_contains_exactly_96_tools` fail when the count and the table drift apart
- `docs/KNOWN-ISSUES.md` — open limits and unverified ranges. Completed plans and investigation notes are not in the tree; git history has them

<!-- cargoy:managed:start -->
## Rust build workflow (cargoy)

- Prefer `cargoy check` over raw `cargo check` after editing `.rs` files: it returns compact root-cause diagnostics (span labels with expected/found, caret + continuation lines, fix suggestions, downstream cascades folded into the root cause) and hides warnings while errors remain. Subdirectory Cargo workspaces (e.g. `src-tauri/Cargo.toml`) are discovered automatically, or pass `--dir PATH`.
- Use `cargoy build`, `cargoy clippy --all-targets`, `cargoy test` (add `--no-run` for compile-only), or `cargoy nextest` for the same treatment. Pass `--timeout SECONDS` on long builds to flush partial diagnostics on timeout or interrupt, and `--include-warnings` only after errors reach 0. `cargoy check --format json` emits `schema: "cargoy.check/1"`.
- Trust the exit code and `ok` field: `FAIL` with `[cargo stderr]` means cargo itself failed (bad manifest, sccache wrapper refusal, build script) even when no compiler diagnostics were parsed.
- Run `cargoy doctor` to audit effective Cargo config (global vs project sccache/incremental conflicts, endpoint reachability, `[profile.dev]` bloat, linker/OS mismatch, shared `CARGO_TARGET_DIR`, outdated setup block — verify with `cargoy setup --check`). Apply its fix hint, e.g. `cargoy init --profile local-fast --write` (single repo) or `cargoy init --profile multi-worktree --write` (parallel git worktrees with sccache).
- Never share one `CARGO_TARGET_DIR` across parallel worktree agents; keep per-worktree `target/` and run `cargoy gc --apply` (add `--merged` or `--merged-only` for clean merged worktrees, `--match PATTERN` to scope by branch/path, `--remove-merged-worktrees` to remove clean merged worktrees themselves, `--sweep-build-hashes` / `--superseded` for Cargo 1.100 per-unit build hashes, `--sweep-incremental` for unused incremental dirs under sccache, `--scan-root` / `--all` across repos) to reclaim space.
- Full workflow: https://github.com/lengyuqu/cargoy/blob/main/SKILL.md
<!-- cargoy:managed:end -->
