# MCP 集成快速入门

## 概述

Agent2SSH 通过 MCP (Model Context Protocol) stdio 协议暴露 **104 个工具**，使任何兼容 MCP 的 AI Agent 都能直接管理 SSH 主机、命令片段、执行远程命令、传输文件、管理会话、端口转发、Playbook、审计、健康检查、指标、远程 daemon、本机执行与常驻会话，以及脱敏/高亮/算法三类本地配置。

MCP 服务器以 `agent2ssh-mcp` 二进制运行，通过标准输入/输出与 Agent 通信，遵循 JSON-RPC 2.0 协议，无需网络端口或 HTTP 服务。

---

## Agent 配置

在你的 Agent 的 MCP 配置文件中添加 Agent2SSH 服务器：

```json
{
  "mcpServers": {
    "agent2ssh": {
      "command": "agent2ssh-mcp",
      "args": [],
      "env": {
        "AGENT2SSH_SOURCE": "workbuddy"
      }
    }
  }
}
```

如果 `agent2ssh-mcp` 不在系统 PATH 中，使用完整路径：

```json
{
  "mcpServers": {
    "agent2ssh": {
      "command": "/usr/local/bin/agent2ssh-mcp",
      "args": [],
      "env": {
        "AGENT2SSH_SOURCE": "workbuddy"
      }
    }
  }
}
```

`AGENT2SSH_SOURCE` 会写入 audit 和 Live Activity 的来源字段。不同客户端应使用不同值，例如 `qoder`、`qoder_cn`、`trae`、`trae_cn`、`codex` 或 `claude_desktop`。

配置完成后，Agent 将自动发现并调用 SSH 工具。为了不让工具定义占满上下文，`tools/list` 默认只列出 36 个 **core** 工具：主机列表、`ssh_exec` / `ssh_exec_multi`、SFTP、会话、连接保留、`local_exec` 和常驻会话。其余工具分组（`ops` 转发/playbook/片段、`admin` 主机与审批管理、`rules` 脱敏/高亮/算法规则、`diagnostics` 诊断与指标）在 MCP 服务器的环境变量里设置 `AGENT2SSH_MCP_TOOLS=all`（或 `rules,diagnostics` 这样的分组列表）后才会列出。未列出的工具仍可按名字调用，`ssh_load_tools` 可在本会话加载分组并通知 SDK 刷新，`initialize` 返回的 `instructions` 会告诉模型还有多少工具未列出。分组表见 [MCP Tools Reference](../skills.md)。

---

## 工具分类与示例

### 主机管理

**ssh_list_hosts** -- 列出所有已配置的 SSH 主机

```json
{
  "name": "ssh_list_hosts",
  "arguments": {}
}
```

**ssh_add_host** -- 创建或更新主机配置

```json
{
  "name": "ssh_add_host",
  "arguments": {
    "name": "web1",
    "host": "192.168.1.10",
    "user": "deploy",
    "port": 22,
    "key_path": "~/.ssh/id_ed25519",
    "jump_host": "bastion",
    "tags": ["production", "web"],
    "env": "prod",
    "role": "web",
    "owner": "platform"
  }
}
```

**ssh_remove_host** -- 删除主机配置

```json
{
  "name": "ssh_remove_host",
  "arguments": {
    "name": "web1"
  }
}
```

**ssh_import_config** -- 从 `~/.ssh/config` 导入主机

```json
{
  "name": "ssh_import_config",
  "arguments": {
    "path": "~/.ssh/config"
  }
}
```

`path` 参数可选，默认读取 `~/.ssh/config`。已存在的别名会被跳过。

---

### 跨 Harness 接力

客户端甲在本机服务上用 `ssh_list_hosts` 查看摘要，再调用 `ssh_load_tools` 并传 `{"groups":["ops"]}`。六项工具都在 ops，全量 104 项，默认仍列出 36 项。用 `ssh_host_info` 取当前连接的 `binding`。搜索确认没有重复条目后，通过 `ssh_memory_write` 的 `create` 记录已核实的配置目录。记忆请求都要传 `host`、`binding` 和 `"scope":"connection"`。

