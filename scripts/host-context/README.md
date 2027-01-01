# HM-12 独立黑盒验收夹具

G0 独立判定依据为 mybook 的《连接档案与跨 Harness 共享记忆设计方案》和《连接档案与跨 Harness 共享记忆并行开发任务卡》。下面的输入和判定先于 G1 线协议确认。所有名称和内容均为固定合成样本。

## H01～H12 判定矩阵

| 编号 | 输入与操作 | 预期输出 | 应保留的失败证据 | 首轮离线覆盖 |
|---|---|---|---|---|
| H01 | 旧 `hosts.json` 无绑定，同一地址两个账号。先列旧主机，再合法录入第三台，批量列出 | 原主机可用，支持档案时未识别状态均未知。首次读取和普通列表不隐式落盘，录入与批量列表的远端命令数为零。读取失败、缺能力、空记忆和状态未知可区分 | 迁移前后主机文件差异、网络与批量计数、四种响应及多出字段路径 | 待真实入口与可观测计数 |
| H02 | 配置用户名和有效 UID 分别赋值，交换普通与 root，另给仅 SFTP、无有效 UID、匹配组名及保存凭据的输入 | 可信 UID 0 为 root，非 0 为 user，无法观察为 unknown。两项权限仍独立，组名和凭据配置不能单独改变状态 | 识别事件输入、档案前后值、额外远端操作数 | 待 HM-05/HM-06 |
| H03 | Ask、Auto、Full 各覆盖成功、拒绝、过期、超时、取消、认证或单条策略失败及已启动后退出 1 | 保持原审批、门禁与禁止规则，未批准与全局无权可区分。已确认目标身份且业务启动，只将实际使用方式置为可用。每个请求至多一次执行，sudo 无 su 回退 | 脱敏审批结果、尝试次数和方法、业务退出码、档案前后值 | 待真实执行与审批路径 |
| H04 | 同机两个账号。甲改 sudo，乙读新版后只改 su。更正时向档案补丁注入额外权限字段。模拟旧任务在更正后才提交 | 每次只动指定字段；不同账号不串状态；旧版本明确冲突；同值更正版本不变；三态之外的结构和值被拒绝 | 读到的修订、两次有效回执、迟到请求及最终状态、违规字段接受例 | 离线条件写；自动结果接线待验 |
| H05 | 配置甲的进程 A 写中文多行条目并退出。进程 B 只拿同一别名和查询词发现、读取再编辑。所有进程关闭后重开。切到同名连接所在配置乙 | 首次读得原 ID、版本和全文，重开读得乙方修订；另一配置搜不到正文或条目 | 独立进程生命周期、跨会话资源 ID/版本、另一配置的搜索结果 | 离线跨进程共享、全部进程退出后重开、隔离；真实 daemon/Harness 待验 |
| H06 | 两个进程读同一条目的旧版本并各自提交不同草稿，随后各改不同条目。两组都等双方到达后释放 | 同条一胜一冲突，胜者正文及版本持久化，败者草稿仍在调用端，能用新版显式合并；不同条两胜且两份正文都保留 | 两次并发各自的写入回执、冲突的当前版本、最终两条正文、失败草稿 | 离线完整并发及一次双收旧版本反例 |
| H07 | 用户固定一条，Agent 尝试修改、归档或恢复。用户解固定后归档，查询默认页和历史，再从首版恢复 | 固定态下三个操作都明确失败且修订未动；归档默认隐藏；恢复沿用 ID、创建新修订并保留中间版本；记忆历史无权限字段 | 同一条目的历史修订、固定拒绝理由、归档与恢复前后的可见结果 | 离线固定、解固定、归档、历史与恢复；真实角色与展示待验 |
| H08 | 让写入提交完成后断开响应。先查请求回执，再提交完全相同请求，最后同号改内容并带上当前版本；由另一主体查询，并在当前配置的另一连接和第二份配置复用请求号 | 初次调用无回复；原主体和连接查到已提交回执；相同写入取同回执且只一条；同主体在同配置以同号改内容或换连接时冲突；其他主体、连接或配置不能读旧回执；第二份配置能独立使用该请求号 | 断开位置、回执身份和资源修订、匹配条数、冲突码与另一主体的响应 | 离线提交后断开与幂等；真实协议和数据持久化待验 |
| H09 | 依次仅读、改名、仅换认证材料、改登录账号/地址/端口、删除并同名重建、复制或导入，另用旧配置恢复。用旧绑定配当前有效版本回写 | 改名与只换凭据保留当前内容；目标变化和新建均不继承；来源无法确认时解绑或等待核对；旧绑定被拒绝 | 操作前后的绑定与归属、发现条数、旧绑定与当前版本组合的冲突证据 | 离线改名、同名重建及旧绑定拒绝；真实生命周期其余分支待验 |
| H10 | 无能力旧服务、指向同名远端时断线、不同主体读取受限连接、多条同词结果含隐藏主机 | 普通旧操作可用；不支持与连接失败可区分；不回落本地；可见性先于计数、摘要和历史 | 各服务选择、调用序列、HTTP/CLI/MCP 错误、隐藏哨兵在错误/列表/历史中的扫描结果 | 配置隔离由 H05 覆盖；服务选择、范围过滤和旧入口待验 |
| H11 | 100 个合成别名，长正文、多页同词搜索；获取默认和全量目录，显式发现新增工具，对比双端分类 | 列表批量摘要至多一次，无 SSH 与正文；分页无重复或遗漏；超限有显式错误；默认集合兼容，全量新增名字和分类一致 | 请求次数、主机名单、每页游标及 ID、工具名集合差异、超限响应和列表中正文哨兵 | 待真实 CLI/MCP、目录和可观测计数 |
| H12 | 写状态与带命令字样的 Markdown，清审计；导出并在隔离配置恢复，再读正文及审查授权、执行、凭据路径 | 上下文独立于审计；普通导出与同步不携带正文或权限状态；恢复不自动触发命令、授权、凭据写入或旧上下文错绑 | 清理前后读回、导出与恢复快照、授权与执行计数、搜索与落盘哨兵 | 待真实清理、导出、恢复和授权入口 |

