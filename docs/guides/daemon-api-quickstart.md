# Daemon API 快速入门

Agent2SSH Daemon 提供本地 HTTP API 和 WebSocket 接口，允许通过 REST 调用所有 SSH 操作。守护进程默认监听 `127.0.0.1:7722`（`AGENT2SSH_DAEMON_ADDR` 可改，下文示例都用默认地址），使用 Bearer Token 认证。

---

## 启动与认证

### 启动守护进程

```bash
agent2ssh daemon start
```

验证运行状态：

```bash
agent2ssh daemon status
```

### 获取认证令牌

守护进程使用 Bearer Token 认证，令牌存储在 `~/.agent2ssh/daemon.token`：

```bash
TOKEN=$(cat ~/.agent2ssh/daemon.token)
AUTH="Authorization: Bearer $TOKEN"
```

后续所有 curl 示例中均使用 `$AUTH` 变量。`/health` 端点无需认证。

### Scoped Token

默认 `daemon.token` 是 unrestricted admin token。需要给 CI、远程 agent 或只读巡检客户端发放最小权限时，在 `~/.agent2ssh/daemon_tokens.toml` 中添加 scoped token：

```toml
[[tokens]]
name = "prod-readonly"
token_env = "AGENT2SSH_PROD_READONLY_TOKEN"

[tokens.scope]
allowed_hosts = ["prod-web-1"]
allowed_tags = ["production"]
allowed_commands = ["uptime", "df *", "journalctl -n *"]
denied_commands = ["rm *", "sudo *"]
```

客户端仍然使用同一个 `Authorization: Bearer <token>` 请求头。scope 会在审批前执行，拒绝项不会进入审批队列。

Scoped token 只适用于按主机绑定的 ping、执行、SFTP、session、forward、connection
和 playbook 操作；主机、审计、健康、连接、session、forward、approval 列表会按
allowed hosts/tags 过滤。修改 gate、主机、策略、脱敏/高亮、算法、审批、webhook、
团队配置、健康快照或 SSH 配置导出等全局控制面能力，以及读取审计导出、趋势、
事件流、待处理 OTP prompt、SSH sync diff 时，必须使用 unrestricted admin token。

`daemon_tokens.toml` 存在但解析失败时，`auth_middleware` 对**任何非 admin token** 一律返回 500，一次 handler 都不进——`/approvals/{id}/approve` 的 500 描述把这件事写全了。admin token 在加载 scoped token 之前就已放行，所以它照旧可用；排障时先看 500 的 body 里有没有 `failed to load scoped daemon tokens`，再看是不是 `daemon_tokens.toml` 的语法问题。

---

## 端点总览

下表覆盖 daemon 的全部 **107 个 operation**。三个数不要混用：API operation **107** 个；加上 `GET /`（重定向到 `/console`）与 `GET /console` 这两条非 API operation，一共注册 **109 个 operation**，落在 **94 条路径**上（也就是 94 次 `.route(...)` 调用）。`GET /` 用的是内联闭包而不是命名 handler，凡是按 handler 名扫描路由表的脚本都会漏掉它、数出 108 个 entry（本流程的扫描脚本就漏过一次）。新增路由时必须同步这张表：`api_yaml_documents_every_daemon_route` 只核对 `docs/api.yaml`，`the_console_route_mounts_one_named_handler` 只钉 `/console` 那一条挂载——这张表本身仍然没有断言。

