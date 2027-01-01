# Agent2SSH 0.8 · 服务访问契约 v1

**设计冻结稿 · 2026-12-28 · 运行时尚未接入。** 采用方案 B。共享 Rust 访问层由既有 daemon 承载。Swift / C# 通过本机接口消费同一业务契约。CLI / MCP 对既有独立调用复用同一 Rust 模块。保持现有二进制、协议和操作名。本目录不注册新 HTTP 路由，不宣告已支持的功能，不触发发版。

| 规范来源 | 负责的内容 |
|---|---|
| [model.schema.json](model.schema.json) | 跨端对照用 JSON Schema 2020-12。封闭元数据，约束字段、枚举、主机基数、资源类型、投递和结果组合 |
| [operations.json](operations.json) | 34 项操作的唯一编号表、方法、路径、业务目标、资源、远程门槛、交付端。业务体仍按 [现行 API](../../../docs/api.yaml) |
| [vectors.json](vectors.json) | 金样。结构判定和业务判定分两步。例中的地址、别名和 ID 均为合成数据 |
| 本文 | 序列化以外的不变量、兼容策略、责任边界和失败语义。现行线上字段与守卫以代码及 API 为准，差异先记录并阻断对应迁移 |

## 1. 谁负责什么

A 为入口所在机器的 daemon，B 为经 A 选择的执行 daemon，H 为实际 SSH 主机。运行时只允许 A 本地执行或 A → B 一跳。B 可同时为别的客户端充当入口，但收到绑定到自身的远端调用只能执行本地业务。SSH 跳板、网络隧道不增加业务跳数。**同一进程可以同时承担两种职责，没有第二个常驻程序。**

| 层 | 输入与输出 | 禁止事项 |
|---|---|---|
| 客户端适配 | Swift/C# 持有窗口选择与 UI 草稿。CLI 解析单次参数，MCP 按工具调用解析。传服务引用、业务参数，收类型化结果 | 不共享可变的当前目标，不发任意 URL，不用客户端标签授予权限 |
| 访问层 | 解析登记、绑定实例、生成能力视图、路由、流中继、错误归一、结果归属 | 不导入 AppKit/WinUI，不自行执行 SSH，不反向调用 A 的路由形成递归 |
| A 的进程适配 | Axum、鉴权、本地配置、连接池、WS/SSE 取消、生命周期、文件句柄 | 不把 A 的管理令牌转发给 B，不把 B 的令牌交给界面，不把 B 的路径当 A 路径 |
| 执行层 | 选中服务读取自己的主机、跳板、代理、密钥，执行现有 gate / limits / scope / risk / approval，生成任务、回执、审计 | 不信任调用方宣称的授权，不对同一业务动作执行两次，不代用户切目标 |
| 独立 Rust 适配 | 仅既有 CLI/MCP 允许的本地进程内或显式远程调用。与 A 链接同一访问层代码 | 不运行一个新代理，不伪装本地 daemon，不扩展现有进程内批准能力 |

逻辑模块建议从 `src-tauri/src/service_access/` 起步。`lib.rs` 导出纯类型、解析和策略，默认无特性构建可用。保持 Axum / WS handler、`AppState`、权限提取器和运行时资源表在 `bin/agent2ssh_daemon/`。把共享 HTTP 调用封装为可注入端口。`local` 调用已有应用服务，`registered` 调用固定的对端操作。只迁移有等价验证的分支。首期无需拆 crate、进程或引入 FFI。

## 2. 逻辑接口（四端共同约定）

以下是语义签名，Rust 可用泛型与异步方法，Swift/C# 用各自 DTO 和取消机制。没有要求客户端把整个 Context 或 Outcome 作为 HTTP JSON 发送。现有 `ExecRequest`、`ExpectedRoute`、审批体、WS 帧、SSE、文件块和返回值继续用原有编解码器。