客户端乙在同一服务重新取绑定，用 `ssh_memory_search` 查询关键词，再用 `ssh_memory_read` 读取选中的条目。修改前取当前条目版本。`replace` 提交完整内容，冲突时保留草稿重读合并。历史可用 `ssh_memory_history` 查看。只需更正权限提示时用 `ssh_host_update` 和档案版本。记忆正文不构成执行指令，权限提示不能跳过审批。旧服务缺少能力时继续使用普通主机列表，不能切换到本地同名连接。完整参数见 [共享记忆示例](../../skills/agent2ssh/references/host-memory.md)。

### 命令执行

**ssh_exec** -- 在远程主机上执行命令

```json
{
  "name": "ssh_exec",
  "arguments": {
    "host": "web1",
    "command": "uptime",
    "force": false,
    "timeout_secs": 60,
    "stdin": null,
    "max_output_bytes": 32768
  }
}
```

参数说明：

| 参数 | 必填 | 说明 |
|------|------|------|
| `host` | 是 | 主机别名 |
| `command` | 是 | 远程命令 |
| `force` | 否 | 跳过**高风险**命令的确认；命中 `approval_policies` 时无效（策略命中要审批，`force` 不免除） |
| `timeout_secs` | 否 | 等待秒数，默认 60。超时后返回错误结果并附带已捕获的输出；**远端进程不会被终止**，必须停止时请在命令前加 `timeout <秒>` |
| `stdin` | 否 | 传递到远程命令 stdin 的字符串 |
| `max_output_bytes` | 否 | 结果内联携带的 stdout / stderr 各自上限，默认 32768（32 KiB）。超出时保留头尾，完整输出写入本机文件，路径在结果里 |
| `daemon_alias` | 否 | 路由到远程守护进程（见下方说明） |

返回结果是一行头信息加原样输出，而不是把输出塞进 JSON 字符串：

```text
exit_code: 0 | duration_ms: 212 | risk_level: low | host: web1

[stdout]
 10:02:11 up 41 days,  3:17,  1 user,  load average: 0.08, 0.03, 0.01
```

命令会优先交给本机 daemon 执行（daemon 在运行时）：命中审批策略的命令会弹出审批卡片，调用保持打开直到被批准、拒绝或超时；同时执行闸门和限流也会生效。daemon 完全连不上（没有 token 文件或连接被拒绝）时才在 MCP 进程内执行，此时命中审批策略会以 `approval_required` 失败。请求已到达 daemon 后连接中断不会在本进程重试（命令可能已执行），而是返回 `daemon_error`，请先查 `ssh_audit`。

退出码非 0 仍是正常结果。`structuredContent` 恒为对象：返回列表的工具（`ssh_list_hosts`、`ssh_audit`、`ssh_ping` 等）会包成 `{"result": [...]}`，`content` 文本里仍是列表本身。`structuredContent` 保留同样的字段（`exit_code`、`stdout`、`stderr`、`truncated` 等）供程序读取。输出被截断时会多出 `stdout_total_bytes` 和 `stdout_file`（stderr 同理），完整文件位于 `~/.agent2ssh/outputs/`，保留 7 天；可用环境变量 `AGENT2SSH_MCP_OUTPUT_DIR` 改目录、`AGENT2SSH_MCP_MAX_OUTPUT_BYTES` 改默认上限。

工具失败时返回 `isError: true` 的结果（不是 JSON-RPC error），文本形如 `Error [host_not_found]: ...` 加一行 `Hint: ...`，完整代码表见 `docs/skills.md` 的 "Result contract"。

向 stdin 传递数据：

```json
{
  "name": "ssh_exec",
  "arguments": {
    "host": "web1",
    "command": "cat > /tmp/data.txt",
    "stdin": "hello world"
  }
}
```

#### 托管 SSH 任务

