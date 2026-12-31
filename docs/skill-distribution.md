# Skill 分发指南

本文档描述 Agent2SSH 作为 MCP (Model Context Protocol) skill 的使用方式、安装前提、版本管理以及安全建议。

---

## Skill 概述

Agent2SSH 以 `agent2ssh-mcp` 二进制形式暴露 MCP stdio 服务器，将 SSH 操作能力（主机管理、命令片段、命令执行、SFTP、会话、端口转发、Playbook、审计、审批、健康检查、指标、execution gate、remote daemon、本地执行与常驻会话，以及脱敏/高亮/算法三类本地配置）封装为 104 个 MCP 工具，供任何支持 MCP 协议的 AI 客户端（Claude Desktop、Cursor、Codex 等）直接调用。

**工作原理**：

1. AI 客户端通过 stdio 启动 `agent2ssh-mcp` 进程
2. 客户端发送 JSON-RPC 请求调用工具
3. `agent2ssh-mcp` 执行本地 SSH 操作并返回结果

无需额外服务器——MCP server 与 AI 客户端运行在同一台机器上。

除 MCP 工具外，仓库还内置一份标准 **Agent Skill**，为 agent 提供 CLI/MCP 的使用惯例（风险分级、审批流、`--force` 语义、常见工作流）。它由入口文件 `skills/agent2ssh/SKILL.md`（带 `name`/`description`/`version` frontmatter，约 7.5 KB，只放"始终适用的规则"、按任务索引的"读哪个文件"表、风险分级和速查表）加 `skills/agent2ssh/references/*.md`（每个领域的细节：命令执行、主机与凭据、文件/会话/转发、本机执行与常驻会话、审计与规则配置、工作流）组成。技能触发时只加载入口文件，agent 按任务只读需要的那一个 reference，所以只用入口文件时的上下文成本约为拆分前（单文件约 20 KB）的三分之一，再读一个 reference 约一半。全部文件随二进制一起编译内嵌（`integrate::EMBEDDED_SKILL_FILES`），整体安装、更新、卸载，可通过以下任一方式安装：

> 安装与卸载的规则：`install` 写入全部文件（含 `references/`）；`status` 在版本不同**或缺少任一内嵌文件**时报告可更新（不比较内容，所以手改过且版本未变的技能不会被反复提示覆盖）；`uninstall` 只删除本版本安装的那些文件，`references/` 与技能目录在被清空后才删除，用户放进去的文件一概保留。改动技能的任何一个文件都要同时提升 `SKILL.md` frontmatter 的 `version:`。

```bash
# CLI：安装 / 查看状态 / 卸载（默认目录 ~/.claude/skills/agent2ssh，可用 --dir 覆盖）
agent2ssh integrate skill install
agent2ssh integrate skill status
agent2ssh integrate skill uninstall

# MCP 客户端注册也有对应的一条命令：
agent2ssh integrate list
agent2ssh integrate add claude_code   # 或 claude_desktop / cursor / codex / dsh / trae / trae_cn / qoder / qoder_cn / windsurf / agy 等
```

桌面端 **MCP/CLI 面板**按当前系统的安装位置探测客户端：MCP 页注册 `agent2ssh-mcp`，Skills + CLI 页把同一份 skill 装进每家 harness 自己的 skill 目录（Claude Code、Codex、Cursor、CodeBuddy、WorkBuddy、Qoder、Qoder CN、Trae、Trae CN、Antigravity、DeepSeek Harness）。每个客户端都先用本机已经存在的 MCP 文件和 skill 目录；Windows、macOS、Linux 的默认位置不同，旧布局只在那份文件还在时继续沿用。DeepSeek Harness（DSH）的 MCP 注册写在 `$DSH_HOME/cordis.patch.yml`（默认 `~/.dsh/cordis.patch.yml`）的受管块里，Skill 安装到 `$DSH_HOME/skills/agent2ssh`。CLI 的 `integrate skill` 仍默认写 `~/.claude/skills/agent2ssh`，可用 `--dir` 覆盖。

---

## 安装前提

### 方式一：预编译二进制（推荐）