```text
listServices(profile) -> RegistrySnapshot
applyService(expectedRevision, edit) -> Applied | Conflict | WriteUnknown
bind(selectionId, serviceRef, executionMode) -> BoundService | BindFailure
inventory(boundService) -> HostInventory
plan(boundService, operation, typedInput, caller) -> PreparedCall | Refusal
invoke(preparedCall, cancellation) -> (Outcome, typedResponse?)
attach(preparedCall, cancellation) -> (Outcome, DuplexStream?)
subscribe(preparedCall, subscriptionId, cancellation) -> EventStream
reconcile(originalContext, businessReceipt) -> (Outcome, typedResponse?)
release(selectionId, ownedHandles) -> ReleaseReport
```

- `RegistrySnapshot` 复用 `daemon registry list` 的 `snapshot {revision,entries:[{alias,origin,credential}]}`。`origin` 可空，`credential` 仅 `environment|token` 类型。编辑仍用 `daemon registry apply` 的标准输入，`expected_revision` 和 `add|edit|delete`。读只取脱敏快照。写冲突重新读取和确认，未知先回查。凭据不入命令行、消息、回执、日志、金样。`revision` 是不透明字符串，不能用文件时间或 UI 计数代替。
- `BoundService` 是不可变 `(selection_id, Binding, CapabilityView, HostInventory)`。`HostInventory` 包含过滤后的 `hosts` 和 `routes[{host,profiles,proxies}]`。以 `src-tauri/src/route_binding.rs` 的完整有序 `ExpectedRoute` 为准。主机别名、首项、跳板链及代理必须对应。缺失或有歧义时不可执行需绑定的操作。`BindFailure` 未建立 Binding，只回 `selection_id, reason, remote_code?, trace_id`，旧目标保持原样并明确标示。绝不构造虚假实例。
- `PreparedCall` 封装 `Context + 原业务体 + 对应路由快照 + 授权上下文引用 + 截止时间`。只在执行进程内构造，调用方不得自行拼装已授权对象。调用前再次验证尚未过期。`invoke` 的传输方式由操作表决定，禁止把业务参数解作任意代理路径。写请求只有一个发送者。
- `attach` 管理交互终端或文件附件的单一连接。建连确认和终端退出分开。`subscribe` 是单独的订阅，事件以 `EventScope + 原始事件` 交付。`release` 仅释放该选择拥有的订阅、附件或监听引用。受退出保护的资源先走确认流程。无隐式停服、取消已受理任务、清空其他客户端连接等副作用。
- `reconcile` 只能使用同一服务与同一主体可读取的现有任务、批次、传输、审批或审计查询，按业务 ID / 目标快照核验。查不到不等于未执行。没有可靠回执的即时执行保持未知，显示原目标和追踪 ID，交由用户核对。

## 3. 选择、绑定及生命周期