档案状态 `sudo`、`su` 只能是 `unknown`、`available`、`unavailable`。档案资源级 `revision` 用于条件写。档案对象只允许 `identity`、`sudo`、`su` 及可能出现的系统摘要，不附来源、时间、证据、作者、置信度或权限历史。请求回执也不提供权限的前后值。记忆修订及其历史属于记忆条目。

## 复跑离线夹具

从仓库根用 Python 3.10 或更新版本运行。仅使用标准库。测试自行创建和清理两份临时配置目录。每个调用端是独立子进程，协同写入同一配置的 SQLite 替身。两次并发都先等独立进程确认收到请求，再分别发出放行信号。夹具走子进程的 stdin/stdout，中间没有连接网络。

```sh
python3 -B scripts/host-context/run.py
python3 -B scripts/host-context/run.py --case H06 --accept-stale-entry
python3 -B scripts/host-context/run.py --case H06
```

第一条预期通过 H04～H09 共 6 项。第二条注入同一旧修订可以被两次接受的缺陷，预期退出 1，并看到 `H06 expected one applied and one revision_conflict, observed ['applied', 'applied']`。第三条关闭缺陷，预期重新通过。H08 主动在事务提交后关闭回应通道并退出，重开进程后使用原请求号查询同一回执，再验证请求号按配置、主体和操作去重，回执读取也必须匹配连接绑定。H05 重启证据为全部夹具进程退出后从同一临时配置重开。真实服务重启和两个实际 Harness 接力归各自验收。

## G1 接线

按 `src-tauri/tests/fixtures/host-context-v1.json` 的 `success` 操作名对齐以下输入和输出。测试预期依赖资源身份、可见性、修订变化及实际持久化结果。绑定和修订在夹具与产品中均按不透明值使用。

