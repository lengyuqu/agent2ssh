# WebDAV V2 对象清单与关联规则

核对基线 `c127ab0c7c26da000bdf82920995664156116e5b`。本页描述 WDV-02 的逻辑字段、映射和迁移边界。版本封装见 [协议契约](protocol.md)，凭据读写与事务见 [存储边界](storage.md)。

## 对象、归属和规范化

- 对象引用为 `{kind,id}`，`id` 是非零 UUID，`kind` 使用下表的拼写。身份作用域为数据集及对象类型。连接生命周期再以 `epoch` 约束。优先继承经本机校验的连接 `connection_id` 和记忆 `entry_id`；本地组/代理 ID、档案槽、片段/剧本名称、密钥位置和设置字段通过持久旁表映射。相同本地 ID 可存在于两个安装中。映射的服务、目标和数据集必须与本轮计划一致。
- 首次捕获为缺少身份的实体分配并暂存 UUID。确认提交后原子发布本地映射。每次扫描规范化业务字段，覆盖旧 CLI、编辑器和直接改文件的路径。可证实的重命名沿用 ID；若旧写入仅留下旧名消失和新名出现，按待核对处理。同名重建或重用已撤销标记必须用新 ID/epoch。缺失、解析失败和损坏分别处理，只有有依据的删除产生墓碑。
- 按对象比较字段。JSON 键序、无语义的本地集合序、序列化版本、文件时间、随机标签、密文和磁盘路径均留在适配层。保留组的显示序号、记忆顺序、路由顺序、命令步骤、参数和有顺序意义的策略。等价规范化须可重复，已有字段的解析失败进入阻塞或待核对状态。
- 设备默认账号由 G0 `embedded_ssh::resolved_username` 解析为显式账号或设备 `USER`（缺失时 `root`）。采集时记录有效账号，在本机解析不到可信账号时禁止自动关联。投影到另一台设备时写入已确认的有效账号，避免目标机环境隐式换人。

| kind | 身份及引用 | 默认范围 | 删除及本地投影 |
| --- | --- | --- | --- |
| `connection` | 经过校验的 `connection_id`、`epoch`；通过类型化链接引用组、下一跳连接、代理和密钥；凭据按 `credential.owner` 反查。SSH 目标是协议、地址、端口、登录账号及完整路由。 | 连接业务字段。 | 删除当前生命周期的配置及归属侧关系，确认有关凭据和上下文的处理。入站跳板依赖阻塞，须先移除引用。重建采用新生命周期，共用密钥和组继续保留。 |
| `group` | 数据集内 UUID 映射本地组 ID。系统默认组是目标侧保留槽。 | 名称、色值及排序。 | 默认组拒删。确认删除普通组时显式将选定成员重指默认组，涉及并发移动的成员单独解决。 |
| `proxy` | 数据集内 UUID 映射本地代理 ID；有效身份包括协议、地址、端口和账号。 | 业务字段及关联可迁移密码。 | 被连接或跳板引用时须先解决依赖。修改身份时暂停旧凭据归属，删除后清理本地槽位依事务处理。 |
| `managed_key` | 当地受管密钥映射至 UUID，已解析的公开密钥身份用于验证候选和去重；连接可共享同一对象。 | 可导出的受管密钥、公开部分及受控口令关联。 | 文件位置、命名冲突和权限由本地适配器处理。删连接只去掉对应引用，删除密钥要求全部反向引用解除。 |
| `credential` | 每个约束后的归属及用途独立 UUID、修订和状态。 | 可迁移的登录、su、代理、私钥口令；sudo 使用登录凭据。 | 仅明确清除才传播清除修订，目标端生成自己库的引用。 |
| `profile` | 每个连接生命周期的档案槽映射 UUID。 | 登录身份、系统、sudo/su 状态。 | 没有独立日常删除入口。连接删除使原档案失去活动归属，保留历史所需记录；未知状态不是墓碑。 |
| `memory` | 现有 `entry_id`，归属连接及 epoch，保留内容修订及父关系。每个连接有独立带版本的顺序关系。 | 正文、分类、标签、固定、归档、顺序和全部修订。 | 归档是新修订，恢复亦然。绑定失效后暂存历史，只有明确删除才发布墓碑。 |
| `snippet` | UUID 映射局部名称，按已确认映射跟随重命名。 | 文本、说明、收藏、参数。 | 删除明确的片段 ID；保存、导入阶段仅写定义。 |
| `playbook` | UUID 映射源定义，以本地名称定位，字段差异逐对象处理。 | 剧本文本、参数、顺序；风险覆盖另走行为设置。 | 删除明确的剧本 ID；定义和执行记录有独立边界。 |
| `preference` | 每个已知逻辑字段一项，UUID 映射设置槽。 | 仅使用下文白名单，经平台支持才投影。 | 明确重置到受支持的本地默认；未知字段和平台私有设置原样留本机。 |
| `behavior_setting` | UUID 映射设置槽或策略行；类型及作用域为有效键。可定位的字面连接引用用稳定 ID。 | 计划分项显示，人工确认后才应用。 | 删除或重置也要确认，避免使旧文件回退路径生效或无意扩大范围。 |