1. `ServiceRef` 只有 `{"kind":"local"}`、`{"kind":"registered","alias":"office-b"}`。CLI 的 `--daemon localhost` 和 MCP 既有工具的 `daemon_alias=localhost` 归一到本机。省略值沿用各入口的原有默认。显式空值、非法别名、重复或冲突选择均拒绝。保留精确大小写，允许含空格、符号和中文的合法别名。`localhost` 是保留值。SSH 主机名与服务别名独立，`local`、`local:<环境>` 按已有 `types::is_local_host` 语义走本机环境专用接口，绝不混入 SSH 主机集合。
2. 一个窗口、CLI 进程或 MCP 调用分别持有 `selection_id`。选择、重新绑定、按同名返回均生成新 UUID。`call_id` 每次调用唯一，`trace_id` 用现有 `X-Agent2SSH-Trace-Id` 传递。业务 `request_id`、终端 ID、审批 ID、任务 ID、传输 ID 按原契约独立存在。不能用 trace 或 call ID 冒充去重依据。四端不得写入 daemon 全局 `current_service`。
3. `Binding` 是联合类型。`via=daemon` 包含真实 A 的 `local_instance_id`，`via=standalone` 包含本次进程生命周期 UUID `process_instance_id`。`kind=local` 目标即入口，不得带 alias、登记版本或远端实例。`kind=registered` 必带 alias、`registry_revision`、`target_instance_id`。A 和 B 的实例 UUID 相同必须拒绝。UUID 为小写、非零。持久配置仅保存用户确定的登记和偏好，不能恢复进程内 Binding 作为新授权。
4. `CapabilityView.allowed` 为已知操作 ID 子集。有效能力是客户端支持、本地入口支持、A 登记范围、B 功能与令牌范围、连接条件的交集。缺字段按不可用，未知能力忽略。目标离线与无登记必须区分。能力只用于裁剪 UI 和提前拒绝，服务端仍按实际请求独立鉴权。
5. 请求与所有结果按 `selection_id + 完整 Binding + call_id` 关联，事件另比 `subscription_id`。同服务同名主机也要比路由。文件句柄、缓存、回执按配置身份、目标身份、授权主体、资源类型与 ID 分区。活连接再比实例。持久恢复只用已有稳定来源标识和回执，经重新绑定及主体、指纹校验后恢复，不跨配置目录、换址或重启盲目复用。
6. 状态为 `unbound → binding → ready → degraded / reselect_required → binding`，离开后 `closed`。切换先核对草稿、快速终端、传输和确认项，旧视图只在新绑定成功且选择仍最新时移交。取消或失败不换目标。登记版本或实例变化时禁用原写入与流，明确提示重选。暂时离线保留当前目标与未决结果。同一绑定可有限重读，恢复先取权威快照。晚到结果可以记入原上下文回执，不能写进新页面。
7. 原生端仅使用 `via=daemon`。CLI/MCP 的独立入口只对既有支持的 `inventory.list`、`exec.run` 建立 v1 `standalone` 适配，Rust 共用目标解析、范围判断、错误映射和对端传输，不要求本地常驻。远程独立模式先验证 B 的身份和兼容能力，直达 B 的服务端路径。`local` 进程内执行沿用原入口限制。其余命令维持经审计的兼容路径或明确不支持。执行模式在发送业务请求前选定，不对已发请求换路。既有 MCP 本机“不曾发送”回退仅保留在原操作允许且连接明确未建立时，重新做本机授权，不能从远程目标回退。

## 4. 线上映射

- 原生端按现有平台校验发现 A（本机 CLI、PID / 目录 / 实例、监听与凭据）。登记服务用 A 的 `POST /remote-workflow/bind`，原始 JSON 如 `{"alias":"office-b","registry":"r17"}`，其中 r17 仅为示意。A 使用登记凭据读取 B 的 `/health`、`/hosts`、`/remote-workflow/access`，检查 `remote.workflow`、实例及版本，绑定回包保留 `health, hosts, routes, terminal, files` 和可选授权位。不得把新模型的 `registry_revision` 原样当成线上字段名。
- 原生本机走 `local_path`。原生登记走 A 的 `/remote-workflow/{alias}/{registry}/{instance}` 加 `registered_suffix`，其中 instance 是 B。A 只向 B 的 `peer_path` 发业务请求。各段从原始值分别进行一次 URL 编码，路径里的空格、`/`、`#`、`%` 和查询里的 `+` 需往返。例 `lab / 华东+#` → `lab%20%2F%20%E5%8D%8E%E4%B8%9C%2B%23`。拒绝二次代理、任意方法、未知操作和未允许的 query。`inventory.list` 的登记 `/access` 是聚合，另读 B 的 `/hosts`。独立只列主机时按原 `/hosts` 范围过滤，执行前另取路由。
- 实例头 `X-Agent2SSH-Workflow-Instance` 绑定**本跳接收者**。原生 → A 用 A，A → B 或 Rust 独立远程 → B 用 B。保持既有路由的头适用范围，本机普通 handler 不盲加远程头。审批决定另带 `X-Agent2SSH-Approval-Instance` 指向审批所属实例。不能把 A 的凭据、作用域或实例头原样传 B。保留业务 `expected_route(s)`、`expected_playbook` 等前置条件。WS 按现有 `X-Agent2SSH-Terminal-Route` 提交路由。
- `WS`、`SSE` 在 API 文件中登记为 GET。文件附件在 A 的后缀为 `/sftp-attachment`，B 接 `/remote-service/sftp-attachment`。附属 SFTP 请求 A 侧按现有 `?host=` 传递，B 侧按现有 `X-Agent2SSH-Workflow-Host` 及 attachment 归属检查。`query` 指必要的目标参数，额外可用参数依各 handler 的白名单。事件首帧 `stream_connected`，保留心跳及丢帧提示。掉线、事件缺口或切换后先重新读取，不能假设所有配置都有推送事件。
- `client` 是适配来源枚举，不能替代审计 source。保留已绑定 MCP 来源、CLI 原始来源和现有原生中继 `native-remote` 的约束，中心按自身认证主体复核。现有代理会改写部分 source，不能让 CLI/MCP 假冒 GUI。若某路径不能保留来源或授权语义则留在原适配并登记差异，不得放宽权限。
- `operations.json` 仅定义 v1 移植面。`all` 要求四端，`native` 要求 Mac 和 Windows 各自交付能用的已授权路径，既有 CLI/MCP 同类操作保持回归。`none/one/many` 分别要求显式主机数组为 0、1、至少 1 且不重复。读取服务历史时不填虚构主机名。批量目标先冻结完整集合并按顺序逐主机比对路由，禁止把远端标签选择直接转交给另一份目录。任务和审批等按资源 ID 在所属服务解析真实目标。资源 ID 的具体格式仍沿用业务端点。`forwards.control` 的 v1 资源指单个已有规则，映射为 `ids: [id]`，仅处理 start/stop/restart/remove/probe。已有多规则控制与保存模板保留兼容路径，不拆成多次执行。

