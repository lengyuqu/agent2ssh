# Agent2SSH

**English** · [简体中文](README-zh_CN.md)

Agent2SSH is a personal SSH workspace for you and your agents. Use the native macOS or Windows client to open terminals, move files, manage hosts, and review agent activity. The local Rust daemon owns the SSH sessions opened by these clients and runs the approval flow. Agents connect through MCP, and shell scripts use the CLI.

## Everyday workflow

On macOS and Windows, double-click the local computer at the top of the host list to start your default shell. Choose a named environment to start a shell with its own working directory and variables. Browse local files from that pane and select an SSH endpoint when you want to transfer them. See the [macOS guide](apps/macos/README.md) or [Windows guide](apps/windows/README.md) for available environments, approvals and recording.

1. Open the native client and add or import an SSH host. Open a terminal by host alias, then use tabs and splits to work across sessions. The SFTP panel follows the active pane and uses its SSH connection.
2. Ask an agent to run `hostname` on that alias with the MCP tool `ssh_exec`. The tool prefers the local daemon, so it can use the same host configuration.
3. When policy requires approval, review the command and its target in the native client. Approve or reject it there and check the result in the audit view.

### CLI

With the command-line tools on your PATH, replace `my-host` with an existing alias.

```sh
agent2ssh daemon status
agent2ssh host list --json
agent2ssh exec my-host "hostname" --json
```

Ordinary `agent2ssh exec` runs in the CLI process by default. For an agent workflow that needs interactive approval, use MCP connected to the local daemon. [CLI quickstart](docs/guides/cli-quickstart.md)

### MCP

Register `agent2ssh-mcp` as a stdio server in your agent. Use `agent2ssh daemon start` to start the daemon as needed. The example below is for clients that use JSON configuration.

```json
{
  "mcpServers": {
    "agent2ssh": {
      "command": "agent2ssh-mcp",
      "args": [],
      "env": {
        "AGENT2SSH_SOURCE": "guided-my-agent",
        "AGENT2SSH_BINDING_KEY": "__AGENT2SSH_BIND_my-agent__"
      }
    }
  }
}
```

For a new entry, replace `my-agent` in both values with a unique client ID. Save the private UTF-8 user config and run `agent2ssh integrate bind my-agent --config "<absolute file path>"` with that ID. This fills the placeholder locally and refuses to rotate an existing binding. Keep working bindings intact. Use an absolute program path if needed. Reload and call `ssh_load_tools` with empty arguments to verify the binding. The tool list alone can appear even when calls are blocked. Codex uses TOML. [Client templates](docs/guides/mcp-client-templates.md) · [MCP quickstart](docs/guides/mcp-quickstart.md) · [Tool reference](docs/skills.md)

### Let a local agent set itself up

In **Settings → Agent integration**, open MCP or Skills and copy the prompt for that component or both. Paste it into the agent running on the same machine. It can use its own config format and skill directory even if it isn't listed. Copying doesn't change any files. The prompt asks the agent to preserve existing settings and check what actually loaded.

Optionally turn on local reporting **before copying**. After setup, refresh reports in either tab. These are the agent's own claims, separate from detected clients and authenticated bindings. Forgetting a report leaves the configuration and Skill in place. The CLI and desktop daemon must use the same configuration directory.

For the same prompt from a terminal, run `agent2ssh integrate prompt both`. Replace `both` with `mcp` or `skill`, add `--lang zh` for Chinese, or add `--with-report` to request reporting. `agent2ssh integrate reports` lists the latest local receipt per client and component. `agent2ssh integrate forget <receipt>` removes that receipt.

### Local projects

Run `agent2ssh local exec --host local:pwsh --cwd . "git status --short"` from a project directory. With MCP, pass the project's absolute path in `cwd`. Open a resident session with a task-specific `reuse_key` to keep directory changes and initialized tools across calls. Use `local_task` for an independent background job and keep its request ID for recovery. [Local execution and resident sessions](skills/agent2ssh/references/local-and-resident.md)

### WebDAV V2 sync and backups

**Preview build.** Use an isolated configuration and a dedicated target until physical cross-device and Windows acceptance is complete. Explicit password clears and deletions propagate on sync. Review pending changes before applying them. If a peer rotates the passphrase during an uncertain write, enter the verified new passphrase for the original target and look up the original operation ID. A verified upload with `plan_stale` requires a fresh preview before applying any local changes.

V2 syncs connections, groups, proxies, supported preferences, snippets, playbooks, profiles and shared memory. The default scope also includes usable connection credentials and exportable managed keys. Each device seals received credentials into its own unlocked vault and confirms SSH host trust locally. Review imported connections, routes and AI access before use. Select behavior settings explicitly when you need them. [Scope and exclusions](docs/webdav-v2/objects.md)