## 连接、组和路由

下列源字段均来自 [types.rs](../../src-tauri/src/types.rs)、[store.rs](../../src-tauri/src/store.rs)、[core.rs](../../src-tauri/src/core.rs)、[route_binding.rs](../../src-tauri/src/route_binding.rs) 和 [identity.rs](../../src-tauri/src/host_context/identity.rs)。

| G0 源字段 | V2 逻辑字段及规范化 | 写入与例外 |
| --- | --- | --- |
| `AppConfig.hosts[]` 的 `name` | `alias`，保留合法本地拼写及大小写，别名是显示和本地寻址属性。 | 主机添加、编辑或重命名走同一身份映射。别名变更同步更新跳板引用和本地凭据槽。重名时先定当地别名，经确认后保留两份或重命名。 |
| `host`、`port` | `protocol=ssh`、`address`、`port`。比较键去外围空白，DNS ASCII 字母折叠大小写，字面 IP 使用标准地址解析，带括号 IPv6 拆括号，保留实际可解析的 IPv6 scope。`None` 端口为 22，显式无效端口报告。 | 比较键不做 DNS 查询、IP 猜测或 CNAME 等价。保留 DNS 尾点以区分绝对名称和可能走搜索后缀的名称。`localhost` 或 IPv6 zone 等设备相关地址只用于候选核对。 |
| `user` | `loginAccount`，沿用有效账号规则，保留大小写。 | 空白显式账号按 G0 规则处理；缺少来源设备环境的 V1 导入须先选定账号。 |
| `group` | `groupRef`，按已校验的组映射。 | G0 会把空值和不存在的组归到默认组。迁移报告原始坏引用；适用默认组须可见。 |
| `jump_host`、`proxy_id` | `jumpRef`、`proxyRef`，解析每跳别名和代理 ID，保持完整链与每跳的代理归属。 | 链检查重复、环、超过现有五个节点上限及缺失引用。投影时按当地映射填回别名和代理 ID；无法解析的链暂停，不退成直连。 |
| `tags`、`env`、`role`、`owner` | 保留标签及三个可选业务属性。使用源验证后的字符串；保留标签大小写和字段特定空值语义。 | 用于筛选及策略/额度选择器。若更改会改变既有授权的适用范围，相关依赖进入人工确认。G0 `HostProfile` 没有独立备注字段。 |
| `key_path`、`password`、`passphrase`、磁盘专用 `su_password` | `managedKeyRef` / 当地待关联事项，以及按归属和用途反查的 `credential`。 | 云端只识别可迁移对象身份及缺失状态。填写本机路径、封存引用和 su 槽按下节。 |
| `risk_override`、`init_command`、`ai_allowed` | `behavior_setting` 的 `connection_risk`、`connection_init`、`connection_ai`，作用域含连接生命周期。沿用原有类型和默认值（`None`、`None`、`true`）。 | 自动同步保留已有行为状态，单独显示变更。对新连接，确认前无初始化命令、风险覆盖和 AI 授权，显式处置接入时会激活的行为。预览全程无登录及命令执行。 |
| `_host_context` | 既有标记的 `namespace`、`connection_id`、`epoch` 用于校验身份，结合本地绑定记录判断关系。 | 来源 namespace 可用于匹配证据；本地绝对安装路径、绑定句柄、挂起原因和 SSH 信任由目标环境重建。 |
| `groups[].{id,name,color,sort_order}` | `id` 是本地映射键。名称按现有清理规则，色值走组验证（缺省 `#4A6CF7`），保留 `sortOrder` 的整数值。 | `save_host_group_core` / `delete_host_group_by_id_core` 语义。组同名只能成为候选。 |
| `proxies[].{id,name,protocol,host,port,username,password}` | `id` 为本地映射键，`name` 去外围空白，协议 `http` / `socks5`，显式端口，地址按前述规范化，账号保留大小写；`password` 按凭据归属反查。 | `write_proxy_core` 语义中的省略保留、显式空值清除、非空替换。路由身份改变时复核。 |
| `schema_version`、`secrets_generation` | 本地读取和配对元数据。 | 目标写入由本地存储生成。 |
| `netcatty_origins` 的 alias 键与 `alias/source_digest/metadata_digest/credential_digest` | Netcatty 增量导入来源账本。 | 全部留在本机，随当地实体按现有规则更新。历史 `credential_digest` 仅属于原导入机制，跨库凭据比较只经受控存储进行。 |