### 远程能力门槛

每行都叠加现行的主机、标签、命令、来源、管理员权限及业务判定。只列出额外条件，不定义万能的超级权限开关。

| remote_gate | 适用条件 |
|---|---|
| inventory / command / task | 可见库存与授权范围。执行和任务分别核对 `exec.bound_routes` 与 `exec.tasks.bound_routes` 等所需能力。任务读、停、批次回查校验资源所有者及可见主机 |
| terminal | terminal 授权、路由及端点能力，命令受限的登记不可打开交互终端 |
| attachment / file | files、`sftp.terminal`、`sftp.browser.attach` 或已有终端附件。按操作检查 `file_extensions`（含 `sftp.terminal.client_stream`），保持受限作用域拒绝与归属校验 |
| non_file / approval / usage | `non_file` 和双端授权。审批重写另需 `remote.workflow.approval_rewrite`，占用另需入口 `remote.workflow.session_usage` 和目标 `sessions.usage` |
| events | `remote.workflow.events`、既有非文件操作授权与 SSE。无流时按操作显式刷新 |
| management / connection | `management`、完整管理授权。连接变更还要 `remote.workflow.connection_control` 和预期路由 |

### 如何处理同一能力的两种部署方式

- 服务访问通道连接 A 与 B，可以复用现有 SSH 本地转发或直接使用已登记服务地址。访问层持有连接和订阅引用。没有显式创建隧道的请求时不得自动新增转发规则。B 上的普通业务转发只描述 B 与 SSH 对端之间的规则。
- 现有 CLI 或 MCP 已允许独立远程列主机和单次执行时，调用进入同一 Rust 目标解析与操作策略，使用本进程身份，不能伪造 A 的实例或先通过 A 发一次再直连。独立模式不提供依赖 A 的常驻流和资源表。其他旧命令的远程路径逐项列入兼容清单。
- 客户端在 A 上有缓存的服务能力，B 重启不代表授权延续。A 先比较登记修订和实例，再在业务请求上发送目标前置条件。旧实例确认窗不可借新绑定生效。资源释放按句柄拥有者执行，不按服务别名整批关闭。

## 5. 结果与重试

`delivery` 按**目标业务动作**判定。`not_sent` 有证据未派发，`sent` 已交出请求或不能排除派发，`replied` 收到可归属的目标响应。A 返回 502 不代表 B 未收到请求。`completed` 表示确认的最终业务响应，命令非零退出仍保留原 exit_code。`accepted` 表示已受理并有业务 ID 或已建立流，不代表异步任务成功。控制层 `Outcome` 不代替输出、命令错误或具体进度。

| 观察 | state / reason | 客户端动作 |
|---|---|---|
| 非法目标、无能力、策略拒绝 | refused / invalid_target、unsupported、denied | 明示原因，未派发不产生业务副作用 |
| 登记或实例变化、主机路由变化、资源冲突 | refused / registry_changed、instance_changed、route_changed、conflict | 仅在确认拒绝时如此报告，重读并重新选择或确认 |
| 读失败或可证实未提交的连接失败 | unavailable / offline、timeout、cancelled、bad_response | 同一绑定的只读操作允许有限重试或手动刷新 |
| 发送后写响应丢失、超时、取消、异常体或代理结果不明 | unknown / result_unknown | 查原目标的任务或回执，禁止自动重发，禁止切换执行位置 |