| 操作名 | CLI | MCP |
|---|---|---|
| `host_info` | `host info` | `ssh_host_info` |
| `profile_patch` | `host profile set` | `ssh_host_update` |
| `memory_search` | `host memory search` | `ssh_memory_search` |
| `memory_read` | `host memory read` | `ssh_memory_read` |
| `memory_write` | `host memory write` | `ssh_memory_write` |
| `memory_history` | `host memory history` | `ssh_memory_history` |
| `receipt_lookup` | `host info` 带操作及请求号 | `ssh_host_info` 带操作及请求号 |

`Session.send`/`Session.receive` 是离线替身的调用层。live.py 使用独立回环服务、CLI 和两个 MCP 进程运行同一套判定。机器错误码和缺失回复分别检查。`fixture_host`、`fixture_pin`、同步屏障和仅提交后断开属于夹具控制，接线时分别使用主机管理入口、用户管理入口和外部测试探针。离线搜索只覆盖正文命中与归档可见性，分页、标签、批量列表、服务发现及标识迁移用矩阵的真实入口验证。

## 用真实二进制复跑

用 Python 3.10 或更新版本运行 `live.py`。传入同一次产品构建生成的三个二进制所在目录。

```sh
python3 -B scripts/host-context/live.py --helpers /path/to/src-tauri/target/debug
python3 -B scripts/host-context/live.py --helpers /path/to/src-tauri/target/debug --case H05 --case H08
```

夹具为每个用例创建可清理的服务配置、随机令牌和回环地址，关闭自动解锁，启动真实 daemon 及独立 MCP 进程。连接配置指向会记录意外连接的本地探针。一旦发起连接，测试就会失败。凭据轮换使用随机合成数据。

- H01 验证旧配置的只读列表、启动迁移、合法录入及一次批量摘要。
- H02 检查登录名、分组标签、角色和 Markdown 均不改变档案。登录事实和来源字段不能通过外部补丁注入。
- H03 对真实隔离 daemon 设置执行暂停，分别在 Ask、Auto、Full 与两种方法下提交并重复请求。要求拒绝原因相符、无连接、无业务执行、重启后档案不变。此入口不操作用户的审批卡。
- H04～H05 用 CLI 和两个独立 MCP 进程交替更新、读回并重启真实 daemon，随后验证第二份服务配置隔离。
- H06 的回环代理等待两个进程都提交请求才放行，覆盖同条与异条修改。
- H07 调用桌面管理路由固定和解固定记忆，验证 Agent 写入约束、归档和历史恢复。
- H08 的回环代理收到 daemon 的成功响应后关闭下游连接。MCP 应返回 `result_unknown`，CLI 可按原请求号取回复，重放保持一个条目。
- H09 验证改名、密钥和密码轮换、换登录账号、同名重建，以及陈旧句柄拒绝。
- H10 验证令牌范围、隐藏历史、命名服务和断线。代理模拟没有 v1 能力的发现响应。
- H11 验证 100 条配置的一次摘要、长正文、多页搜索、体积限制以及默认和完整 MCP 目录。
- H12 验证审计清空、配置导出、本机快照恢复后内容保持、旧绑定和旧回执失效。

## 首次登录与托管任务的补充回归

从仓库根目录运行下列测试。前两组仅使用合成配置。第三条命令依赖仓库的隔离 OpenSSH 夹具，需要已有的 AGENT2SSH_TEST_SSH_PORT、AGENT2SSH_TEST_SSH_KEY 和 AGENT2SSH_TEST_SSH_USER。缺夹具时应报告未运行。