组、代理和密钥使用本地映射和反向引用表校验。入口包含桌面/daemon 管理 API、CLI/MCP 的正常写入及配置文件扫描。对于 G0 的缺省字段，适配器保留合适的现有本地值；例如缺失的 `ai_allowed` 解码为旧默认值时，不能据此静默授权一个新的 V2 连接。

## 凭据与密钥

依据 [磁盘 su 存储](../../src-tauri/src/store/host_privilege.rs)、[提权用途](../../src-tauri/src/prompt_waiter/privilege/credential_use.rs)、[账户槽](../../src-tauri/src/secrets.rs) 和 [密钥库存](../../src-tauri/src/keys.rs)。归属关系由 `credential.owner` 指向连接、代理或受管密钥，宿主按归属反查。关联同时验证当前所有者、用途、有效账号、生命周期及路由/密钥依赖；凭据 ID 单独相等不足以移交所有权。

| 用途 | G0 提取及 V2 归属 | 当地写入或清除 |
| --- | --- | --- |
| `ssh_login` | 解析 `HostProfile.password` 的已验证本地引用（`host:<alias>`），归属连接及其有效登录账号。sudo 对已验证的同一登录账号共享这个槽。 | 改密或明确清除以一个修订同时影响 SSH 和该 sudo 路径；独立目标库自行重封存。 |
| `su`（`targetAccount`） | 磁盘 `SuRecord.revision` + 可选 `credential.{reference,endpoint}`，验证原槽、端点和目标账号。G0 只支持 `root`，槽为 `host-su-root:<alias>`，继续按连接生命周期约束。 | 保留修订且无 `credential` 的有效清除记录可作本地明确清除证据；旧备份缺字段或孤立槽只提报。跨账号/路由迁移仍需重新确认。 |
| `proxy_password` | 验证 `ProxyProfile.password` 及 `proxy:<id>`，归属代理有效身份和认证账号。 | 目标代理槽重封存，绝不取用其他连接/代理的密码。 |
| `private_key_passphrase` | G0 槽 `host-key-passphrase:<alias>`。V2 归属受管密钥，建立与使用连接的投影关系。 | 按目标端需要写入各使用连接的实际槽，确认输入确实属于这把钥匙。多条来源槽的值须在受控边界比较；不一致时待处理，避免任取其一。 |