| 方法 | 路径 | 说明 |
|------|------|------|
| GET | `/health` | 健康检查（无需认证） |
| GET | `/metrics` | 基础指标（无需认证） |
| GET | `/metrics/trend` | 执行指标趋势 |
| GET | `/hosts` | 列出主机 |
| POST | `/hosts` | 添加主机 |
| POST | `/hosts/import` | 导入 SSH 配置 |
| DELETE | `/hosts/:name` | 删除主机 |
| GET | `/hosts/:name/policy` | 汇总该主机适用的授权策略 |
| POST | `/ping` | 检测连通性 |
| POST | `/exec` | 执行命令 |
| POST | `/exec-multi` | 多主机并发执行 |
| POST | `/exec/compare` | 多主机执行结果对比 |
| POST | `/exec/preview` | 执行预览（不实际执行） |
| GET | `/exec/stream` | WebSocket 流式执行 |
| POST | `/local-exec` | 在 daemon 所在机器上执行命令（本地环境） |
| GET | `/terminal` | WebSocket 交互式终端 |
| POST | `/terminal/broadcast/preview` | 预览多终端广播的逐目标风险与审批要求 |
| POST | `/terminal/broadcast` | 全部授权后向已连接终端广播并执行单条命令 |
| GET | `/recordings/config` | 获取终端录制开关 |
| PUT | `/recordings/config` | 更新终端录制开关（仅影响新会话） |
| GET | `/recordings` | 列出本地终端录制 |
| GET | `/recordings/:id` | 读取 asciicast v2 录制 |
| DELETE | `/recordings/:id` | 删除录制并写审计；必须带 `?confirm=delete`，缺了回 400 |
| GET | `/gate` | 查询全局执行 gate |
| POST | `/gate/pause` | 暂停 daemon 执行 |
| POST | `/gate/resume` | 恢复执行 |
| GET | `/audit` | 查询审计日志 |
| GET | `/audit/export` | 导出审计日志（JSONL/CSV） |
| POST | `/sftp/upload` | 上传文件 |
| POST | `/sftp/download` | 下载文件 |
| POST | `/sftp/ls` | 列出远程目录 |
| POST | `/sftp/stat` | 查看远程文件信息 |
| POST | `/sftp/mkdir` | 创建远程目录 |
| POST | `/sftp/rename` | 重命名或移动远程文件/目录 |
| POST | `/sftp/rm` | 删除单个远程文件 |
| POST | `/sftp/rmdir` | 删除空的远程目录 |
| POST | `/sftp/rm-rf` | 递归删除远程目录树 |
| POST | `/sftp/rm-rf/authorize` | 为桌面端执行授权一次递归删除 |
| POST | `/sessions` | 打开会话 |
| GET | `/sessions` | 列出会话 |
| POST | `/sessions/:id/write` | 写入会话 |
| GET | `/sessions/:id/read` | 读取会话 |
| DELETE | `/sessions/:id` | 关闭会话 |
| POST | `/resident-sessions` | 打开常驻会话（本地终端环境） |
| GET | `/resident-sessions` | 列出常驻会话 |
| POST | `/resident-sessions/:id/exec` | 在常驻会话内执行一条命令 |
| GET | `/resident-sessions/:id` | 读取常驻会话（含缓冲输出） |
| DELETE | `/resident-sessions/:id` | 关闭常驻会话并结束其 shell |
| POST | `/forwards` | 添加端口转发 |
| GET | `/forwards` | 列出转发 |
| DELETE | `/forwards/:id` | 删除转发 |
| POST | `/forwards/multi` | 一次给同一主机批量添加多条转发 |
| POST | `/forwards/:id/start` | 启动已停止的转发 |
| POST | `/forwards/:id/stop` | 停止转发但保留记录 |
| GET | `/snippets` | 列出命令片段 |
| POST | `/snippets` | 创建或覆盖命令片段（按名字） |
| DELETE | `/snippets/:name` | 删除命令片段 |
| GET | `/approvals` | 列出审批请求 |
| POST | `/approvals/:id/approve` | 批准审批 |
| POST | `/approvals/:id/reject` | 拒绝审批 |
| POST | `/approval/:id/respond` | 通用审批响应 |
| GET | `/approval/policies` | 列出审批策略 |
| PUT | `/approval/policies` | 更新审批策略 |
| POST | `/approval/check` | 检查是否需要审批 |
| POST | `/risk/check` | 风险检查 |
| GET | `/connections` | 连接状态 |
| POST | `/connections/:host/connect` | 建立连接 |
| POST | `/connections/:host/disconnect` | 关闭连接 |
| GET | `/playbooks` | 列出 Playbook |
| POST | `/playbooks/run` | 执行 Playbook |
| POST | `/playbooks/:name/dry-run` | 预览 Playbook |
| GET | `/redact/rules` | 列出脱敏规则 |
| POST | `/redact/rules` | 新增脱敏规则 |
| POST | `/redact/rules/update` | 按 pattern 替换脱敏规则 |
| POST | `/redact/rules/delete` | 删除脱敏规则 |
| POST | `/redact/rules/reset` | 恢复内置脱敏规则 |
| GET | `/highlight/rules` | 列出终端高亮规则 |
| POST | `/highlight/rules` | 新增高亮规则 |
| POST | `/highlight/rules/update` | 按 keyword 替换高亮规则 |
| POST | `/highlight/rules/delete` | 删除高亮规则 |
| POST | `/highlight/rules/reset` | 恢复内置高亮规则 |
| GET | `/algo/prefs` | 查看当前生效的算法偏好 |
| PUT | `/algo/prefs` | 整体替换算法偏好 |
| DELETE | `/algo/prefs` | 丢弃算法偏好覆盖，回到内置默认 |
| POST | `/containers/start-service` | 启动本地容器运行时的后台服务 |
| GET | `/daemons` | 列出守护进程 |
| GET | `/daemons/view` | 守护进程统一视图 |
| POST | `/daemons/:alias/exec` | 代理执行 |
| GET | `/diagnostics` | 全部诊断 |
| GET | `/diagnostics/:alias` | 远程守护进程诊断 |
| GET | `/version-check/:alias` | 远程守护进程版本检查 |
| GET | `/config/export` | 导出团队配置 |
| POST | `/config/import` | 导入团队配置 |
| POST | `/config/import/preview` | 预览团队配置导入 |
| GET | `/health-snapshot` | 主机健康快照 |
| POST | `/health-snapshot` | 收集主机健康快照 |
| GET | `/secrets/status` | 查看 daemon 中的凭据库状态，要求管理令牌 |
| POST | `/secrets/unlock` | 显式初始化或解锁凭据库，要求管理令牌 |
| GET | `/prompts/pending` | 列出等待回答的 prompt |
| POST | `/prompts/respond` | 回答一个待处理 prompt |
| GET | `/webhook/config` | 获取 Webhook 配置与修订标识 |
| PUT | `/webhook/config` | 更新 Webhook 配置 |
| POST | `/webhook/test` | 发送一次按修订确认的合成测试投递（`webhook.test`） |
| GET | `/webhook/status` | 查询最近测试与真实业务投递结果（`webhook.status`） |
| GET | `/events/stream` | SSE 实时事件流 |
| GET | `/webdav/v2/status` | 查看已绑定实例的多端同步状态 |
| GET | `/ssh-sync/diff` | 与 `~/.ssh/config` 对比 |
| POST | `/ssh-sync/export` | 导出到 SSH 配置文件 |
| POST | `/shutdown` | 停止 daemon |
| GET | `/console` | Web 控制台 |