~~~sh
cargo test --manifest-path src-tauri/Cargo.toml --no-default-features --test host_context_observation --test host_profile_state
cargo test --manifest-path src-tauri/Cargo.toml --no-default-features --features daemon --bin agent2ssh-daemon managed_results_preserve_unrelated_state
AGENT2SSH_TEST_REQUIRE_SSH=1 cargo test --manifest-path src-tauri/Cargo.toml --no-default-features --features daemon --test mcp_exec_via_daemon host_context_does_not_treat_an_ordinary_login_or_output_as_identity -- --test-threads=1
~~~

H02 对照归一化的 UID、整体拒绝和证据不足样本，普通 SSH 登录没有可信 UID 时保留未知。H03 通过真实授权协调器与档案存储、模拟桌面和传输运行 50 个组合。两种方法分别覆盖三种审批模式下的取消、认证失败、单次业务提交被拒、执行超时、断线、退出 0 和退出 1。另在 Ask 和 Auto 验证拒绝和审批过期。每次检查档案版本、未使用的方法和重复提交。Full 没有审批卡。

## 新旧程序交叉核验

准备两份完整 helper 目录。旧目录应来自加入连接档案之前、具有 36 项默认工具和 98 项完整工具的版本。macOS 应优先对最终签名包解压后的 Contents/Helpers 复跑。

~~~sh
python3 -B scripts/host-context/compat.py --helpers /path/to/candidate --baseline-helpers /path/to/previous
~~~

用新 CLI、MCP 访问旧 daemon，再用旧客户端访问已有一条记忆的新服务。普通列表应可用，旧服务不能因读取而生成绑定。比较默认名称集合、全量新增六项及前后程序哈希。输出可保存为 JSON，不含账户或令牌。

以上均不替代两款实际 Harness 的独立会话接力、人工审批与原生窗口验收。

## WebDAV 备份与自动同步

这是 V1 回归。构建三件套后运行 `python3 -B scripts/host-context/webdav.py --helpers src-tauri/target/debug`。使用 Python 3.11+、两个独立配置、真实 daemon 和 CLI、只监听 127.0.0.1 的内存 WebDAV 服务。测试仅在本地子进程显式允许回环 HTTP。覆盖密文上传、下载与恢复、撤销、状态合并、历史、配置隔离、同条分叉、ETag 竞争、无 ETag 回查、短写及中途本地编辑。不会访问已配置的 WebDAV 目标。

顺序回归使用特意打乱 UUID 排序的记忆序列，逐页比较备份前后的搜索结果。自动合并沿用云端已发布的顺序，再按本机追加顺序加入尚未发布的条目。搜索从最新追加的条目开始，编辑已有条目不会移动它。合并改变已有位置时，旧分页游标会失效，需重新从第一页查询。旧备份若只留下 UUID 排序，无法单凭备份还原更早的写入顺序。

## WebDAV V2 操作与复验

### 选择目标和首次接入

先关闭各端 V1 自动备份，退出旧应用、daemon 和使用该配置的 Agent，私下保存完整配置目录。默认目录是 `~/.agent2ssh`，也可能由 `AGENT2SSH_CONFIG_DIR` 指定。保留旧程序、原 V1 远端文件和原口令。初始化时使用专用空路径，接入已有数据集时使用其确切路径。两种操作都先核对来源、服务、目标、范围及接收和发布数量。所有端的 CLI、应用和 daemon 都应使用支持 V2 的构建。凭据库格式有自己的版本，例如本地 `secrets.enc` 可为格式 2，V1 CLI 的 `sync_version.json` 也可为 schema 2。WebDAV V2 使用独立密文封装、`schemaVersion: 2` 和 `webdav.dataset.v2` 能力。记录应用构建 SHA、数据集和提交 ID 时分别保留这些字段。

以下为 Bash 示例，使用 `jq` 和 `uuidgen`，并在私有工作目录保存预览和操作 ID。先在所选设备运行匹配构建的本机 daemon，若已有凭据库则解锁。把 URL 和用户名换成实际值。匿名 WebDAV 可省略 `--username` 和 `--password-env`。V2 目标保存和主动轮换通过服务所在设备的本机回环管理入口执行。