1. Turn off V1 automatic backup on every device that writes to the old target. Keep the V1 cloud objects, their original passphrase, the previous app and a private copy of each stopped installation's configuration directory, including its matching `hosts.json`, `secrets.enc` and managed keys. Upgrade the app and its daemon together. `webdav.dataset.v2` identifies the daemon feature. It is separate from the app build, the V1 CLI marker schema and the local credential-vault format.
2. Open **Settings → Sync & Configuration → WebDAV** and choose V2. Verify which service you are editing, then save the WebDAV collection URL, account and a dedicated path such as `dataset-v2/my-devices/head.a2ssh-v2`. The WebDAV login password, sync passphrase and local vault unlock serve different purposes. Each service saves its target and passwords locally. For a registered service, select it in its management window and use full management access over HTTPS or loopback.
3. On the source device, preview **Join** and verify the target, the scope and the planned changes. To use a V1 archive, first verify a V1 desktop download or select the saved V1 CLI URL, then merge the resulting download into the local installation before publishing to V2. The CLI can use the original paired vault when importing a desktop archive on the source device. Archives with missing material can still bring in non-secret data. Fill missing credentials in the selected service and preview again. Keep the old archives for rollback.
4. On a second device, use its own vault and enter the same V2 target and sync passphrase. Preview and confirm joining the existing dataset. Review each conflict using the choices offered for that item, or defer it and apply independent changes. Run another sync after both devices agree. Check the receipt and that an unchanged round makes no head write. Enable local automatic sync only after confirming the target and scope.

**Backups and recovery.** On macOS and Windows, open **WebDAV V2 → 本机自动备份 → 读取本机历史** for automatic local restore points. Each sync that would publish or change local data first preserves the available local data. The default is 20 distinct consecutive versions per target, adjustable from 1 to 100. Preview a merge or replacement before confirming. Restoring pauses automatic sync on this device and leaves the cloud unchanged. Keep the saved target and local vault available for offline recovery.

**Cloud backups and undo.** Create a versioned backup without changing the sync head. Select a backup ID, download and verify it, then preview a merge using its download ID. To replace a local scope, review the explicit scope and deletions in the replacement preview. For an interrupted request, look up the original operation ID on the same service. Use that ID to undo the latest eligible local application. This undo affects only that installation. To revert an already published change, use a newly reviewed V2 sync. To revert the installation, pause V2, preserve its current configuration, then restore the pre-upgrade copy at its original configuration path and open it with the previous app and helpers. Verify the original V1 target. [CLI commands, rollback and verification](scripts/host-context/README.md#webdav-v2-操作与复验)

## Architecture

- **Native desktop clients.** macOS uses SwiftUI and AppKit. Windows 11 uses WinUI 3 and Win2D. Both use Ghostty VT for terminal state and connect to the same daemon API for SSH and management.
- **Local Rust daemon.** `agent2ssh-daemon` listens on `127.0.0.1:7722` by default. It exposes HTTP for management, WebSocket for interactive terminals, and SSE for approvals and activity. It also serves the browser console at `/console`.
- **Shared Rust core.** The daemon, CLI, MCP server, and Tauri app use the Rust library in `src-tauri/`. It provides embedded SSH via russh, host and credential storage, and execution policy. CLI and MCP routing depends on the operation.
- **Local configuration.** Host profiles, credentials, policy, and audit history use `~/.agent2ssh/` by default. Use a matching config directory and daemon address when running the clients together. [Configuration guide](docs/guides/configuration-guide.md)

[Architecture diagram and request paths](docs/architecture.md#surfaces) · [Daemon API](docs/api.yaml)

## Platform support

The project maintains native clients for Apple Silicon Macs (arm64) and Windows 11 x86-64 (x64). macOS 0.7.0 marks the end of Tauri desktop support. The Tauri sources remain in the repository. No release is planned for this milestone.

**Linux desktop** builds and maintenance are on hold. The project will reconsider Linux desktop support if users want a native Linux client and community members step forward to build and maintain it. SSH connections to Linux hosts are unaffected.

## Build and run

| What to run | How to get it |
| --- | --- |
| **Native macOS 0.7.8** · Apple Silicon | Build the app bundle from the source tree with `apps/macos/scripts/build-app.sh release`. CI verifies the arm64 ZIP and DMG. [macOS build and launch guide](apps/macos/README.md) |
| **Native Windows 0.7.0** · Windows 11 x64 | Extract the CI artifact and run `Agent2SSH-Native-0.7.0-win-x64-Setup.exe`. The per-user installer includes WinUI and the Rust helpers. [Windows installation and build guide](apps/windows/README.md) |
| **Earlier releases** | Find previous Tauri and standalone tool packages in [GitHub Releases](https://github.com/lengyuqu/agent2ssh/releases). Existing installations can continue using the CLI, MCP server and browser console. [Web console guide](docs/guides/web-console-guide.md) |

Download native builds from the Artifacts section of the corresponding GitHub Actions run. Both packages include the CLI, daemon and MCP server from the same Rust source. To build all three command-line binaries from the same checkout, run the following commands from the repository root.

```sh
cargo build --locked --manifest-path src-tauri/Cargo.toml --release --no-default-features --bin agent2ssh --bin agent2ssh-mcp
cargo build --locked --manifest-path src-tauri/Cargo.toml --release --no-default-features --features daemon --bin agent2ssh-daemon
```

The binaries land in `src-tauri/target/release/` by default. Match the MCP binary to the native client's daemon build when testing changes on the main branch.

## Documentation

- [Documentation index](docs/README.md)
- [Daemon API quickstart](docs/guides/daemon-api-quickstart.md)
- [Agent skill](skills/agent2ssh/SKILL.md)
- [Known issues](docs/KNOWN-ISSUES.md)

## License and acknowledgements

Agent2SSH is released under the [Apache License 2.0](LICENSE).

russh provides the SSH transport. RSSH informed the terminal model and several execution and configuration components. Ghostty VT powers the native terminals. The cross-platform desktop app uses Tauri, React, and xterm.js. [russh](https://github.com/warp-tech/russh) · [Ghostty license](apps/macos/LICENSE-Ghostty.txt)