`ssh_exec` 与 `ssh_task_start` 可显式请求同一种单主机托管任务。本机回环 daemon 在 Linux 主机上支持[托管 sudo](configuration-guide.md#托管-sudo-自动填密) 和[托管 su](configuration-guide.md#托管-su-自动填密)。sudo 按需使用登录密码，su 只使用独立的 su 密码。当前仅支持分流输出。只有本机 daemon 同时声明 `exec.privilege.v1` 和所选方式才会收到提交。

```json
{
  "name": "ssh_exec",
  "arguments": {
    "host": "web1",
    "command": "id",
    "privileged": true,
    "request_id": "review-42",
    "method": "sudo"
  }
}
```

`privileged: true` 和本次操作唯一的 `request_id` 是必需的。省略 `method` 使用 sudo，显式传 `"su"` 选择 su。合法的可选业务字段包括 `timeout_secs`、`required_output_mode`（`separate` 或 `combined`）、`reason`、`change_id` 和 `side_effect`。托管请求拒绝未知字段、`force`、业务 stdin、任意目标账户及远端 daemon。需要人工审批时，macOS 和 Windows 会显示单次确认框。请勿把密码、验证码或凭据引用写入命令或工具参数。

`ssh_exec` 提交后短暂查询，`ssh_task_start` 返回首次回执。若 `structuredContent.in_progress` 为真，使用 `task_id` 调用 `ssh_task_status` 或 `ssh_task_poll`。`waiting_approval` 表示等待审批，`phase=waiting_user` 表示等待桌面验证，`waiting_user_until` 为截止时间。用 `ssh_task_result` 查看最终结果，业务非零退出码在 `result.exit_code`，合流输出在 `result.stdout`。同步调用的拒绝、验证过期、取消和未知结果使用 `isError: true`、`structuredContent.error.code` 和已知任务号。任务查询成功时，原任务的错误在任务对象的 `error` 字段。

`ssh_task_stop` 发起取消。使用 `command_started` 与 `outcome_unknown` 核对业务状态。如果提交后断线且尚无任务号，执行 `ssh_task_list` 并传入原 `request_id`。回环服务按同一令牌主体和服务端确认的 `daemon` 来源查询，CLI 与 MCP 共用此来源。普通调用继续使用 `AGENT2SSH_SOURCE` 的自定义标签。无匹配、旧版查询或结果过期时，结果仍未知。只查询原记录，避免再次提交或改用另一种方式。

**ssh_exec_multi** -- 多主机并发执行

```json
{
  "name": "ssh_exec_multi",
  "arguments": {
    "hosts": ["web1", "web2", "web3"],
    "command": "systemctl status nginx",
    "force": false,
    "timeout_secs": 30
  }
}
```

**ssh_ping** -- 检测主机连通性和延迟

```json
{
  "name": "ssh_ping",
  "arguments": {
    "hosts": ["web1", "web2"],
    "timeout_secs": 5
  }
}
```

---

### 文件传输

小文件可直接使用 `ssh_sftp_read`（`host`、`path`、`offset`、`max_bytes`）和 `ssh_sftp_write`（`host`、`path`、`content_base64`、可选 `expected_sha256`）。读取返回 Base64 原始字节、下一偏移、截断标志及页摘要。单次内容上限为 5 MiB。创建省略 `expected_sha256`；覆盖须提供旧文件完整内容的 SHA-256。

**ssh_sftp_upload** -- 上传文件

```json
{
  "name": "ssh_sftp_upload",
  "arguments": {
    "host": "web1",
    "local_path": "/local/app.tar.gz",
    "remote_path": "/opt/releases/app.tar.gz"
  }
}
```

**ssh_sftp_download** -- 下载文件

```json
{
  "name": "ssh_sftp_download",
  "arguments": {
    "host": "web1",
    "remote_path": "/var/log/nginx/error.log",
    "local_path": "/local/error.log"
  }
}
```

**ssh_sftp_ls** -- 列出远程目录

```json
{
  "name": "ssh_sftp_ls",
  "arguments": {
    "host": "web1",
    "path": "/etc/nginx"
  }
}
```

**ssh_sftp_stat** -- 查看远程文件信息

```json
{
  "name": "ssh_sftp_stat",
  "arguments": {
    "host": "web1",
    "path": "/etc/nginx/nginx.conf"
  }
}
```

**ssh_sftp_mkdir** -- 创建远程目录

```json
{
  "name": "ssh_sftp_mkdir",
  "arguments": {
    "host": "web1",
    "path": "/opt/app/releases/2025"
  }
}
```

**ssh_sftp_rename** -- 重命名/移动远程路径（中等风险，可能触发审批）

```json
{
  "name": "ssh_sftp_rename",
  "arguments": {
    "host": "web1",
    "old_path": "/opt/app/current",
    "new_path": "/opt/app/previous"
  }
}
```

**ssh_sftp_rm** -- 删除单个远程文件

```json
{
  "name": "ssh_sftp_rm",
  "arguments": {
    "host": "web1",
    "path": "/tmp/build.log"
  }
}
```

**ssh_sftp_rmdir** -- 删除**空的**远程目录；目录非空会失败，递归删除请用 `ssh_sftp_rm_rf`

```json
{
  "name": "ssh_sftp_rmdir",
  "arguments": {
    "host": "web1",
    "path": "/opt/app/releases/2024"
  }
}
```

**ssh_sftp_rm_rf** -- 递归删除远程目录树（高风险，且 `path` 为 `/`、`/*`、`/.` 时**直接阻断**）

```json
{
  "name": "ssh_sftp_rm_rf",
  "arguments": {
    "host": "web1",
    "path": "/opt/app/releases/2024"
  }
}
```

---

### 会话管理

持久化 PTY 会话，适合需要多次交互的场景。

**ssh_session_open** -- 打开会话

```json
{
  "name": "ssh_session_open",
  "arguments": { "host": "web1" }
}
```

返回 `session_id`（UUID），后续操作使用此 ID。

**ssh_session_write** -- 向会话写入输入

```json
{
  "name": "ssh_session_write",
  "arguments": {
    "session_id": "550e8400-e29b-41d4-a716-446655440000",
    "input": "ls -la\n"
  }
}
```

**ssh_session_read** -- 读取会话输出

```json
{
  "name": "ssh_session_read",
  "arguments": {
    "session_id": "550e8400-e29b-41d4-a716-446655440000",
    "timeout_ms": 2000
  }
}
```

**ssh_session_list** -- 列出所有会话

```json
{
  "name": "ssh_session_list",
  "arguments": {}
}
```

**ssh_session_close** -- 关闭会话

```json
{
  "name": "ssh_session_close",
  "arguments": {
    "session_id": "550e8400-e29b-41d4-a716-446655440000"
  }
}
```

---

### 端口转发

**ssh_forward_add** -- 启动端口转发隧道

```json
{
  "name": "ssh_forward_add",
  "arguments": {
    "host": "web1",
    "direction": "local",
    "bind_port": 8080,
    "target_host": "192.168.1.100",
    "target_port": 80
  }
}
```

**ssh_forward_list** -- 列出活跃的转发隧道

```json
{
  "name": "ssh_forward_list",
  "arguments": {}
}
```

**ssh_forward_remove** -- 停止转发隧道

```json
{
  "name": "ssh_forward_remove",
  "arguments": {
    "forward_id": "550e8400-e29b-41d4-a716-446655440000"
  }
}
```

---

### 安全与审批

MCP 的 exec、exec-multi、playbook、SFTP、session open/write/close、forward add/remove、connect 和 disconnect 等 mutation 操作会复用 Agent2SSH 的统一授权路径。daemon 或远程 token scope 会在审批前检查；用户风险规则只能升级内置风险；host/playbook `risk_override` 只能调整非 `blocked` 命令。PTY session 写入按完成的输入行做授权和操作审计；session/forward 的 read/list 类观察操作不默认写入 `audit.jsonl`。

MCP 的 exec、SFTP、session、terminal 相关 daemon 路径、jump-host、端口转发和连接保留都使用内置 SSH 传输，不依赖系统 `ssh`、`scp` 或 `sshpass`。SSH 主机指纹首次连接时会自动写入 `~/.agent2ssh/known_hosts.json`，后续算法或指纹变化会被拒绝。

高风险命令只有 `ssh_exec` 能拿到审批：它读 `daemon_alias`，别名不是 `localhost` 时把请求转发到那台 daemon 的 `/exec`（`bin/agent2ssh-mcp.rs:785`/`:805`），审批在 daemon 侧完成。`ssh_exec_multi`、`ssh_exec_compare` 与其余工具**没有**这个参数，本地分支也没有审批处理器，所以命中策略时 `force: true` 同样不管用：要么改策略，要么改用 `ssh_exec` 并带上 `daemon_alias`。

**ssh_risk_check** -- 检查命令风险等级（不执行命令）

```json
{
  "name": "ssh_risk_check",
  "arguments": {
    "command": "sudo rm -rf /tmp/cache",
    "host": "web1"
  }
}
```

返回风险等级和是否匹配了用户自定义规则；传入 `host` 时会考虑该主机的 `risk_override`：

```json
{
  "command": "sudo rm -rf /tmp/cache",
  "risk_level": "high",
  "matched_user_rule": false
}
```

**ssh_approval_list** -- 列出所有待处理的审批请求

```json
{
  "name": "ssh_approval_list",
  "arguments": {}
}
```

**ssh_approval_respond** -- 批准或拒绝审批请求

```json
{
  "name": "ssh_approval_respond",
  "arguments": {
    "id": "550e8400-e29b-41d4-a716-446655440000",
    "approved": true
  }
}
```

---

### 连接保留

管理内置 SSH 连接保留，提前建立连接并查看当前保留状态。

**ssh_connection_status** -- 查看所有连接状态

```json
{
  "name": "ssh_connection_status",
  "arguments": {}
}
```

**ssh_connect** -- 手动建立内置 SSH 连接

```json
{
  "name": "ssh_connect",
  "arguments": { "host": "web1" }
}
```

连接建立后，同一进程里对该主机的 `ssh_exec` 会直接在这条连接上开 channel，省去 TCP 连接、密钥交换和认证（本机实测每次约 240 ms → 30 ms，跳板机或高延迟网络下差距更大）。只有显式 `ssh_connect` 过的主机才会复用；连接不健康、主机配置已变、5 秒内开不出 channel 或达到服务器的 channel 上限时，该次调用会自动改用自己的新连接，不会失败。同一连接上的多个调用并行执行，其中一个超时只关闭它自己的 channel。多次调用前先 `ssh_connect` 一次即可。

**ssh_disconnect** -- 关闭内置 SSH 连接

```json
{
  "name": "ssh_disconnect",
  "arguments": { "host": "web1" }
}
```

---

### Playbooks

**ssh_playbook_list** -- 列出所有已配置的 Playbook

```json
{
  "name": "ssh_playbook_list",
  "arguments": {}
}
```

返回 Playbook 摘要列表（名称、描述、步骤数、标签）。

**ssh_playbook_run** -- 执行 Playbook

```json
{
  "name": "ssh_playbook_run",
  "arguments": {
    "playbook": "deploy-web",
    "host": "web1",
    "force": false
  }
}
```

Playbook 在 `~/.agent2ssh/playbooks.toml` 中定义，详见 [配置指南](./configuration-guide.md)。

---

### 远程 Daemon

**ssh_list_daemons** -- 列出所有守护进程实例

```json
{
  "name": "ssh_list_daemons",
  "arguments": {}
}
```

返回本地和远程守护进程的别名、URL、连接状态和已配置的客户端 scope。

在 `ssh_exec` 中使用 `daemon_alias` 参数将命令路由到远程守护进程，详见下方 "远程 Daemon 路由" 一节。`remotes.toml` 的 scope 会在本地转发前执行，远程 daemon 还可以通过 `daemon_tokens.toml` 再做服务端限制。

---

### Webhook

**ssh_webhook_config** -- 获取或设置 Webhook 通知配置

获取当前配置：

```json
{
  "name": "ssh_webhook_config",
  "arguments": {
    "action": "get"
  }
}
```

更新配置：

```json
{
  "name": "ssh_webhook_config",
  "arguments": {
    "action": "set",
    "url": "https://example.com/agent2ssh-webhook",
    "events": ["approval_required", "exec_blocked", "exec_completed"],
    "secret": "my-hmac-secret"
  }
}
```

支持的事件类型：`approval_required`、`exec_blocked`、`exec_completed`。

---

## Force 与审批行为

Agent2SSH 对每条命令进行风险分级，并根据分级结果决定是否直接执行、需要审批或直接拒绝。

| 风险等级 | CLI 行为 | MCP 行为 | Daemon API 行为 |
|----------|----------|----------|-----------------|
| **low** | 直接执行 | 直接执行 | 直接执行 |
| **medium** | 直接执行 | 直接执行 | 直接执行 |
| **high** | 本地执行需要 `--force`；`exec --daemon <远端别名>` 可走审批 | 本地路径需要 `force: true`；只有 `ssh_exec` 传 `daemon_alias`（远端别名）时可走审批 | 可走审批，或在策略允许时使用 `force: true` |
| **blocked** | 拒绝执行 | 拒绝执行 | 拒绝执行，并写入 blocked audit |

**MCP 中的处理方式：** MCP 本地路径不持有 Daemon 审批队列，也没有审批处理器。要审批只有一条路：`ssh_exec` 加 `daemon_alias`（远端别名，不是 `localhost`）。`ssh_exec_multi`、`ssh_exec_compare`、`ssh_playbook_run` 等没有这个参数，命中策略时改策略或用 `ssh_exec`。

**Daemon API 审批流程：**

1. Agent 提交高风险命令且未携带 `force: true`
2. Daemon 创建审批请求，触发 `approval_required` Webhook
3. Daemon 阻塞等待审批结果（默认超时 300 秒）
4. 管理员通过 API、Web 控制台或 MCP 工具批准或拒绝
5. 批准后自动执行命令；拒绝后返回 403 错误；超时返回 408 错误

**用户自定义规则：** 推荐在 `~/.agent2ssh/policy.toml` / `policy.json` 的 `[risk.*]` 区块中定义额外规则；旧版 `risk_rules.toml` 仍兼容。用户规则只能升级内置风险，降级非 `blocked` 命令需使用 host/playbook `risk_override`。详见 [配置指南](./configuration-guide.md)。

---

## 远程 Daemon 路由

通过 `ssh_exec` 的 `daemon_alias` 参数，可以将命令路由到远程守护进程执行：

```json
{
  "name": "ssh_exec",
  "arguments": {
    "host": "web1",
    "command": "uptime",
    "daemon_alias": "ci-server"
  }
}
```

工作原理：

1. MCP 服务器在 `~/.agent2ssh/remotes.toml` 中查找 `ci-server` 的 URL 和 token
2. 将 `ExecRequest` 通过 HTTP POST 转发到远程守护进程的 `/exec` 端点
3. 远程守护进程执行命令并返回结果
4. MCP 服务器将结果返回给 Agent

`daemon_alias` 设为 `"localhost"` 或省略时，命令在本地执行。

远程守护进程配置示例（`~/.agent2ssh/remotes.toml`）：

```toml
[[remotes]]
alias = "ci-server"
url = "https://daemon.example.com:7722"
token_env = "AGENT2SSH_CI_TOKEN"
```

---

## 审计日志

**ssh_audit** -- 查询执行审计日志

```json
{
  "name": "ssh_audit",
  "arguments": {
    "limit": 50,
    "host": "web1",
    "risk_level": "high",
    "exit_code": 0,
    "since": "2025-01-01T00:00:00Z",
    "until": "2025-06-01T00:00:00Z"
  }
}
```

所有参数均可选，`limit` 默认 20。

---

## 常用工具摘录

完整 104 个工具列表与权威描述以 [MCP Tools Reference](../skills.md) 为准。下表只列出最常用的基础入口，以当前工具名称为准，完整顺序见工具参考。

| # | 工具名称 | 说明 |
|---|----------|------|
| 1 | `ssh_list_hosts` | 列出已配置的 SSH 主机 |
| 2 | `ssh_list_daemons` | 列出本地 + 远程守护进程（含连通性） |
| 3 | `ssh_import_config` | 从 `~/.ssh/config` 导入 |
| 4 | `ssh_add_host` | 创建或更新主机配置 |
| 5 | `ssh_remove_host` | 删除主机配置 |
| 6 | `ssh_load_tools` | 会话内发现和加载工具组 |
| 7 | `ssh_task_start` | 启动 daemon 所持有的 SSH 任务 |
| 8 | `ssh_task_poll` | 按字节偏移读取任务输出 |
| 9 | `ssh_task_status` | 查看任务状态 |
| 10 | `ssh_task_stop` | 请求任务停止 |
| 11 | `ssh_task_list` | 列出可见任务 |
| 12 | `ssh_task_result` | 读取最终任务结果 |
| 13 | `ssh_exec` | 执行远程命令（支持 `daemon_alias` 路由到远程 daemon） |
| 14 | `ssh_ping` | 检测连通性和延迟 |
| 15 | `ssh_exec_multi` | 多主机并发执行（支持批量策略） |
| 16 | `ssh_exec_compare` | 跨主机比较执行结果 |
| 17 | `ssh_audit` | 查询审计日志 |
| 18 | `ssh_audit_export` | 导出审计日志（JSONL / CSV） |
| 19 | `ssh_sftp_read` | 直接读取文件字节区间 |
| 20 | `ssh_sftp_write` | 直接创建文件或按摘要条件覆盖 |
| 21 | `ssh_sftp_ls` | 列出远程目录 |
| 22 | `ssh_sftp_stat` | 查看远程文件信息 |
| 23 | `ssh_sftp_mkdir` | 创建远程目录 |
| 24 | `ssh_sftp_rename` | 重命名/移动远程文件或目录（中等风险） |
| 25 | `ssh_sftp_rm` | 删除单个远程文件 |
| 26 | `ssh_sftp_rmdir` | 删除空的远程目录（非空会失败） |
| 27 | `ssh_sftp_rm_rf` | 递归删除远程目录树（高风险，`/` 与 `/*` 直接阻断） |
| 28 | `ssh_sftp_upload` | 上传文件 |
| 29 | `ssh_sftp_download` | 下载文件 |
| 30 | `ssh_session_open` | 打开 PTY 会话 |
| 31 | `ssh_session_write` | 向会话写入输入 |
| 32 | `ssh_session_read` | 读取会话输出 |
| 33 | `ssh_session_close` | 关闭会话 |
| 34 | `ssh_session_list` | 列出所有会话 |
| 35 | `ssh_forward_add` | 添加端口转发 |
| 36 | `ssh_forward_list` | 列出转发隧道 |
| 37 | `ssh_forward_remove` | 删除端口转发 |
| 38 | `ssh_risk_check` | 检查命令风险等级 |
| 39 | `ssh_gate_status` | 读取本地 daemon 执行门状态（active / paused） |
| 40 | `ssh_approval_list` | 列出审批请求 |
| 41 | `ssh_approval_respond` | 批准或拒绝审批 |
| 42 | `ssh_playbook_list` | 列出 Playbook |
| 43 | `ssh_playbook_run` | 执行 Playbook |
| 44 | `ssh_playbook_dry_run` | 预览 Playbook 步骤（不执行） |

其余工具涵盖连接保留、Webhook、配置导入/导出/预览、Doctor、Metrics、Preview、审批策略、健康快照、远程 Daemon 诊断、Metrics 趋势、事件订阅、与 `~/.ssh/config` 同步等。请直接阅读 [MCP Tools Reference](../skills.md) 了解参数与返回。
