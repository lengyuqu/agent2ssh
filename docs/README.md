# Agent2SSH documentation

The product README is available in two languages. This index, the architecture note, the MCP tool reference, and the daemon API contract are in English. The operator guides under `guides/` are in Chinese. [English README](../README.md) · [简体中文 README](../README-zh_CN.md)

This tree keeps documents that describe the current product. Completed plans, design proposals, regression logs, and investigation evidence are not kept here; git history still has them. Open limits live in [KNOWN-ISSUES.md](KNOWN-ISSUES.md).

## Start here

- [Help overview](guides/help.md) — native client areas, common commands, safety notes
- [CLI quickstart](guides/cli-quickstart.md)
- [MCP quickstart](guides/mcp-quickstart.md)
- [10-minute external setup](guides/external-user-10min.md)
- [Web console](guides/web-console-guide.md)
- [Daemon API quickstart](guides/daemon-api-quickstart.md)

## Reference

- [Native workbench interaction contract (中文)](../apps/WORKBENCH.md)

- [Configuration guide](guides/configuration-guide.md) — `~/.agent2ssh/` layout and fields
- [Daemon identity and safe stop](guides/daemon-identity.md) — instance records, the stop path each platform actually takes, refusal and recovery rules
- [MCP client templates](guides/mcp-client-templates.md)
- [Architecture](architecture.md) — components, safety model, transport matrix, control plane
- [MCP tools](skills.md) — the 104 tools; `tools/list` offers the 36 `core` tools unless `AGENT2SSH_MCP_TOOLS=all`
- [Skill distribution](skill-distribution.md) — install, update, and uninstall the bundled Agent Skill
- [API contract](api.yaml) — daemon HTTP and WebSocket. A new daemon route and its `paths:` entry land together
- WebDAV V2 development contracts · [Protocol](webdav-v2/protocol.md) · [Object mapping](webdav-v2/objects.md) · [Local storage](webdav-v2/storage.md). The daemon does not yet advertise V2.
- [Known issues](KNOWN-ISSUES.md) — current limits and unverified ranges
- [Native builds](RELEASE.md) — client versions, CI artifacts and verification
- Windows WinUI development notes · [Round 1](windows-winui-polish.md) · [Round 2](windows-winui-polish-round2.md) · [Round 3](windows-winui-polish-round3.md)
- [Branch protection](guides/branch-protection.md) — direct-to-`main` rules on GitHub

## 简体中文

索引以英文为准。日常操作说明在 `guides/`，是中文。当前限制见 [KNOWN-ISSUES.md](KNOWN-ISSUES.md)。已完成的计划和调查记录不在仓库里，需要时从 git 历史取出。