从 [GitHub Releases](https://github.com/lengyuqu/agent2ssh/releases) 下载对应平台的二进制文件：

| 平台 | 文件名 |
|------|--------|
| macOS (Apple Silicon) | `agent2ssh-mcp` (aarch64-apple-darwin) |
| Linux (x86_64) | `agent2ssh-mcp` (x86_64-unknown-linux-gnu) |
| Windows (x86_64) | `agent2ssh-mcp.exe` (x86_64-pc-windows-msvc) |

下载后将二进制放入系统 PATH 中，例如：

```bash
# macOS / Linux
sudo mv agent2ssh-mcp /usr/local/bin/
chmod +x /usr/local/bin/agent2ssh-mcp

# Homebrew
brew install agent2ssh
```

### 方式二：从源码编译

需要 Rust 1.70+ 工具链：

```bash
cargo install --path src-tauri --bin agent2ssh-mcp --no-default-features
```

### 验证安装

```bash
agent2ssh-mcp --version
# 或手动测试 stdio 通信
echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}' | agent2ssh-mcp
```

---

## 版本匹配

CLI、MCP server 和 daemon 共用 Rust 包版本。原生应用使用独立的[版本号](RELEASE.md)，请按随包工具的版本核对 Skill。

| Skill 版本 | Agent2SSH 版本 | 兼容性 |
|-----------|---------------|--------|
| 0.1.x | 0.1.x | 完全兼容 |
| 0.2.x | 0.2.x | 完全兼容 |

**建议**：始终保持 MCP server 与 CLI/daemon 版本一致。工具集在次版本（minor）之间向后兼容，补丁版本（patch）之间完全兼容。

---

## 最小权限建议

在授予 AI 客户端 Agent2SSH 访问权限时，需了解不同工具的副作用范围。完整 104 个工具定义见 [MCP Tools Reference](skills.md)，以下按风险级别分类：

### 只读类（Read-only）

安全级别高，不会触发任何变更，可放心授予 AI 客户端。

```
ssh_list_hosts          ssh_list_daemons
ssh_host_info           ssh_memory_read
ssh_memory_search       ssh_memory_history
ssh_ping                ssh_audit
ssh_audit_export        ssh_sftp_ls
ssh_sftp_read
ssh_task_poll ssh_task_status ssh_task_list ssh_task_result
ssh_sftp_stat           ssh_session_list
ssh_session_read        ssh_forward_list
ssh_risk_check          ssh_approval_list
ssh_approval_policies_list  ssh_approval_check
ssh_connection_status   ssh_playbook_list
ssh_playbook_dry_run    ssh_config_export
ssh_config_import_preview   ssh_webhook_config (get)
ssh_doctor              ssh_metrics
ssh_metrics_trend       ssh_preview_exec
ssh_gate_status
ssh_daemon_diagnose     ssh_daemon_version_check
ssh_daemons_view        ssh_events_subscribe
ssh_sync_diff
ssh_snippet_list ssh_session_usage ssh_playbook_status
ssh_redact_rule_list    ssh_highlight_rule_list
ssh_algo_prefs_get
```

### 写入类（Write/Mutate）

会产生副作用，建议配合统一 `policy.toml` / `policy.json`、execution gate、执行限额和审批流程使用。

```
ssh_exec                ssh_exec_multi
ssh_exec_compare        ssh_session_open
ssh_session_write       ssh_session_close
ssh_sftp_upload         ssh_sftp_download
ssh_sftp_write
ssh_load_tools ssh_task_start ssh_task_stop
ssh_sftp_mkdir          ssh_forward_add
ssh_sftp_rename         ssh_sftp_rm
ssh_sftp_rmdir          ssh_sftp_rm_rf
ssh_forward_remove      ssh_add_host
ssh_host_update         ssh_memory_write
ssh_remove_host         ssh_import_config
ssh_connect             ssh_disconnect
ssh_approval_respond    ssh_playbook_run
ssh_webhook_config (set)  ssh_config_import
ssh_snippet_save         ssh_snippet_delete
ssh_snippet_run          ssh_playbook_save ssh_playbook_delete
ssh_sftp_file ssh_sftp_chmod ssh_sftp_batch            ssh_forward_control
ssh_transfer             ssh_task_start_multi
ssh_redact_rule_add      ssh_redact_rule_update
ssh_redact_rule_remove   ssh_redact_rule_reset
ssh_highlight_rule_add   ssh_highlight_rule_update
ssh_highlight_rule_remove  ssh_highlight_rule_reset
ssh_algo_prefs_set       ssh_algo_prefs_clear
ssh_health_snapshot      ssh_sync_export
local_exec              resident_session_open
resident_session_exec   resident_session_close
```

`local_exec` 与三个 `resident_session_*` 工具只能经 daemon 使用：daemon 才是能对高风险命令弹出审批的一方，没有 daemon 时调用会直接失败并提示要启动什么，而不是退化成进程内的弱路径。

`ssh_redact_rule_remove` 与 `ssh_highlight_rule_remove` 另外要求 `force: true`：删除一条脱敏规则会让该类机密不再出现在此后所有的审计记录、Webhook 通知、Playbook 结果和诊断导出中；删除一条高亮规则不会隐藏任何本应用写出的内容，但仍要求确认，以免拼错的关键字悄悄删掉一条本想保留的规则。缺少 `force` 的调用会被拒绝且不产生任何变更，`..._reset` 可恢复内置集合。三个规则库的写入都会落到 `~/.agent2ssh` 下的私有文件（`0600`）。

---

## 更新策略

### 检测新版本

```bash
# 查看当前版本
agent2ssh-mcp --version

# 通过 CLI 检查更新（如果已安装）
agent2ssh --version
```

### Homebrew 更新

```bash
brew update
brew upgrade agent2ssh
```

### 手动更新

1. 从 [GitHub Releases](https://github.com/lengyuqu/agent2ssh/releases) 下载最新版本
2. 替换旧的二进制文件
3. 重启 AI 客户端（MCP server 会在下次调用时重新启动）

### 自动更新建议

对于团队部署，建议使用版本锁定策略：

```toml
# 在 CI/CD 中固定版本
[agent2ssh]
version = "=0.3.0"
```

### 变更日志

每次版本更新的详细变更记录见 [CHANGELOG.md](../CHANGELOG.md)。

---

## 安全建议

1. **最小权限原则**：如果 AI 客户端仅需查询信息，可在 `policy.toml` 中将写入类命令或操作模式设为 `blocked`
2. **审批流程**：daemon 路由可以为高风险命令创建审批请求（MCP 侧只有 `ssh_exec` 传 `daemon_alias` 时才走这条）；本地 MCP 路径没有审批处理器时会失败关闭
3. **风险规则**：通过 `policy.toml` / `policy.json` 自定义哪些命令需要额外确认；旧版 `risk_rules.toml` 仅作为兼容入口，且用户规则只能升级内置风险
4. **Per-Host 覆盖**：为生产环境主机设置更严格的风险等级，或在可信沙箱中降低非 `blocked` 命令风险
5. **审计日志**：所有命令执行均记录在 `~/.agent2ssh/audit.jsonl` 中
6. **密钥安全**：`TeamConfigExport` 自动剥离 SSH 密钥路径，可安全分享