---

## 终端录制与回放

录制默认关闭，并可能包含密码或令牌。所有录制 API 仅接受 unrestricted admin
token，scoped token 会被拒绝。启用后只录制新建的 `/terminal` 会话：

```bash
curl -X PUT -H "$AUTH" -H 'Content-Type: application/json' \
  -d '{"enabled":true}' http://127.0.0.1:7722/recordings/config
curl -H "$AUTH" http://127.0.0.1:7722/recordings
```

录制以 asciicast v2 JSONL 返回。删除必须携带精确的 `confirm=delete`，否则请求
被拒绝；成功删除会写入安全审计：

```bash
curl -X DELETE -H "$AUTH" \
  'http://127.0.0.1:7722/recordings/00000000-0000-4000-8000-000000000000?confirm=delete'
```

录制仅存储在 `~/.agent2ssh/recordings/`，不会同步到 WebDAV。

---

## Health

健康检查无需认证：

```bash
curl http://127.0.0.1:7722/health
```

响应：

```json
{"ok": true}
```

---

## Hosts

### 列出所有主机

```bash
curl -H "$AUTH" http://127.0.0.1:7722/hosts
```

### 添加或整条替换主机

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "web1",
    "host": "192.168.1.10",
    "user": "deploy",
    "port": 22,
    "key_path": "~/.ssh/id_ed25519",
    "jump_host": null,
    "risk_override": null,
    "tags": ["production", "web"],
    "env": "prod",
    "role": "web",
    "owner": "platform"
  }' \
  http://127.0.0.1:7722/hosts
```

**同名主机是整条替换，不是字段合并**：`add_host_core` 找到同名记录就 `*existing = host.clone()`（`core.rs:172-173`），`update_host_core` 也只对 `password`/`passphrase` 做「省略即保留」。所以对一台已存在的主机重发上面这个 body，会把它没写出来的字段——包括 `init_command`、`group`、`proxy_id`——全部落回默认值（`init_command` 变成 `None`，`group` 还会被 `normalize_config` 归一成 `default`）。契约里 `HostProfile` 的 `required` 只有 `[name, host]`，这个 body 是合法的，代价却是静默清空。

反过来的坑同样存在：`GET /hosts` 的响应会把 `password`/`passphrase` 脱敏成 `null`（`redacted_for_transport`），所以「先 GET 再整体 POST 回去」这种读-改-写会**连凭据一起清掉**。要改个别字段，用桌面端（它走 `update_host_core` 且会带回省略字段）；HTTP 与 `agent2ssh host add` 都是整条替换，替代做法是把完整记录连同凭据一起提交。

### 删除主机

```bash
curl -X DELETE -H "$AUTH" http://127.0.0.1:7722/hosts/web1
```

### 导入 SSH 配置

```bash
curl -X POST -H "$AUTH" http://127.0.0.1:7722/hosts/import
```

---

## Ping

检测主机连通性和延迟：

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "hosts": ["web1", "web2"],
    "timeout_secs": 5
  }' \
  http://127.0.0.1:7722/ping
```

响应示例：

```json
[
  {"host": "web1", "reachable": true, "latency_ms": 23, "error": null},
  {"host": "web2", "reachable": false, "latency_ms": null, "error": "connection timed out"}
]
```

---

## Exec

### 单主机执行

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "host": "web1",
    "command": "uptime",
    "force": false,
    "timeout_secs": 60
  }' \
  http://127.0.0.1:7722/exec
```

响应：

```json
{
  "host": "web1",
  "command": "uptime",
  "exit_code": 0,
  "stdout": " 10:30:15 up 45 days,  3:22,  1 user,  load average: 0.08, 0.12, 0.10\n",
  "stderr": "",
  "duration_ms": 156,
  "risk_level": "low",
  "truncated": false
}
```

### 高风险命令（强制模式）

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "host": "web1",
    "command": "sudo systemctl restart nginx",
    "force": true
  }' \
  http://127.0.0.1:7722/exec
```

### 高风险命令（审批模式）

**高风险**命令不携带 `force: true` 时，Daemon 会创建审批请求并阻塞等待（等待上限由 `policy.toml` 的 `ttl_secs` 决定，默认 300 秒）；低风险与中风险命令不会**因为风险等级**产生审批，命中 `approval_policies` 的除外：

```bash
# 此请求会阻塞，等待审批
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "host": "web1",
    "command": "sudo rm -rf /tmp/cache"
  }' \
  http://127.0.0.1:7722/exec
```

