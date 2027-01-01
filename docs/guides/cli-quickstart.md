# CLI 快速入门

Agent2SSH 提供命令行工具 `agent2ssh`，用于管理 SSH 主机、执行远程命令、传输文件、管理会话和端口转发等操作。

桌面端提供同一套能力的可视化入口，包括主机管理、HTTP/SOCKS5 代理、终端主题、SFTP 双栏文件管理、隧道列表和帮助页。CLI 适合脚本和自动化；需要维护代理配置时，优先使用桌面端 **Proxies** 页面或直接编辑 `~/.agent2ssh/hosts.json`。

## 安装验证

安装完成后，验证 CLI 是否可用：

```bash
agent2ssh --version
# agent2ssh 0.7.8
```

### 安装方式

**Homebrew (macOS)**

```bash
brew tap lengyuqu/agent2ssh
brew install agent2ssh
```

**从源码构建**

```bash
git clone https://github.com/lengyuqu/agent2ssh.git
cd agent2ssh
npm install && npm run build
cd src-tauri
cargo build --release --no-default-features --bin agent2ssh --bin agent2ssh-mcp
cargo build --release --no-default-features --features daemon --bin agent2ssh-daemon
```

也可以从 [GitHub Releases](https://github.com/lengyuqu/agent2ssh/releases) 下载预编译二进制文件。

### Shell 补全

CLI 可为 Bash、Zsh、Fish 和 PowerShell 生成动态补全注册脚本。把对应命令加入 shell 启动文件即可：

```bash
# Bash (~/.bashrc)
source <(agent2ssh completions bash)

# Zsh (~/.zshrc)
source <(agent2ssh completions zsh)

# Fish (~/.config/fish/config.fish)
agent2ssh completions fish | source
```

PowerShell（`$PROFILE`）：

```powershell
agent2ssh completions powershell | Out-String | Invoke-Expression
```

补全会动态读取已有的 host、playbook 和 daemon alias；本地 daemon 已运行且 token 已存在时，也会提供 session 与 forward ID。补全过程只读配置、只调用 daemon 的 GET 接口，不会创建配置目录、启动 daemon 或执行凭据迁移。

---

## 主机管理 (host)

### 列出主机

查看所有已配置的 SSH 主机：

```bash
agent2ssh host list
```

以 JSON 格式输出：

```bash
agent2ssh host list --json
```

### 添加主机

添加一个新的 SSH 主机配置：

```bash
agent2ssh host add <name> --host <addr> [--user <u>] [--port <p>] [--key <path>] [--jump <alias>] [--risk-override <level>] [--tags <t1,t2>] [--env <env>] [--role <role>] [--owner <owner>]
```

参数说明：

| 参数 | 必填 | 说明 |
|------|------|------|
| `name` | 是 | 主机别名（用于后续命令引用） |
| `--host` | 是 | 主机地址（IP 或域名） |
| `--user` | 否 | SSH 用户名 |
| `--port` | 否 | SSH 端口（默认 22） |
| `--key` | 否 | SSH 私钥路径 |
| `--jump` | 否 | ProxyJump 跳板机别名 |
| `--risk-override` | 否 | 覆盖该主机非 blocked 命令的风险等级（`low`/`medium`/`high`）。`blocked` 也是被接受的值，效果是该主机**每条命令都被拒**；无法识别的值会被静默忽略，配错了不会报错 |
| `--tags` | 否 | 逗号分隔的标签列表，用于分组 |
| `--env` | 否 | 环境标签，用于 `host list` 过滤 |
| `--role` | 否 | 主机角色标签，用于 `host list` 过滤 |
| `--owner` | 否 | 负责人或团队标签，用于 `host list` 过滤 |
| `--json` | 否 | 以 JSON 格式输出结果 |

`agent2ssh host add` 当前不会创建或绑定 HTTP/SOCKS5 代理。代理配置保存在 `hosts.json` 的 `proxies` 数组中，主机通过 `proxy_id` 引用；可在桌面端 **Proxies** 页面维护。

示例 -- 添加带跳板机的主机：

```bash
agent2ssh host add bastion --host 10.0.0.1 --user admin --key ~/.ssh/id_ed25519
agent2ssh host add internal --host 192.168.1.100 --user deploy --jump bastion --env prod --role web --owner platform
```

按分组查看主机：

```bash
agent2ssh host list --env prod --role web
agent2ssh host list --owner platform --tag production --json
```

示例 -- 设置风险覆盖（沙箱主机降低非 blocked 命令风险）：

```bash
agent2ssh host add sandbox --host 10.0.0.50 --user test --risk-override low
```

### 删除主机

```bash
agent2ssh host rm <name>
```

以 JSON 格式输出：

```bash
agent2ssh host rm myserver --json
```

### 导入 SSH 配置

从 `~/.ssh/config` 文件批量导入主机（已存在的别名会被跳过）：

```bash
agent2ssh host import-config [--path ~/.ssh/config]
```

指定自定义配置文件路径：

```bash
agent2ssh host import-config --path /path/to/custom/ssh_config
```

---

## 连接档案和共享记忆

以下示例针对支持该能力的本机服务。先选择已保存的连接，检查摘要和同名条目，避免重复创建。每次新的逻辑写入使用新的请求号。

```bash
info=$(agent2ssh host info lab --json)
binding=$(printf '%s' "$info" | jq -er .binding)
agent2ssh host memory search lab --binding "$binding" --query staging --json
```

确认需要新建后，可用 `--body-file -` 从标准输入传入 Markdown，也可指定文件路径。

```bash
request=$(uuidgen)
printf '%s\n' '预发布配置目录为 /srv/staging/config。' |
  agent2ssh host memory write create lab --binding "$binding" --request-id "$request" \
    --title '预发布配置' --tag staging --body-file - --json
```

若写入回包丢失，使用原主体执行 `agent2ssh host info lab --operation memory_write --request-id "$request" --json` 回查。结果仍未知时保留草稿，停止重发。编辑前用 `host memory read lab ENTRY --binding "$binding" --json` 取正文和条目版本。`write replace`、`write archive` 和 `write restore` 均需条目的 `--expected-revision`。恢复时从 `host memory history` 选择 `--restore-revision`。

用户明确更正时，可用 `agent2ssh host profile set lab --binding "$binding" --expected-revision "$(printf '%s' "$info" | jq -er .profile.revision)" --request-id "$(uuidgen)" --sudo unknown --json`。未指定的 su 保持原值。档案回查的操作名是 `profile_patch`。版本冲突需重读、核对并合并。绑定变化先核对目标。

## 命令执行

### 单主机执行

在指定主机上运行命令：

```bash
agent2ssh exec <host> "<command>" [--json] [--force] [--timeout-secs N]
```

参数说明：

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `host` | - | 主机别名 |
| `command` | - | 远程命令 |
| `--json` | 关 | 以 JSON 格式输出（含 stdout、stderr、exit_code、duration_ms、risk_level） |
| `--force` | 关 | 跳过**高风险**命令的确认；命中 `approval_policies` 时无效（本地 CLI 没有审批者，照样失败关闭） |
| `--timeout-secs` | 60 | 超时秒数 |
| `--stdin` | 无 | 将字符串传递到远程命令的 stdin |
| `--stdin-file` | 无 | 将文件内容传给远程命令的 stdin；`-` 表示读本进程自己的 stdin（可接管道）。仅 UTF-8 文本。没有命令行长度上限，且保留末尾换行（`--stdin "$(cat f)"` 做不到）。与 `--stdin` 互斥 |
| `--max-output-bytes` | 4 MiB | stdout、stderr 各自最多保留的字节数；更长时保留头尾 |
| `--plan` | 关 | 显示执行计划而不实际运行命令 |
| `--reason` | 无 | 操作原因/备注（写入审计日志） |
| `--change-id` | 无 | 变更/工单 ID（写入审计日志） |

示例：

```bash
# 普通命令
agent2ssh exec myserver "uptime"

# JSON 输出
agent2ssh exec myserver "uptime" --json

# 指定超时
agent2ssh exec myserver "long-running-task" --timeout-secs 300

# 传递 stdin
agent2ssh exec myserver "cat > /tmp/data.txt" --stdin "hello world"

# 从管道或文件传 stdin（大文件、保留换行）
cat big.sql | agent2ssh exec myserver "psql mydb" --stdin-file -
agent2ssh exec myserver "cat > /tmp/data.txt" --stdin-file ./data.txt

# 高风险命令用 --force 跳过风险确认（命中审批策略时 --force 无效）
agent2ssh exec myserver "sudo systemctl restart nginx" --force
```

**退出码与机器可读输出。** 脚本和 agent 靠这张表判断发生了什么：

| 情况 | 退出码 | stdout |
|------|--------|--------|
| 命令执行了，不带 `--json` | **远端命令自己的退出码** | 远端 stdout |
| 命令执行了，带 `--json` | 0 | 结果 JSON，远端退出码在 `exit_code` 字段 |
| Agent2SSH 自己失败（未知主机、被拦截、需审批、连接失败、超时） | 1 | 空；带 `--json` 时为 `{"ok": false, "error": {"code", "message"}}` |
| 用法错误（缺参数、`--stdin` 与 `--stdin-file` 同用） | 2 | 空 |

不带 `--json` 时退出码是镜像远端的，所以 1、2 既可能是远端命令的退出码，也可能是 Agent2SSH 自己的失败——**需要区分就加 `--json`**：失败时 stdout 一定是带 `"ok": false` 的对象，成功结果里没有 `ok` 字段。`error.code` 与 MCP 服务器用的是同一套（`host_not_found`、`command_blocked`、`approval_required`、`force_required`、`timeout`、`ssh_connect_failed`、`ssh_auth_failed`……），未识别的失败为 `tool_error`。stderr 仍保留原来的 `Error: …` 一行。注意：少数路径（例如远端 daemon 返回非 2xx）在打印后直接退出，不输出 JSON 失败对象。

CLI 侧没有审批者，所以命中 `approval_policies` 时一律失败关闭，`--force` 也绕不过去（`--force` 只覆盖「高风险未获批」这一种拒绝）。**本仓只有 daemon 带审批处理器**（`authorize_command_inner` → `authorize_command_with_approval`，`bin/agent2ssh-daemon.rs:689-713`），所以能不能拿到审批，取决于这条命令有没有通往 daemon 的路：

- 普通 `exec`：加 `--daemon <远端别名>`，请求转发到那台远端 daemon 的 `/exec`，审批在它那边完成。普通 `exec` 的本地路径直接建立 SSH 连接，它正在运行也一样；`--daemon localhost`（默认值）走的就是本地分支。
- `session` / `forward`：**只有 daemon 路径**——默认打本地 daemon，`--daemon <远端别名>` 换成远端（`daemon_client`，`bin/agent2ssh.rs:2570-2840` 九处）。它们本来就能被审批，也没有 `--force`。
- `exec-multi` / `playbook run`：有 `--force`，但没有 daemon 转发；命中策略只能改策略。
- `sftp`：既没有转发也没有 `--force`（九个调用点都传 `false`）。要审批只能走 daemon 的 HTTP `/sftp/*` 路由；**桌面端不算出路**，它的 `authorize_desktop_operation`（`tauri_commands.rs:527`）同样没有审批处理器，和 CLI 一样失败关闭。

### 托管 SSH 任务

托管任务适用于本机 daemon 支持的单主机、一次性 SSH 操作。本机回环 daemon 在 Linux 主机上支持[托管 sudo](configuration-guide.md#托管-sudo-自动填密) 和[托管 su](configuration-guide.md#托管-su-自动填密)。sudo 按需使用登录密码，su 只使用独立的 su 密码。当前仅支持分流输出。

```bash
agent2ssh exec web1 "id" --privileged --request-id review-42 --json
agent2ssh exec web1 "id -u" --privileged --method su --request-id review-43 --background --json
agent2ssh task status <task-id> --json
agent2ssh task poll <task-id> --stdout-offset 0 --stderr-offset 0
agent2ssh task result <task-id> --json
agent2ssh task stop <task-id> --json
agent2ssh task lookup review-42 --json
```

`--privileged` 明确选择托管执行，默认方式为 sudo，使用 su 时加 `--method su`。命令位置只填单项业务命令。为每个新操作提供一个稳定且单独的 `--request-id`。可选 `--timeout-secs` 设置业务超时，`--required-output-mode separate|combined` 指定业务输出要求。原因、工单和预计影响分别使用 `--reason`、`--change-id`、`--side-effect`。需要人工审批时，macOS 和 Windows 会显示单次确认框。托管调用拒绝业务 stdin、`--force`、`--plan`、`--max-output-bytes` 和远端 daemon 别名。请勿在命令参数或审计说明中填写密码、验证码或凭据引用。

默认提交后短暂查询，`--background` 直接返回首次任务回执。若 `in_progress` 为真，使用返回的 `task_id` 查询。审批等待显示 `waiting_approval`，身份验证等待显示 `phase=waiting_user` 与 `waiting_user_until`。`command_started` 区分业务未开始、已开始与无法确认。合流输出放在 stdout，`task poll` 返回两路偏移和下一页位置。取消请求后继续读状态，`outcome_unknown` 为真时只能查询原任务。

带 `--json` 时，已产生业务结果的退出码为 0，远端业务退出码在 `result.exit_code`。仍在处理时退出码也为 0，此时以 `in_progress` 和 `task_id` 接续。托管提交或业务前置失败退出 1，`error.code` 区分 `daemon_unavailable`、`privilege_version_unsupported`、`unsupported_operation`、`approval_rejected`、`auth_expired`、`operation_cancelled` 和 `remote_outcome_unknown` 等状态。去掉 `--json` 时，已取得业务结果的命令返回该业务退出码。

提交后掉线且尚未收到 `task_id` 时，用原 `request_id` 执行 `task lookup`。回环服务按同一令牌主体和服务端确认的 `daemon` 来源查询，CLI 与 MCP 共用此来源。普通调用继续使用 `AGENT2SSH_SOURCE` 的自定义标签。旧 daemon 不支持此查询，任务过期、服务重启后查不到任务或查询结果有歧义时，结果仍未知。保留原请求号及审计线索，避免再次提交。服务离线、协议或方法不可用时，客户端在执行前拒绝。

### 多主机并发执行

```bash
agent2ssh exec-multi <h1> <h2> --command "<cmd>" [--force] [--tags <tag>]
```

参数说明：

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `hosts` | - | 一个或多个主机别名 |
| `--command` | - | 远程命令 |
| `--force` | 关 | 跳过**高风险**命令的确认；命中 `approval_policies` 时无效（本地 CLI 没有审批者，照样失败关闭） |
| `--tags` | 无 | 按标签筛选主机（逗号分隔） |
| `--timeout-secs` | 60 | 超时秒数 |
| `--json` | 关 | JSON 输出 |
| `--plan` | 关 | 显示执行计划而不实际运行命令 |
| `--concurrency` | 0 | 最大并发主机数（0 = 不限） |
| `--max-failures` | 0 | 失败多少次后停止（0 = 永不停止） |
| `--batch-size` | 无 | 按批次执行，每批 N 台主机 |
| `--pause-secs` | 0 | 批次间暂停秒数 |
| `--compare` | 关 | 显示多主机结果对比 |
| `--reason` | 无 | 操作原因/备注（写入审计日志） |
| `--change-id` | 无 | 变更/工单 ID（写入审计日志） |

示例：

```bash
# 指定主机列表
agent2ssh exec-multi web1 web2 web3 --command "df -h"

# 按标签批量执行
agent2ssh exec-multi --command "systemctl restart nginx" --tags production --force

# JSON 输出
agent2ssh exec-multi web1 web2 --command "uptime" --json
```

---

## 文件传输 (sftp)

SFTP 操作会写入审计日志。CLI 这条路径**只做风险与审批检查**：它把 `auth_scope` 置空（`execution_control.rs:350`），也不经过 gate 暂停与执行限流——scope、gate、limits 三项只在 daemon 的 `/sftp/*` 路由上。用于策略匹配的操作字符串类似 `sftp upload <local> -> <remote>`、`sftp download <remote> -> <local>`、`sftp ls <path>`。

桌面端 **Files** 页面提供左右双栏文件管理器，可浏览远程目录、点击文件夹进入、点击文件选择、新建目录，并通过 **Copy to right** / **Copy to left** 做双向传输。

### 上传文件

```bash
agent2ssh sftp put <host> <local> <remote> [--json]
```

### 下载文件

```bash
agent2ssh sftp get <host> <remote> <local> [--json]
```

### 列出远程目录

```bash
agent2ssh sftp ls <host> <path> [--json]
agent2ssh sftp ls <host> <path> --metadata --offset 0 --limit 100
```

### 查看远程文件信息

```bash
agent2ssh sftp stat <host> <path> [--json]
agent2ssh sftp stat <host> <path> --metadata
```

### 创建远程目录

递归创建目录（类似 `mkdir -p`）：

```bash
agent2ssh sftp mkdir <host> <path> [--json]
```

---

## 交互会话 (session)

持久化 PTY 会话允许保持交互式 SSH 连接，适合需要多次输入输出的场景。

CLI 会话由 daemon 持有生命周期，使用前先启动本地 daemon；`--daemon <远端别名>` 把会话放到那台 daemon 上（会话本来就只能在 daemon 里存在，`--daemon` 换的是哪一台）：

```bash
agent2ssh daemon start
```

### 打开会话

```bash
agent2ssh session open <host> [--json]
```

返回会话 ID（UUID），后续操作使用此 ID。

### 向会话写入输入

```bash
agent2ssh session write <session-id> "<input>"
```

这条**没有 `--json`**，也不打印结构化结果——它是唯一一个不跟随本组「`[--json]`」口径的会话子命令
（`SessionCommands::Write` 只有 `input: String`）。写脚本时按「写入成功即退出码 0」判定，需要结果就读 `session read`。

### 读取会话输出

```bash
agent2ssh session read <session-id> [--timeout-ms N] [--json]
```

`--timeout-ms` 默认 2000 毫秒。

PTY 首次读取可能先返回登录 banner 或 shell prompt；写入命令后如未立即看到输出，可再次执行 `session read`。

### 列出所有会话

```bash
agent2ssh session list [--json]
```

### 关闭会话

```bash
agent2ssh session close <session-id> [--json]
```

---

## 端口转发 (forward)

管理 SSH 端口转发隧道（本地转发 `-L` 或远程转发 `-R`）。

CLI 转发由 daemon 持有生命周期，使用前先启动本地 daemon；`--daemon <远端别名>` 把隧道建在那台 daemon 上：

```bash
agent2ssh daemon start
```

### 添加端口转发

```bash
agent2ssh forward add <host> --direction <local|remote> --bind-port <N> --target-host <addr> --target-port <N> [--json]
```

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `--direction` | local | 转发方向：`local` 或 `remote` |
| `--bind-port` | - | 绑定端口号 |
| `--target-host` | - | 目标主机地址 |
| `--target-port` | - | 目标端口号 |

### 列出所有转发

```bash
agent2ssh forward list [--json]
```

桌面端 **Tunnels** 页面会展示同一批 daemon 管理的活跃隧道，并按主机统计数量，适合手动排查和移除。

### 删除转发

```bash
agent2ssh forward rm <forward-id> [--json]
```

---

## 连通性检测 (ping)

检测一个或多个主机的 SSH 连通性和延迟：

```bash
agent2ssh ping <hosts...> [--timeout-secs N] [--json]
```

`--timeout-secs` 默认 5 秒。

示例：

```bash
agent2ssh ping web1 web2 web3
agent2ssh ping web1 --timeout-secs 3 --json
```

---

## 容器发现 (containers)

列出可 exec 进入的本地容器（Docker / wslc / Apple container）与 Kubernetes Pod：

```bash
agent2ssh containers list [--all] [--runtime <id>] [--json]
agent2ssh containers runtime [--runtime <id>] [--json | --binary]
```

- `--all`：同时列出已停止的容器（默认只列运行中的）。
- `--runtime`：`auto`（默认，扫描所有已安装的运行时）、`docker`、`wslc`（Windows 的 WSL 容器 CLI）、`apple`（Apple container，需 macOS 26+ Apple 芯片）或 `k8s`。显式指定的运行时若缺失或本平台不支持会直接报错，而不是静默返回空列表。
- `containers runtime --binary`：只输出运行时二进制路径，便于脚本使用（`scripts/e2e-container.sh` 即通过它选择运行时）。

```bash
agent2ssh containers list
agent2ssh containers list --all --json
agent2ssh containers list --runtime wslc
agent2ssh containers runtime --json
```

列表为空时，命令会打印每个运行时的状态（已检测 / 未安装 / 本平台不支持），因此「没有容器在跑」与「本机没有容器运行时」不会混淆。可用环境变量 `AGENT2SSH_CONTAINER_RUNTIME` 固定运行时选择。桌面端的「Containers」模块使用同一套选择逻辑。

---


## Netcatty 主机增量迁移

将备份先预览并保存返回的 `planToken`，再按预览的零基 `recordIndex` 选择导入记录。预览本身不写入。

```bash
agent2ssh host import-netcatty backup.json --incremental --dry-run --json
agent2ssh host import-netcatty backup.json --incremental --expected-plan "$PLAN_TOKEN" --select 0,2 --json
```

报告逐条列出新建、更新、跳过、冲突、失败或未选择的记录，包含源 ID、目标别名、目标地址、分组、密钥路径、跳板及不支持的代理关系。分组继承与可复用身份先解析；增量模式拒绝无法准确表达的跳转路径与缺失密钥。冲突项可明确指定 `--overwrite-conflict <recordIndex>` 更新已有记录，或 `--copy-conflict <recordIndex>` 创建独立记录；若使用 `--select`，冲突项必须同时被选中。源备份或目标库发生变化后，旧 token 返回 `import_plan_changed`，需重新预览。仅导入主机档案时可在预览及正式导入同时使用 `--skip-credentials`。

---

## SSH 密钥 (keys)

管理 `~/.agent2ssh/keys/` 下的密钥对：

```bash
agent2ssh keys algorithm [--name | --json]
agent2ssh keys generate <名称> [--type ed25519|rsa] [--comment <备注>] [--json]
```

- `keys algorithm`：输出推荐类型，现在是**常量 `ed25519`**——传输层是 `russh` + `ring`，各平台同一套算法集，能读本应用写出的所有私钥格式，于是操作系统与构建都不构成差异（历史上「读不了 OpenSSH 私钥容器就退回 RSA」那条分支已随 libssh2 一起删除）。这条命令的价值因此变成**脚本的稳定接口**：仍应询问，不要假定。`--type rsa` 仍可显式指定，写出 3072 位传统 PEM。`--json` 额外给出 `bits`（ed25519 下为 `null`）与 `reads_openssh_private_keys`（恒 `true`；保留这个键是为了不破坏已经解析它的脚本，而不是因为还有东西可探测）。
- `keys generate`：不带 `--type` 时按 `keys algorithm` 生成，**只输出私钥路径**，因此可以直接喂给别的命令：

```bash
agent2ssh keys algorithm
agent2ssh keys generate id-work
agent2ssh host add web1 --host 10.0.0.5 --key "$(agent2ssh keys generate web1)"
agent2ssh keys generate id-rsa --type rsa --json
```

RSA 默认 3072 位（128 位安全强度的最小尺寸），私钥写成传统 PEM（`-----BEGIN RSA PRIVATE KEY-----`），公钥仍是 `authorized_keys` 认识的标准单行 `ssh-rsa …`。低于 2048 位会被拒绝；同名密钥已存在时生成失败而不是覆盖。私钥权限自动设为 `0600`。

---

## SSH 主机指纹

Agent2SSH 首次连接主机时会自动信任 SSH host key，并保存到 `~/.agent2ssh/known_hosts.json`。后续连接会校验保存的 SHA256 指纹；如果指纹变化，连接会失败并提示主机指纹已改变。

如果你确认远端主机重装或合法轮换了 SSH host key，可以删除 `known_hosts.json` 中对应条目后重新连接。不要共享或提交该文件，它是本机信任状态。

Agent2SSH 自建的 `known_hosts.json` 与 OpenSSH 自己的 `~/.ssh/known_hosts` 是**两份独立状态**。若要在两者之间搬动信任，用 `known-hosts` 子命令：

```bash
# 把 OpenSSH 已信任的主机导入 Agent2SSH（跳过 hashed 行与指纹冲突项）
agent2ssh known-hosts import [--path <file>]

# 从 OpenSSH 的 ~/.ssh/known_hosts 里移除某台主机 —— 等价于 `ssh-keygen -R`
agent2ssh known-hosts forget <host> [--port N] [--json]
```

`forget` 按主机名匹配裸主机名形式与 `[host]:port` 形式，就地重写文件并留一份 `.bak`；没有命中时打印提示而不是报错（与 `ssh-keygen -R` 一致）。反向的**导出回写**暂不支持——本机信任记录只保存 SHA256 指纹、没有完整 public key，无法构造 OpenSSH 标准行。

---

## 审计日志 (audit)

查询命令执行历史记录：

```bash
agent2ssh audit [--limit N] [--host H] [--risk LEVEL] [--exit-code N] [--since ISO] [--until ISO] [--json]
```

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `--limit` | 20 | 返回条数上限 |
| `--host` | 无 | 按主机别名过滤 |
| `--risk` | 无 | 按风险等级过滤（low/medium/high/blocked） |
| `--exit-code` | 无 | 按退出码过滤 |
| `--since` | 无 | ISO-8601 时间下界 |
| `--until` | 无 | ISO-8601 时间上界 |

示例：

```bash
agent2ssh audit --limit 50 --host myserver --risk high --json
agent2ssh audit --since 2025-01-01T00:00:00Z --until 2025-06-01T00:00:00Z
```

---

## 风险检查 (risk)

检查命令的风险等级（不执行命令）：

```bash
agent2ssh risk "<command>" [--host H] [--json]
```

风险等级说明：

| 等级 | 说明 |
|------|------|
| `low` | 安全的只读命令（ls、cat、whoami 等） |
| `medium` | 修改状态的命令（apt install、git push 等） |
| `high` | 潜在破坏性命令（sudo、rm -rf、chmod 777 等） |
| `blocked` | 无条件拒绝的危险命令（mkfs、rm -rf /、fork bomb 等） |

---

## 策略校验与测试 (policy)

统一策略文件 `~/.agent2ssh/policy.toml` / `policy.json` 可以同时管理 risk rules 和 approval policies。CLI 可直接校验并 dry-run 单条命令的最终判定：

```bash
# 校验默认统一策略文件
agent2ssh policy validate

# 校验指定策略文件
agent2ssh policy validate --path ./policy.toml --json

# 测试命令最终判定：allow / approve / block
agent2ssh policy test "terraform destroy -auto-approve" --host prod-db --json
```

`policy test` 会同时考虑内置风险规则、统一 policy 中的风险规则、主机标签、主机 `risk_override` 和审批策略。用户风险规则只能升级内置风险；旧的 `policy list/add/remove/check` 命令仍可用于审批策略管理。

---

## 守护进程管理 (daemon)

### 启动守护进程

```bash
agent2ssh daemon start
```

守护进程启动后会在 `127.0.0.1:7722` 监听 HTTP API，并提供 Web 控制台。这个地址是默认值，`AGENT2SSH_DAEMON_ADDR` 可以改成别的 `host:port`；客户端（CLI / MCP / 桌面端）都经同一条解析逻辑取地址，改端口不需要另外配置。

### 停止守护进程

```bash
agent2ssh daemon stop
```

### 查看状态

```bash
agent2ssh daemon status
```

### 重启守护进程

```bash
agent2ssh daemon restart
```

### 轮换认证令牌

守护进程停止后可轮换 `~/.agent2ssh/daemon.token`：

```bash
agent2ssh daemon stop
agent2ssh daemon rotate-token
agent2ssh daemon start
```

### 列出所有守护进程

列出本地和远程守护进程及其连接状态：

```bash
agent2ssh daemon list [--json]
```

---

## 远程守护进程路由

通过 `--daemon` 全局参数将操作路由到远程守护进程：

```bash
agent2ssh --daemon <alias> exec <host> "<command>"
agent2ssh --daemon <alias> host list
```

远程守护进程需要在 `~/.agent2ssh/remotes.toml` 中配置，详见 [配置指南](./configuration-guide.md)。`remotes.toml` 可为 alias 配置客户端侧 `scope`；远程 daemon 也可用 `daemon_tokens.toml` 对传入 token 做服务端限制。

---

## WebDAV 数据集

`agent2ssh webdav v2 plan --json` 通过所选 daemon 预览变更与冲突。审核后用 `webdav v2 apply` 提交，凭原请求号用 `webdav v2 operation` 查询结果。旧版同步与离线解密可用 `webdav legacy`。配置、历史恢复和自动化示例见 [WebDAV V2 CLI 指南](configuration-guide.md#cli-webdav-v2-数据集)。

## 实用示例

### 示例 1：初始化工作环境并批量检查服务器状态

```bash
# 1. 导入现有的 SSH 配置
agent2ssh host import-config

# 2. 添加一组带标签的生产服务器
agent2ssh host add web1 --host 10.0.1.10 --user deploy --key ~/.ssh/id_ed25519 --tags production,web --env prod --role web --owner platform
agent2ssh host add web2 --host 10.0.1.11 --user deploy --key ~/.ssh/id_ed25519 --tags production,web --env prod --role web --owner platform
agent2ssh host add db1  --host 10.0.1.20 --user deploy --key ~/.ssh/id_ed25519 --tags production,db --env prod --role db --owner data

# 3. 检查所有主机的连通性
agent2ssh ping web1 web2 db1

# 4. 在所有 production 服务器上并发检查磁盘使用情况
agent2ssh exec-multi --command "df -h" --tags production --json
```

### 示例 2：通过跳板机安全访问内网服务器

```bash
# 1. 添加跳板机
agent2ssh host add bastion --host bastion.example.com --user admin --key ~/.ssh/id_ed25519

# 2. 添加内网服务器，通过跳板机连接
agent2ssh host add internal-db --host 192.168.1.50 --user deploy --jump bastion --port 22

# 3. 验证连通性
agent2ssh ping internal-db

# 4. 执行命令（自动通过跳板机）
agent2ssh exec internal-db "pg_isready" --json

# 5. 创建本地端口转发，方便本地 GUI 工具连接
agent2ssh forward add internal-db --direction local --bind-port 5432 --target-host localhost --target-port 5432
```

### 示例 3：自动化部署工作流

```bash
# 1. 上传新版本包
agent2ssh sftp put web1 ./dist/app-v2.0.tar.gz /opt/releases/app-v2.0.tar.gz

# 2. 解压并部署（设置较长超时）
agent2ssh exec web1 "cd /opt/releases && tar xzf app-v2.0.tar.gz && ./deploy.sh" --timeout-secs 300 --json

# 3. 验证部署结果
agent2ssh exec web1 "curl -s http://localhost:8080/health" --json

# 4. 查看审计日志确认操作记录
agent2ssh audit --host web1 --limit 5 --json
```

---

## 执行控制

Agent2SSH 支持通过 daemon CLI 命令进行执行控制管理：

```bash
# 查看当前执行状态（gate 开关、执行限额、异常检测状态等）
agent2ssh status

# 暂停非 desktop 来源的 daemon mutation/execution 请求
agent2ssh pause

# 恢复执行
agent2ssh resume
```

`pause`/`resume`/`status` 需要 daemon 运行时使用，详见 [配置指南](./configuration-guide.md) 中的策略文件说明。

---

## 本地数据

所有配置和数据存储在 `~/.agent2ssh/` 目录下。详细文件布局和配置格式请参考 [配置指南](./configuration-guide.md)。