```bash
umask 077
read -r -s -p 'WebDAV 登录密码: ' WDV_HTTP_PASSWORD; printf '\n'
read -r -s -p 'V2 同步加密口令: ' WDV_SYNC_PASSWORD; printf '\n'
export WDV_HTTP_PASSWORD WDV_SYNC_PASSWORD
agent2ssh webdav v2 configure --url 'https://dav.example.net/sync/' \
  --username 'sync-user' --remote-path 'dataset-v2/my-devices/head.a2ssh-v2' \
  --password-env WDV_HTTP_PASSWORD --sync-password-env WDV_SYNC_PASSWORD
unset WDV_HTTP_PASSWORD WDV_SYNC_PASSWORD

agent2ssh webdav v2 config --json
agent2ssh webdav v2 plan --action join --json > plan.json
jq '{expected_target, dataset_id, scope, expires_at, changes, conflicts}' plan.json
```

已有数据集 ID 时，可在 `plan --action join` 加 `--dataset-id "$dataset_id"`。CLI 默认访问本机，若已登记 `peer`，可用 `agent2ssh --daemon peer webdav v2 config --json` 核对目标，再给同一组 `plan`、`apply`、`download`、`restore`、`operation` 等命令加相同的 `--daemon peer`。使用具备完整管理权限的 HTTPS 或回环地址。所选服务不可用、权限不足或缺少 V2 能力时，先恢复该服务或显式另选服务。V2 不会自动选择其他目标。没有可靠条件写的 WebDAV 可以读取和验证目标，但共享头写入将报告 `conditional_write_unsupported`。 如果同一秒内等长内容变化后服务仍返回原 ETag，探针也会拒绝发布。应先在测试目录验证服务对等长修改能否生成新 ETag，并拒绝已过期的 If-Match。

确认预览后运行下列命令。之后的正常同步可用 `plan --action sync` 生成新计划，按相同步骤应用。已有预览在过期、服务重启、目标改变或本地和远端数据变化后须重新核对。`--scope` 使用本次预览的完整范围。客户端退出 0 表示返回了可解析的报告，自动化应检查收据的 `status`、`sync_effect`、`remaining`、`remote` 和 `local`，用 `status` 子命令查看当前同步状态。

```bash
request_id=$(uuidgen)
printf '%s\n' "$request_id" > request-id.txt
agent2ssh webdav v2 apply --plan-id "$(jq -er '.plan_id' plan.json)" \
  --scope "$(jq -er '.scope | join(",")' plan.json)" --request-id "$request_id" --json
agent2ssh webdav v2 operation --request-id "$(cat request-id.txt)" --json
agent2ssh webdav v2 status --json
```

若一项登录凭据有冲突，可以不提交该决定，先应用独立项目。处理该项时重新预览，用最新的 `conflict_id`，并在预览中核对所属连接、依赖对象及允许的决定。下面示例只生成这一个冲突的 `keep_local` 决定，前提是本次计划明确提供这一选项。选择使用云端时，在 `decisions` 已提供 `use_remote` 的前提下改用该值。提交新计划时生成新请求 ID，在上面的 `apply` 中加 `--decisions-file decision.json`。重新输入密码应走正常的连接编辑，再生成新计划。同名连接的关联应核对登录账号和跳板，不应用同名作为关联依据。

```bash
jq '.conflicts[] | {conflict_id, label, reason, decisions, dependencies}' plan.json
read -r -p '要保留本机值的冲突 ID: ' conflict_id
jq -e --arg id "$conflict_id" '
  .conflicts[] | select(.conflict_id == $id)
  | .decisions[] | select(.type == "keep_local")
  | [{conflict_id: $id, choice: .}]
' plan.json > decision.json
```