- `present` 要求受控材料可用。`missing` 包括只剩 V1 标签、丢失文件和等待关联。`local_only` 表示范围排除。`cleared` 需要明确删除证据。锁定、读取或绑定失败是操作状态。仅前述 `cleared` 表达同步删除；关闭类别同步时保留既有远端状态。
- 受控比较同值时保留目标库的有效凭据和引用；首次无共同基线时发现不同值，保留两边待决定。密钥/凭据修订独立于宿主展示字段。只携带合成或真实认证材料的受保护值到加密包，客户端计划只含类型、归属、状态等脱敏字段。Tag、V1 指针、配对代次以及值派生摘要保留在相应本地边界。
- 密钥库存用目标侧受管目录和路径规则，按经验证的公开密钥身份及可用材料处理共享。重名异钥分配无冲突当地名称或暂停，由用户确认。Mac 大小写行为取决于本机卷，Windows 另有保留名称、大小写和路径分隔规则。私钥、匹配公开部分、当地权限及连接引用一起提交。设备路径仅在本机旁表使用。
- 外部路径（含 `~`、驱动器、UNC、符号链接）只列其所在本机的纳管候选。确认纳管后才导出可用材料，目标收到的是逻辑密钥 ID。硬件、代理专用或其他不可导出钥匙仅携带需求，提示重新关联。密钥的公开身份是认证公钥信息；主机信任决定和服务器指纹排除。
- 存储改动按现有登录/提权、密钥管理、连接凭据入口的 Keep/Clear/Replace 语义采集。迁移生成当地配对后再进 `guard_restore` 等既有一致性检查。

## 档案、共享记忆和命令定义

| G0 来源 | 同步及规范化 | 投影、变更入口与删除 |
| --- | --- | --- |
| `HostProfileSnapshot.{revision,identity,sudo,su,system}`，`SystemSummary.{name,version}` | 保留实际档案修订，首次无档案时保留缺席；`identity=root/user/unknown`，`sudo/su=available/unavailable/unknown`，可选系统字段分别比较。 | `host_profile_patch`、首次观测和受管提权结果。状态描述仅反映能力，实际执行继续走授权链。目标自己分配绑定和回执。 |
| `Entry.{id,first,later}`、`Revision.{id,content,pinned,archived}`、`Content.{title,body,category,tags}` | 保留稳定 ID、完整修订、Markdown 字节语义、分类、标签、固定、归档。顺序关系按连接保存条目追加次序，按现有历史规则保留已发布顺序。 | `host_memory_write` 的编辑、置顶、归档、恢复继续遵守限制；目标端发生重排时失效当地游标。保留 `MAX_BODY_BYTES=32 KiB` 和现有标题、归档、固定约束；同修订不同内容报损坏，不丢弃分叉数据。 |
| `Snippet.{name,command,description,favorite,params}` | 名称修剪，保留命令正文，说明按已有校验去外围空白；保留收藏和参数。 | `upsert_snippet` / `remove_snippet`；名称碰撞提示，不使用 G0 按名称覆盖的旧 helper。 |
| `Playbook.{name,description,steps,tags,risk_override,advanced_steps}` | 采用现有规范化（名称和描述修剪；简版步骤、标签去空），按顺序保留 `PlaybookStep.{command,description,params,capture_stdout_as}`。风险覆盖由 `playbook_risk` 行为设置承载。 | `load_playbook_documents` / `save_playbook_checked_core` / `delete_playbook_core`。校验 `playbooks` 与 `raw_definitions_json` 的镜像一致性。未知语义字段原样留当地并报告，禁止经已知字段投影后重写丢失。 |
| `PlaybookParam.{name,description,default,required}` | 片段和剧本共用参数形状，保持顺序和可选值。 | 运行期变量、执行回执、stdout 和历史不进入定义。导入只保存定义；疑似嵌入凭据的自由文本需先得到处理，预览只显示必要元数据。 |