在另一个终端批准审批：

```bash
# 1. 查看审批列表（返回全部记录，含已结束项；客户端自己按 status 过滤）
curl -H "$AUTH" http://127.0.0.1:7722/approvals

# 2. 批准（替换为实际的 approval-id）
curl -X POST -H "$AUTH" \
  http://127.0.0.1:7722/approvals/<approval-id>/approve

# 3. 或拒绝
curl -X POST -H "$AUTH" \
  http://127.0.0.1:7722/approvals/<approval-id>/reject
```

### 向 stdin 传递数据

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "host": "web1",
    "command": "cat > /tmp/data.txt",
    "stdin": "hello world"
  }' \
  http://127.0.0.1:7722/exec
```

### Execution Gate

全局 execution gate 可在紧急情况下暂停所有来源的 daemon mutation/execution 入口（无来源豁免）。`paused` 状态下，`/exec`、`/exec-multi`、`/exec/compare`、`/playbooks/run`、SFTP 操作、session open/write、forward add、connection connect、WebSocket exec、WebSocket terminal 和 `/daemons/localhost/exec` 会被拒绝；HTTP 入口返回 423，并写入 `blocked` audit。

查询状态：

```bash
curl -H "$AUTH" http://127.0.0.1:7722/gate
```

暂停执行：

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{"source":"cli","reason":"maintenance window"}' \
  http://127.0.0.1:7722/gate/pause
```

恢复执行：

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{"source":"cli","reason":"operator resumed"}' \
  http://127.0.0.1:7722/gate/resume
```

响应示例：

```json
{
  "mode": "paused",
  "updated_at": "2026-06-16T10:30:00Z",
  "updated_by": "cli",
  "reason": "maintenance window"
}
```

### Execution Limits

daemon 会在进程内维护滑动窗口限额和 session 并发计数。配置文件为：

```text
~/.agent2ssh/execution_limits.toml
```

缺省配置启用限额；如需覆盖，可写入：

执行请求按命令与控制操作（exec）、SFTP 读取（sftp_read，含下载）和 SFTP 写入（sftp_write，含上传与权限修改）分别计数。每类独立应用相同的来源、主机和标签额度，包括自定义 per_minute。批量操作按目标计数。超限请求不会延长滑动窗口。HTTP 429 的 details 包含 class、scope、current、limit 和 retry_after_secs，MCP 在 structuredContent 中提供这些字段。单批已超过额度时等待无效，retry_after_secs 为空，需拆分请求。会话并发上限保持共享。

```toml
enabled = true
window_secs = 60
default_source_per_minute = 600
default_host_per_minute = 300
default_tag_per_minute = 900
default_source_max_sessions = 4
default_host_max_sessions = 4
default_tag_max_sessions = 8

[source.mcp]
per_minute = 10
max_sessions = 2

[host.web1]
per_minute = 5
max_sessions = 1