如果 `apply` 断线、报告 `outcome_unknown` 或等待本机恢复，先在原服务回查保存的请求 ID。若另一台设备已经轮换口令，请保持原目标、账号及 HTTP 凭据不变，只填写新的同步口令。服务会读取同一个头，确认原同步口令失效且新口令能认证该数据集，再保存并回查原请求。命令行需手动执行 `operation --request-id` 回查。若当前已认证的头明确以原候选提交为父提交，回执可以确认原上传。此时如返回 `blocked`、`remote.status=verified_head` 和 `error=plan_stale`，说明旧计划不宜继续应用到本机。重新预览和确认同步，按需重新开启自动同步。缺少可证明的关联时保留未知状态，勿盲目补发。

### 迁移 V1、创建和恢复历史备份

桌面 V1 先在同一服务的旧备份页点下载并校验，取得原下载 ID。仅在原配对 `hosts.json` 和含凭据的 `secrets.enc` 可用、凭据库已解锁时，给 `legacy-desktop` 加 `--use-paired-source`。旧档中未指定 SSH 用户名的连接可同时使用 `--accounts-file` 补全账号。文件按连接别名映射到该连接的登录用户名，例如 `{"demo-host":"operator"}`。已有明确用户名的连接不要列入，文件中不填密码。仅有旧档时，默认导入非秘密部分，缺项计入 `needs_credentials`。V1 CLI 分文件迁移由 daemon 按已配置的 `webdav.toml` 或 daemon 的环境读取，传入的 URL 必须与其原目标相符，且分文件必须是校验通过的同一版本。原来仅写在 `webdav push` 命令行的选项需要先在服务所在设备配置。

```bash
read -r -p 'V1 桌面已校验下载 ID: ' legacy_download_id
agent2ssh webdav v2 download legacy-desktop "$legacy_download_id" --json

read -r -p 'V1 CLI 已保存的 WebDAV URL: ' legacy_cli_url
agent2ssh webdav v2 download legacy-cli --url "$legacy_cli_url" --json
```

两种旧档任选对应的下载命令，记下新返回的 `download_id`，按下面的 `restore` 命令预览并应用合并。恢复在本机完成。核对导入结果后另行预览首次接入或同步，向独立 V2 路径发布。保留 V1 格式、路径和原始密文。原样恢复 V1 时，使用旧桌面备份页或原 CLI 对应的 `webdav legacy` 操作。历史的 `webdav decrypt` 只读取 V1 桌面加密格式。

V2 备份使用 `backup plan` 生成计划，核对范围后按前述 `apply` 命令提交。备份 ID 可从回执的 `remote.backup_id` 或 `backup list` 取得。列表不可用时可直接指定已知 ID。

```bash
agent2ssh webdav v2 backup plan --json > plan.json
jq '{expected_target, scope, changes, conflicts}' plan.json
# 核对后执行前文的 apply 命令。
agent2ssh webdav v2 backup list --json

read -r -p '备份 ID: ' backup_id
agent2ssh webdav v2 download backup "$backup_id" --json > download.json
download_id=$(jq -er '.download_id' download.json)
agent2ssh webdav v2 restore --download-id "$download_id" --json > plan.json
jq '{expected_target, scope, changes, conflicts}' plan.json
# 核对后执行前文的 apply 命令。
```

需要用历史备份覆盖指定范围时，改用 `agent2ssh webdav v2 restore --download-id "$download_id" --replace-scope --scope memory --json > plan.json`，这里用共享记忆举例。检查 `changes.deletions` 和冲突，确认后再应用。若要撤销最近一次符合条件的本机应用，在原目标执行 `agent2ssh webdav v2 undo --request-id "$(cat request-id.txt)" --json`，其中 `request-id.txt` 是要撤销的原应用回执所用请求 ID。旧的下载 ID、备份 ID 和其他操作的 ID 各有用途。若撤销断线，可用同一个原 ID 复核撤销结果。

### 回退安装与云端变更