对应实现见 [profile.rs](../../src-tauri/src/host_context/profile.rs)、[memory/model.rs](../../src-tauri/src/host_context/memory/model.rs)、[portable.rs](../../src-tauri/src/host_context/portable.rs)、[snippets.rs](../../src-tauri/src/snippets.rs) 和 [playbook.rs](../../src-tauri/src/playbook.rs)。

## V1 文件和设置投影

两种 V1 入口共用 [webdav_sync.rs](../../src-tauri/src/webdav_sync.rs) 的现行文件白名单，均可收集虚拟成员 `host-context.v1.json`。桌面 `Snapshot.version=1` 严格检查文件名、字节数和内容格式。CLI `sync_version.json` 列出 `path/bytes/sha256`，支持旧 `files/` 和不可变 `versions/…`，按 marker 校验整版再迁移。旧客户端和普通快照恢复的语义保留；迁移适配只有完整可校验输入才生成候选计划。迁移对“源没有该文件/对象”只生成缺席。

| 当前文件或载体 | 允许的 V2 来源 / 投影 |
| --- | --- |
| `hosts.json` | 逐字段适配如上。来源明文历史值仅在获准的受控迁移通道处理。只有原库能解引用时才导入材料；独有对象和本地有效凭据保持可用。 |
| `host-context.v1.json` | 虚拟成员，与同一归档中的 `hosts.json` 核对关联。`version/namespace/connections` 校验后，将 `alias/epoch/route/suspended/profile/entries` 投影身份、档案和记忆；旧 route digest 仅用于 V1 自校验，跨库重新计算业务链，挂起/待确认关系继续保留。 |
| `playbooks.toml` | 剧本文档经镜像验证和规则适配，风险覆盖须确认。 |
| `risk_rules.toml` | `blocked/high/medium.patterns`，按现有优先级与模式语义映射 `risk_rules`。有效 `policy.*` 存在时保持旧风险文件的闲置状态。 |
| `policy.toml` | `policy` 型行为设置；`risk` 同上，`approval.{mode,policies[]}` 与行 `name/hosts/tags/min_risk/command_pattern/requires_approval/ttl_secs` 精确验证。已有有效 TOML 优先。 |
| `policy.json` | 与 TOML 同一逻辑槽。只有缺少 TOML 时读取其有效配置，另一编码原样留本机，避免重置时意外切换声明。 |
| `execution_limits.toml` | `execution_limits` 型。`enabled/window_secs`、`default_{source,host,tag}_per_minute`、`default_{source,host,tag}_max_sessions`，以及 `{source,host,tag}` 各选择器下的 `per_minute/max_sessions`。有效映射和确认后投影，计数器及会话是设备运行态。 |
| `anomaly.toml` | `anomaly` 型。`enabled/window_secs/source_burst_threshold/sensitive_threshold/sensitive_patterns/after_hours_start/after_hours_end/after_hours_risks/diagnostic_error_threshold/diagnostic_cooldown_secs`。当地时区与检测记录留设备，生效前核对行为。 |
| `webhook.toml` | `webhook` 型只允许经确认迁移 `events` 及配置需求状态。现有 `url` 可在用户信息、路径或查询串带令牌，和 `secret` 一起留当地。保持目标端配置；新增激活需当地端点及用户显式确认。旧 V1 含此原文件，导入器只提取允许字段。 |
| `app_preferences.json` | 唯一 G0 已知字段 `closeWindowAction`（`minimize_to_tray` / `quit_application`），`preference` 白名单只包含该项。在显式支持该设置的投影上适用，默认最小化。Mac/WinUI 若无对应实现，保留当地行为并报告待适配。未映射的窗口坐标、设备路径、终端环境、系统集成及原生偏好继续留本机。 |
| `known_hosts.json` | 旧 CLI marker 容忍/跳过，现行桌面归档拒收。当地 SSH 信任独立维护。 |
| `secrets.enc` | 旧 CLI marker 容忍/跳过，现行桌面归档拒收。原凭据库仅通过受信存储解析。 |
| `snippets.json` | 旧 CLI marker 容忍/跳过，现行桌面归档拒收。WDV-06 从本地文件读取片段定义作为 V2 新范围；旧 marker 容忍的历史文件照旧跳过。 |
| `approval_policies.toml` | 旧 CLI marker 容忍/跳过，现行桌面归档拒收。作为当地旧审批配置保留；G1 行为迁移白名单从有效 `policy.*` 提取。 |
| `sync_version.json`、`files/`、`versions/`、桌面 envelope、`webdav_sync.json`、`webdav_sync_status.json`、`webdav_context_base.json` | 传输载体、目标和旧版关系状态。只用于读取校验和计划来源。 |