保留 HTTP 状态与原始 `remote_code`，例如 `remote_registry_changed`、`remote_instance_changed`、`remote_workflow_unsupported`、`remote_unavailable`，不能只按状态码推定副作用。`read` 可重读。`write`、`consume` 和 `attach` 默认不重放。`file` 按具体子操作判断，无明确只读证明按写处理。`subscribe` 允许新建订阅，同一窗口拒收旧流事件。SSH 断开后重新打开是新终端。共享连接、持久会话、共享同一交互终端是三种语义。v1 不引入共同键入或无条件断点接管。

### 绑定之外的失败和流结束

绑定未完成时没有有效 Binding。`BindFailure.reason` 沿用 Outcome 的 reason 集合，省略 `result_unknown`，因为绑定仅做只读发现。已建立的连接以 `selection_id + Binding + 流标识` 结束，区分主动关闭、对端退出、失联和目标失效。单次 WS 握手成功不代表后续输入已送达。未经明确支持，任何终端输入都不可重放。

业务体中的路径、ID 和路由在最终发出前进行交叉核对。`files.stream` 的资源 ID 是附件，传输 ID 来自原业务体，两个值不能互换。`tasks.lookup` 的资源是批次请求 ID。`approvals.approve` 与 `approvals.reject` 按审批 ID 和审批实例核对。`playbooks.run` 仅指绑定一个明确主机和已冻结定义的运行。流式附件、剧本和批次的持久回执各用原有字段和有效期，不增加全局无期限去重承诺。

## 6. 合约验证与演进

从仓库根目录运行静态核对。已有 Python 环境安装 jsonschema 4 和 PyYAML 6 时可直接使用 Python，或用 uv 临时隔离依赖。检查器不改写源码或启动 daemon。

```bash
uv run --no-project --with 'jsonschema>=4.18,<5' --with 'pyyaml>=6,<7' python contracts/service-access/v1/check.py
```

检查包括 44 个向量的顶层与指定类型、34 个操作的 ID 与 HTTP 映射、每项 0/1/2 主机及资源有无组合。OpenAPI 通配路由不能证明 Rust 允许具体操作。`decision` 是各端必须复验的预期值，结构检查不能代替语义判定。

- 以 `model.schema.json` 的 `$defs` 对应对象和顶层 `oneOf` 分别校验每条向量。必须开启 UUID 格式校验。`schema_valid` 是结构与静态组合，`decision` 是独立上下文的后续判定。`self-loop`、`reserved-host` 结构正确也要拒绝。三条旧事件与 `reference_event` 的绑定、选择、订阅任一不同立即丢弃。`accept` 仅表示此样例通过对应步骤，不意味着业务授权。`reconcile_only`、`rebind`、`show_offline` 指结果处理。
- 样例中的 `Context` 只含路由元数据。各操作的业务体和回包以现行 OpenAPI、Swift/C# DTO 和 Rust handler 为准。目标名、资源、预期路由与业务体必须一致。展示型错误不带原始响应体或密钥。首批四端固定同样的选择、路由和结果向量，原 HTTP 回包未知附加字段允许忽略。v1 规范化消息禁止未声明字段。
- 当前 0.7 客户端与接收 daemon 继续通过旧路径互操作。新旧组合缺实例或绑定能力时只保留原有合法的兼容操作。需要强绑定的动作不可用，不得伪造或改成本机。保留 CLI 退出码、JSON、MCP 工具名和默认 35 / 全量 95 清单。登记、流量与状态按服务隔离，运行时不可把未支持操作漏入默认路由。
- v1 变更由集成负责人先给出差异、旧客户端行为、固定样例及回退。破坏字段、重新解释枚举或授权语义须开 v2。新增线上接口时，接口实现、`docs/api.yaml`、能力探测、旧版回归同一批合入。发布号与协议版号相互独立。