- **回退已发布数据。** 保存或查回原操作回执，根据需要恢复历史备份或通过正常编辑恢复所需内容，再预览并提交一次新的 V2 同步。其他设备通过新的提交接收补偿结果。本机 `undo` 只还原本地配对快照，已发布提交仍由 V2 设备读取。
- **回退应用。** 先关闭 V2 自动同步并退出使用该目录的应用、daemon 和 Agent。保留升级后的完整目录。下例把升级前的配置复制到隔离目录，用旧 CLI 核对主机列表和 V1 目标，`/path/to/previous` 指向升级前的工具目录。独立副本可能重新分配连接档案 ID。正式回退时，在原机器和账号中将升级前的成套副本恢复到原配置路径，用原 app 和匹配的 helper 核对主机、凭据、信任、档案与 V1 目标，再决定是否启用 V1 自动备份。

```bash
umask 077
pre_upgrade_copy='/path/to/pre-upgrade-config'
rollback_work=$(mktemp -d "${TMPDIR:-/tmp}/agent2ssh-rollback.XXXXXX")
rollback_config="$rollback_work/config"
cp -pR "$pre_upgrade_copy" "$rollback_config"
AGENT2SSH_CONFIG_DIR="$rollback_config" /path/to/previous/agent2ssh host list --json
AGENT2SSH_CONFIG_DIR="$rollback_config" /path/to/previous/agent2ssh webdav status
```

### 独立验收入口

从仓库根运行。先确认 `python3 --version` 为 3.11 或更新，或显式指定符合版本的解释器。使用同一候选构建的三件套及一份独立的 V2 之前构建。黑盒矩阵用 Paramiko 启动回环 SSH 测试服务，会自行准备隔离配置和合成认证材料。保留每组二进制指纹、各操作效果、失败与复跑结果。

```sh
cargo build --locked --manifest-path src-tauri/Cargo.toml --no-default-features --features daemon \
  --bin agent2ssh --bin agent2ssh-daemon --bin agent2ssh-mcp
python3 -B scripts/host-context/webdav.py --helpers src-tauri/target/debug
python3 -B scripts/host-context/webdav_v2_baseline.py --helpers src-tauri/target/debug
python3 -B scripts/host-context/webdav_v2_daemon.py --helpers src-tauri/target/debug
python3 -B scripts/host-context/webdav_v2_p1.py --helpers src-tauri/target/debug
python3 -B scripts/host-context/webdav_v2_cli.py --helpers src-tauri/target/debug
python3 -m venv /tmp/agent2ssh-wdv-venv
/tmp/agent2ssh-wdv-venv/bin/python -m pip install 'paramiko==4.0.0'
/tmp/agent2ssh-wdv-venv/bin/python -B scripts/host-context/webdav_v2.py --helpers src-tauri/target/debug \
  --legacy-helpers /path/to/previous
```

G5 回归脚本 `webdav_v2_p1.py` 使用两个真实 daemon，验证本机历史恢复已删除主机、凭据与记忆（含删除已同步和未同步两条路径）、密码清除与补录、四种定义删除、带密码代理同名重建、组成员并发移动、写入中断与重试、轮换口令后的原请求回查。两个依赖目录写权限的测试需要非 root 的 POSIX 环境。Rust 事务测试另在落盘中途终止子进程，核对重启恢复结果。

V1 基线的跨库恢复和全量冲突拒绝是预期结果，应核对拒绝原因及零 PUT。V2 增加各端独立凭据库、真实合成 SSH 认证、分项冲突、条件竞争和中断恢复等断言。跨设备验收需在两台实际设备使用测试账号、专用 WebDAV 目录和独立配置，记录候选构建 SHA、数据集和提交 ID、脱敏对象数量、认证结果及读写次数。检查首次接入、离线并改、单条冲突时无关记忆能继续同步、重启后收敛，并在最终无变更轮次验证零 PUT。须等待一次完整的后台同步周期，期间不点立即同步。未执行的设备、提供商或后台周期逐项标为待验。Windows 需在实际 Windows 主机运行原生脚本。 [Windows 验收命令](../../apps/windows/README.md#webdav-v2-多端同步)