行为类型由当前 [policy.rs](../../src-tauri/src/policy.rs)、[risk_config.rs](../../src-tauri/src/risk_config.rs)、[limits.rs](../../src-tauri/src/limits.rs)、[anomaly.rs](../../src-tauri/src/anomaly.rs)、[notify.rs](../../src-tauri/src/notify.rs) 定义。所有生效改动、删除和回退均需显式范围确认；遇到未知配置字段或依赖失败保留目标原件。源的字面主机引用若能唯一解析，应用时改投影至当地别名；通配符、全量规则和无法唯一解析的选择器须预览实际影响，禁止将旧 alias 原样指向另一账号。

本机私有集合包括 `host_context/bindings.json`、档案/记忆持久化整文件及其回执、分页密钥、主机信任、密钥文件原路径、设备解锁材料、WebDAV 账号与同步口令、服务注册令牌、daemon/MCP 令牌、审批队列与审计、运行缓存和会话、命令历史、快照索引、事务日志、用户本地环境和外部路径。仅由明确的逻辑对象适配器生成 V2 内容，保留本地恢复包的隔离范围。

## 首次关联与反例

1. 先校验服务实例、规范化目标和数据集身份。已绑定 URL 返回其他数据集身份时整轮暂停。经用户选择把独立本地实体接入目标数据集时，在作用域内建立候选及映射。
2. 同一数据集且类型、ID、连接生命周期、有效账号和完整路由均相符时自动关联。此前确认的跨命名空间映射必须仍绑定本轮目标和同一身份/lifecycle。重命名和分组变化通常只更新显示属性；信任变化仅影响本机连接和挂起状态。
3. 缺少稳定映射时，以 SSH 协议、规范化地址、有效端口、大小写敏感登录账号和完整跳板/代理链列出候选。相同目标换路由、不同命名空间或多候选需人工选择，记录候选依赖。缺失/非法路由暂停绑定。组和片段、剧本同名最多提出候选；密钥同文件名但公钥身份不同应保留两把。两个独有对象默认加入并集。
4. 同 IP 或同别名但不同账号的连接可以并存，归属其上的密码、权限和记忆之间禁止关联。同 UUID 的不同数据集或不同生命周期无效；已知墓碑禁止离线旧端重活。代理/密钥/凭据归属改变先冻结依赖，用户明确选择当地重新绑定后才重新计划。相同凭据内容只能在所有权已确认后比较，用来避免无效重封存。
5. 无基线时不同值待决定。有基线时保留别名、分组、登录密码等独立字段的并行合法变更；改账号/路由与改凭据/记忆相遇时按依赖组暂停。删除遇并发更改或仍有活动引用时待处理。历史还原产生新修订，账号绑定仍需确认；处于范围排除和缺失的项保留原值。

样例位于 [关联向量](../../src-tauri/tests/fixtures/webdav_v2/objects/association.json) 和 [投影向量](../../src-tauri/tests/fixtures/webdav_v2/objects/projections.json)。两份目录是独立建立的本地目录视图，使用合成 ID、路径和文档。`association.json` 的 `left/right` 对象引用在各自目录内解析。`acceptedMappings` 仅记录预先在指定目标确认的少数对象，用于测试确定匹配；`cases` 对每对关联输出 `match/candidate/forbidden/unmatched` 及原因。`projections.json` 用独立输入、类型和期望标注出站、本地与待确认状态，供 WDV-06～09 和 WDV-18 后续消费。两者均是测试描述器。