[tag.production]
per_minute = 10
max_sessions = 2
```

`per_minute = 0` 或 `max_sessions = 0` 表示该维度不限额。速率限额覆盖：`/exec`、`/local-exec`、`/exec-multi`、`/exec/compare`、`/exec/stream`、全部 `/sftp/*`（含 `/sftp/rm-rf` 与 `/sftp/rm-rf/authorize`）、`/sessions/:id/write`、`/resident-sessions` 及其 `:id/exec`、`DELETE /resident-sessions/:id`、`/forwards`、`/forwards/multi`、`DELETE /forwards/:id`、`/forwards/:id/start`、`/forwards/:id/stop`、`/connections/:host/connect`、`/connections/:host/disconnect`、`/playbooks/run`、`/terminal`（WebSocket terminal，按 completed-line input 计）与 `/terminal/broadcast`（WebSocket exec）、`/daemons/:alias/exec`；`/exec/preview` 与 `/playbooks/:name/dry-run` 这类只读预览路径不在其中。session 并发限额覆盖 session open 和 WebSocket terminal open。超限时 HTTP 入口返回 429，并写入 `blocked` audit；事件流发布 `limit_rejected`。本地代理执行路径 `/daemons/:alias/exec` 同样受本地 daemon 限额约束：`proxy_exec` 先按本地限额拦一次，再把请求转给目标 daemon。

---

## Exec-Multi

多主机并发执行：

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "hosts": ["web1", "web2", "web3"],
    "command": "df -h",
    "force": false,
    "timeout_secs": 30
  }' \
  http://127.0.0.1:7722/exec-multi
```

按标签批量执行：

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "hosts": [],
    "command": "systemctl status nginx",
    "tags": ["production"]
  }' \
  http://127.0.0.1:7722/exec-multi
```

---

## WebSocket Exec/Stream

通过 WebSocket 实时流式获取命令输出。

使用 `wscat` 连接（需在 HTTP Header 中携带认证）：

```bash
wscat -c "ws://127.0.0.1:7722/exec/stream" \
  -H "Authorization: Bearer $TOKEN"
```

连接后发送 ExecRequest（JSON 格式）：

```json
{"host": "web1", "command": "tail -f /var/log/nginx/access.log", "timeout_secs": 30}
```

服务器推送流式消息：

```json
{"type": "stdout", "data": "192.168.1.1 - - [12/Jun/2025:10:30:15 +0800] \"GET / HTTP/1.1\" 200 612\n"}
{"type": "stderr", "data": ""}
{"type": "exit", "code": 0, "duration_ms": 30015}
```

消息类型说明：

| 类型 | 说明 |
|------|------|
| `stdout` | 标准输出数据块 |
| `stderr` | 标准错误数据块 |
| `exit` | 命令执行结束，包含退出码和耗时 |
| `error` | 错误信息（风险拒绝、未知主机等） |

WebSocket exec 使用与普通 `/exec` 相同的内置 SSH 传输，key、password、ssh-agent、jump host 和连接指纹行为保持一致；风险、scope、gate、limits、approval 和 audit 也走同一授权链路。SSH 主机指纹首次连接时会自动信任并保存到 `~/.agent2ssh/known_hosts.json`，后续算法或指纹变化会被拒绝。

---

## WebSocket Terminal

`/terminal` 提供交互式终端，浏览器连接时通过 query string 传递 token，因为标准 WebSocket 握手不能设置 `Authorization` header。

```bash
wscat -c "ws://127.0.0.1:7722/terminal?host=web1&token=$TOKEN"
```

服务端首先发送一个 JSON 文本帧，包含连接元数据：

```json
{
  "type": "connected",
  "host": "web1",
  "address": "10.0.0.12:22",
  "username": "ubuntu",
  "fingerprint_sha256": "SHA256:...",
  "host_key_algorithm": "ssh-ed25519",
  "recording_id": null,
  "terminal_id": "6f1c2a58-2f4e-4a1d-9c77-1b2f0f4a3d10"
}
```

`recording_id` 在终端录制关闭时为 `null`；`terminal_id` 是 `/terminal/broadcast` 系列路由接受的临时 ID。**这一帧不含服务器 banner**：banner 会暴露 SSH 实现与版本，传输层只把它留着给 SFTP 决定写入分块，不对外发。

随后终端输入输出使用 binary frame 传输原始字节。审批按完成行解析跨帧 UTF-8，并排除同一 PTY 最近发起的受支持查询应答、已启用的焦点报告与括号粘贴边界。粘贴中的换行仍逐行审批。若帧内有任一行被拒绝，整帧丢弃，之前已通过的输入片段可能留在远端。macOS 与 Windows 原生客户端在握手时发送 `X-Agent2SSH-Cancel-Line: ctrl-c`。用户拒绝或等待超时后，如果此前已向 PTY 写入普通输入行的前半段，daemon 会发送一次 Ctrl-C 并等待写入确认。整行尚未发出、正在括号粘贴或未指定该请求头时，不会额外发出 Ctrl-C。该选项只影响清行，不参与授权。调整窗口大小时发送文本控制帧：

```json
{"type": "resize", "cols": 120, "rows": 36}
```

交互式终端和 `/sessions` 持久会话都使用内置 SSH 传输和远程 PTY，不依赖系统 `ssh` 或 `sshpass`。终端打开会占用 session 并发限额；终端输入按完成行复用 session write 的速率限额、风险和审批检查；被拒绝的输入不会转发给远端。jump-host 使用内置 `direct-tcpip` bastion channel，端口转发和连接保留也走内置 SSH。

---

## Audit

查询执行审计日志。终端输入成功送入 SSH 通道时，审计返回 `terminal_send`、`submitted` 和 `exit_code: null`。实际的人工批准记为 `approved / human`，规则放行记为 `auto_allowed / rule`。远端 shell 退出码由普通执行接口提供。

```bash
curl -H "$AUTH" "http://127.0.0.1:7722/audit?limit=50"
```

支持的查询参数：

| 参数 | 类型 | 默认 | 说明 |
|------|------|------|------|
| `limit` | integer | 20 | 返回条数上限 |
| `host` | string | - | 按主机过滤 |
| `risk_level` | string | - | 按风险等级过滤（low/medium/high/blocked） |
| `exit_code` | integer | - | 按退出码过滤 |
| `since` | string | - | ISO-8601 起始时间 |
| `until` | string | - | ISO-8601 结束时间 |
| `search` | string | - | 对 command / host / source 做**大小写不敏感的子串**匹配 |
| `command_pattern` | string | - | 对 command 做 **glob 通配**匹配（如 `kubectl delete *`），不是正则 |
| `host_env` | string | - | 按主机档案的 env 标签匹配（大小写不敏感） |
| `host_role` | string | - | 按主机档案的 role 标签匹配（大小写不敏感） |
| `host_owner` | string | - | 按主机档案的 owner 标签匹配（大小写不敏感） |
| `decision` | string | - | 授权决定：`approved` / `approved_rewritten` / `rejected` / `timed_out` / `auto_allowed` / `blocked` |
| `agent` | string | - | 请求方标签，对 source 做大小写不敏感的**精确**匹配 |

组合查询：

```bash
curl -H "$AUTH" \
  "http://127.0.0.1:7722/audit?limit=100&host=web1&risk_level=high&since=2025-01-01T00:00:00Z"
```

---

## SFTP

SFTP 端点会先执行 scope、gate、limits、风险和审批检查，再进行文件操作。用于策略匹配的操作字符串形如 `sftp upload <local> -> <remote>`、`sftp download <remote> -> <local>`、`sftp ls <path>`。所有 SFTP 成功、失败和拒绝都会写入 audit，并记录请求来源。

### 上传文件

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "host": "web1",
    "local_path": "/local/app.tar.gz",
    "remote_path": "/opt/releases/app.tar.gz"
  }' \
  http://127.0.0.1:7722/sftp/upload
```

### 下载文件

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "host": "web1",
    "remote_path": "/var/log/nginx/error.log",
    "local_path": "/local/error.log"
  }' \
  http://127.0.0.1:7722/sftp/download
```

### 列出远程目录

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{"host": "web1", "path": "/etc/nginx"}' \
  http://127.0.0.1:7722/sftp/ls
```

### 查看远程文件信息

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{"host": "web1", "path": "/etc/nginx/nginx.conf"}' \
  http://127.0.0.1:7722/sftp/stat
```

### 创建远程目录

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{"host": "web1", "path": "/opt/app/releases/2025"}' \
  http://127.0.0.1:7722/sftp/mkdir
```

---

## Sessions

`/sessions` 是带缓冲读取的持久 PTY API，适合 MCP/CLI/HTTP 自动化。会话后端使用同一套内置 SSH terminal worker；`read` 只返回终端输出，不返回 `/terminal` 的连接元数据控制帧。连接认证和主机指纹会写入本地诊断日志。

### 打开会话

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{"host": "web1"}' \
  http://127.0.0.1:7722/sessions
```

响应：

```json
{"id": "550e8400-e29b-41d4-a716-446655440000"}
```

### 列出所有会话

```bash
curl -H "$AUTH" http://127.0.0.1:7722/sessions
```

### 向会话写入输入

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{"input": "ls -la\n"}' \
  http://127.0.0.1:7722/sessions/<session-id>/write
```

### 读取会话输出

```bash
curl -H "$AUTH" \
  "http://127.0.0.1:7722/sessions/<session-id>/read?timeout_ms=2000"
```

### 关闭会话

```bash
curl -X DELETE -H "$AUTH" \
  http://127.0.0.1:7722/sessions/<session-id>
```

---

## Forwards

### 添加端口转发

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "host": "web1",
    "direction": "local",
    "bind_port": 8080,
    "target_host": "192.168.1.100",
    "target_port": 80
  }' \
  http://127.0.0.1:7722/forwards
```

### 列出所有转发

```bash
curl -H "$AUTH" http://127.0.0.1:7722/forwards
```

### 删除转发

```bash
curl -X DELETE -H "$AUTH" \
  http://127.0.0.1:7722/forwards/<forward-id>
```

---

## Approvals

### 列出审批请求（全部，含已结束项）

```bash
curl -H "$AUTH" http://127.0.0.1:7722/approvals
```

**这个数组不过滤、不排序、不分页。** `approval_list` 先把过期的 `pending` 翻成 `timed_out`，然后返回内存 store 的**全部**记录（`approval.rs:796-805`，`HashMap` 迭代序），已批准、已拒绝、已超时的都在里面，顺序每次可能不同，也没有任何 query 参数。想要「待审批队列」就自己筛 `status == "pending"`；桌面端就是这么做的（2 秒轮询 + SSE 快路径）。另外，过期翻状态发生在**读这个路由的时候**，不是定时任务——没人读、也没有 waiter 的审批卡会一直显示 `pending`。

响应示例：

```json
[
  {
    "id": "550e8400-e29b-41d4-a716-446655440000",
    "host": "web1",
    "command": "sudo rm -rf /tmp/cache",
    "risk_level": "high",
    "requested_at": "2025-06-12T10:30:15Z",
    "ttl_secs": 300,
    "status": "pending",
    "context": {
      "host_address": "10.0.0.11",
      "host_env": "prod",
      "host_role": "web",
      "source": "daemon",
      "reason": "清理卡住的缓存",
      "change_id": "CHG-2025-0612",
      "rewritable": true,
      "recent_commands": []
    },
    "revoked_at": null,
    "approved_command_snapshot": null,
    "rewritten_command": null
  }
]
```

`context`、`revoked_at`、`approved_command_snapshot`、`rewritten_command` 四个键**恒在**，没有值时是
`null`；`context` 里还可能有 `risk_details`（`built_in_risk` / `user_risk_override` / `final_risk` /
`matched_policy` / `risk_unclassified`）。`context.rewritable` 为 `true` 表示审批人可以**改写命令后批准**
——此时真正执行的是 `rewritten_command`，而 `approved_command_snapshot` 记的就是它。

### 批准请求

```bash
curl -X POST -H "$AUTH" \
  http://127.0.0.1:7722/approvals/<approval-id>/approve
```

### 拒绝请求

```bash
curl -X POST -H "$AUTH" \
  http://127.0.0.1:7722/approvals/<approval-id>/reject
```

审批状态值：`pending`、`approved`、`rejected`、`timed_out`、`revoked`。`revoked` 表示「已批准之后被
撤回」，只由进程内调用方写入，daemon 没有对应路由。默认超时 300 秒。

---

## Risk Check

检查命令的风险等级（不执行命令）。传入 `host` 时会同时考虑该主机的 `risk_override`：

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{"host": "web1", "command": "rm -rf /tmp/cache"}' \
  http://127.0.0.1:7722/risk/check
```

响应：

```json
{"risk_level": "high", "matched_rule": null}
```

匹配用户自定义规则时，`matched_rule` 为 `user_rule`。它是**固定字面量，不是命中的那条 pattern**——分类函数只回答「有没有命中用户规则」，命中的规则名在函数内部就被丢掉了，所以该字段的取值域只有 `null` 与 `"user_rule"` 两个。用户规则只能升级内置风险；如果传入了 `host`，非 `blocked` 命令还会应用该主机的 trusted `risk_override`：

```json
{"risk_level": "blocked", "matched_rule": "user_rule"}
```

---

## Connections

管理内置 SSH 连接保留。

### 查看所有连接状态

```bash
curl -H "$AUTH" http://127.0.0.1:7722/connections
```

### 建立连接

```bash
curl -X POST -H "$AUTH" \
  http://127.0.0.1:7722/connections/web1/connect
```

### 关闭连接

```bash
curl -X POST -H "$AUTH" \
  http://127.0.0.1:7722/connections/web1/disconnect
```

---

## Playbooks

### 列出所有 Playbook

```bash
curl -H "$AUTH" http://127.0.0.1:7722/playbooks
```

### 执行 Playbook

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "playbook": "deploy-web",
    "host": "web1",
    "force": false
  }' \
  http://127.0.0.1:7722/playbooks/run
```

响应示例：

```json
{
  "playbook": "deploy-web",
  "host": "web1",
  "steps_completed": [
    {
      "step": 0,
      "command": "cd /opt/app && git pull",
      "result": {"exit_code": 0, "stdout": "Already up to date.\n", "duration_ms": 234},
      "error": null
    }
  ],
  "success": true,
  "total_duration_ms": 390
}
```

Playbook 在 `~/.agent2ssh/playbooks.toml` 中定义，详见 [配置指南](./configuration-guide.md)。

---

## Daemons

### 列出所有守护进程

```bash
curl -H "$AUTH" http://127.0.0.1:7722/daemons
```

响应示例：

```json
[
  {"alias": "localhost", "url": "http://127.0.0.1:7722", "connected": true},
  {"alias": "ci-server", "url": "http://192.168.1.100:7722", "connected": true}
]
```

### 通过守护进程代理执行

```bash
curl -X POST -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "host": "web1",
    "command": "uptime",
    "force": false
  }' \
  http://127.0.0.1:7722/daemons/ci-server/exec
```

如果 `alias` 为 `localhost`，在本地执行；否则转发到对应的远程守护进程。代理执行会同时检查请求 token 的 daemon scope 和 `remotes.toml` 中该 alias 的客户端 scope，然后再转发到远程 daemon；远程 daemon 还会按自身 token scope 和策略再次校验。

---

## Webhook

### 获取当前 Webhook 配置

```bash
curl -H "$AUTH" http://127.0.0.1:7722/webhook/config
```

### 更新 Webhook 配置

```bash
curl -X PUT -H "$AUTH" \
  -H "Content-Type: application/json" \
  -d '{
    "url": "https://example.com/agent2ssh-webhook",
    "events": ["approval_required", "exec_blocked", "exec_completed"],
    "secret": "my-hmac-secret"
  }' \
  http://127.0.0.1:7722/webhook/config
```

支持的事件类型：

| 事件 | 触发时机 |
|------|----------|
| `approval_required` | 高风险命令需要审批时 |
| `exec_blocked` | 命令被用户规则阻止时 |
| `exec_completed` | 命令执行完成时 |

当 URL 包含 `hooks.slack.com` 时，自动使用 Slack Block Kit 格式发送消息。配置了 `secret` 时，请求头包含 `X-Agent2SSH-Signature: sha256=<hex>` 签名。

普通 SSH `/exec` 因 daemon 关闭而中断时，`exec_completed` webhook 会携带 `remote_outcome_unknown`：`true` 表示命令可能已发送、远端结果未知；`false` 表示关闭前尚未发送命令。结果未知时不要自动重试。

### 测试投递与最近结果

`GET/PUT /webhook/config` 现在额外返回确定性 `revision`（URL、事件列表与密钥内容的 32 位十六进制摘要；内容不变则跨重启稳定）。`PUT` 保存本身不发送任何请求。

显式确认后测试已保存目标（不会使用调用方另传的 URL）：

```bash
curl -X POST -H "$AUTH" -H "Content-Type: application/json" \
  -d '{"expected_revision":"<GET/PUT /webhook/config 返回的 revision>"}' \
  http://127.0.0.1:7722/webhook/test
```

- HTTP 200 只表示测试请求执行了一次；接收端是否成功看 `delivery.result`：`delivered`（2xx）、`http_error`（非 2xx，带 `http_status`）、`connect_failed`、`timeout`（10 秒超时）、`unknown`（可能已发出但结果未知）。不会自动重试。
- 409 `webhook_config_changed`：目标/事件/密钥在确认后被改动，**未发送**，需重新读取配置并确认。
- 400 `webhook_expected_revision_required` / `webhook_not_configured` / `webhook_invalid_target`：缺少修订、未配置（含空 URL 的停用状态）或 URL 非 http(s)，均未发送。
- 测试发送合成事件 `webhook_test`（普通 JSON 带 `"test": true`，Slack 标题为 `Webhook Test`），复用同一 HMAC 签名与 10 秒超时，忽略业务 `events` 订阅过滤，不代表真实审批、命令或审计事件。

`GET /webhook/status` 只读且不外发请求，返回当前 `revision`、`configured`，以及分槽的 `last_test` / `last_business`（互不覆盖）。记录字段为 `kind`、`event`、`at`（RFC 3339 UTC）、`result`、`http_status`、`reason`；结果只保存在 daemon 进程内存中，重启后两槽均为 `null`。旧配置修订下完成的结果会被丢弃，不覆盖新配置状态；同槽并发投递按完成顺序更新。未订阅的业务事件不发送也不更新状态。新接口响应与日志不含签名密钥、完整 URL、真实命令或接收端正文。

其他事件不包含该字段——四个非 `exec_completed` 的构造点都写 `None`，而值为 `None` 时默认 JSON 载荷直接省略这个键。Slack 卡片只用它给 `exec_completed` 挑标题文案（"SSH Outcome Unknown" / "SSH Command Not Sent" / "Command Completed"），别的事件即便带上它也不改变输出。

---

## Web Console

在浏览器中打开 Web 控制台：

```
http://127.0.0.1:7722/console
```

或在终端中执行：

```bash
open http://127.0.0.1:7722/console
```

Web 控制台提供可视化操作界面，详见 [Web 控制台指南](./web-console-guide.md)。

---

## 实时事件流（SSE）

Daemon 提供认证后的 Server-Sent Events 流，用于本机安全可视化和 agent activity 观察：

```bash
curl -N -H "$AUTH" http://127.0.0.1:7722/events/stream
```

事件格式为 SSE `event: agent2ssh`，`data` 字段是 JSON。daemon 正常关闭时会结束事件流；客户端需要处理流结束及重连：

```json
{
  "id": "550e8400-e29b-41d4-a716-446655440000",
  "event_type": "session_output",
  "timestamp": "2026-06-15T13:30:00Z",
  "data": {
    "source": "daemon",
    "session_id": "550e8400-e29b-41d4-a716-446655440000",
    "output_preview": "uptime\n",
    "output_bytes": 7
  }
}
```

当前主要事件类型：

| 类型 | 说明 |
|------|------|
| `exec_started` | WebSocket streaming exec 开始 |
| `exec_output` | WebSocket streaming exec 输出片段，包含 `stream` 和 bounded preview |
| `exec_completed` | 命令执行完成；普通 CLI/MCP exec 也会写入 audit 并发布完成事件 |
| `session_opened` | daemon-managed PTY session 打开 |
| `session_input` | 向 PTY session 写入输入，仅提供来源、会话 ID 和字节数 |
| `session_output` | 读取 PTY session 输出，仅提供来源、会话 ID 和字节数 |
| `session_closed` | PTY session 关闭 |
| `approval_requested` / `approval_responded` | 审批请求和响应 |
| `audit_rotated` | 审计日志轮转 |
| `gate_changed` | execution gate 状态切换 |
| `gate_rejected` | execution gate 拒绝了一次已暂停状态下的 daemon 执行请求 |
| `limit_rejected` | execution limits 拒绝了一次执行或 session open |
| `anomaly_detected` | audit 滑动窗口检测到异常行为，包含 `kind`、`severity` 和 `reason` |

会话输入可能是密码，输出也可能回显敏感内容，因此事件流不提供 PTY 输入或输出预览。
这不改变实际会话读写，也不保证审计、审批、webhook、终端录制、其他事件或会话读取
响应中没有敏感内容；会话命令仍可能进入审计和审批，避免在终端输入中传递口令。
旧 daemon 仍可能发送预览，应升级 daemon；新版桌面活动面板不会展示旧版会话预览。

桌面端的 Live Agent Activity 面板会订阅该事件流，并同时轮询 recent audit，用来观察 Codex、Claude Code、opencode 等 agent 通过 CLI/MCP/daemon 发起的 SSH 操作。

---

## 错误响应

所有错误返回统一的 JSON 格式：

```json
{"error": "unauthorized"}
```

常见 HTTP 状态码：

| 状态码 | 说明 |
|--------|------|
| 200 | 成功 |
| 400 | 请求参数错误 / 命令被用户规则阻止 |
| 401 | 认证失败 |
| 403 | 审批被拒绝 |
| 404 | 资源未找到 |
| 408 | 审批超时 |
| 423 | execution gate 已暂停 |
| 429 | execution limits 超限 |
| 502 | 远程守护进程错误 |

## API 参考

完整的 OpenAPI 规范请参考 [docs/api.yaml](../api.yaml)。
