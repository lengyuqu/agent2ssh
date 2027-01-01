# WebDAV V2 凭据边界与本地事务

WDV-03 以 `c127ab0c7c26da000bdf82920995664156116e5b` 为核对基线。本文记录现有存储行为、双库探针及 WDV-07、08、12 接入所需的约束。下列旧入口行为以该基线为准。G3 已接入[本地事务](../../src-tauri/src/webdav_v2/transaction.rs)和[提交投影](../../src-tauri/src/webdav_v2/projection.rs)。

## 凭据从哪里读，写回哪里

| 用途 | 当前读取与使用 | 当前封存与 V2 绑定要求 |
|---|---|---|
| SSH 登录与 sudo | `store::internalize_secrets` 为普通 SSH 解析 `HostProfile.password`。SSH 认证过滤未解析的引用。受控 sudo 要求提示挑战的账号等于连接的登录账号，选用 `SaveTargetV1::LoginPassword`。 | `hosts.json.password` 指向 `host:<alias>`。V2 对同一连接、登录账号和已确认路由复用同一凭据对象。权限档案中的 sudo 状态独立于密码值。 |
| su | `DiskConfig` 分开解析磁盘上的 `SuRecord`。`HostCredentialBinding` 检查 endpoint、绑定版本与凭据引用。受控 `Su` 只接受当前契约支持的 `root` 目标账号。 | `host-su-root:<alias>` 与登录槽隔离。记录含 `revision`、引用和 endpoint 绑定。替换或迁移别名按目标槽重新封存，清除留下无凭据的修订。V2 验证目标账号和本地绑定后写入，其他目标账号留待支持。 |
| HTTP/SOCKS5 代理密码 | `store::internalize_secrets` 通过 `ProxyProfile.id` 解析密码；代理适配器在建立通道时使用对应的代理账号和密码。 | `proxies[].password` 指向 `proxy:<id>`。V2 按代理对象、协议、端点及账号绑定。经过跳板时仍按每条实际认证链的所属对象解析。 |
| 受管私钥 | `keys.rs` 管理配置目录下的 `keys/`。SSH 用本地密钥路径认证，另有自动查找普通密钥文件、证书和 SSH Agent 的路径。 | 私钥是文件。V2 按受管密钥对象标识和验证过的公钥身份关联，在目标端分配合规位置。多条连接可引用同一密钥。远端路径仅作为识别或迁移提示，不用来打开文件。 |
| 私钥口令 | `embedded_ssh::SshAuthentication::key_file` 将配置中的已解析口令或本进程记住的口令用于读取对应密钥。 | `hosts.json.passphrase` 指向 `host-key-passphrase:<alias>`，即使多个主机共用一份私钥，各主机槽位也可能不同。V2 比较前验证连接与密钥关联，按目标主机槽封存。进程内记住的口令只用于当前设备。 |

登录和代理的保存通常经 `store::externalize_secrets` 封存。su 由 `DiskConfig::prepare_su` 处理；通用 `store_secret`、`get_secret` 和 `delete_secret` 都排除 su 槽。已有的重命名、清除和删除走各自的本地保存入口。V2 的稳定 ID 映射应跟随被确认的连接、账号和路由，不能借用别名或相同地址推导绑定。同名重建是新生命周期，旧凭据、密钥关联和旧用凭据动作都不能自动沿用。相关入口见 [store.rs](../../src-tauri/src/store.rs)、[core.rs](../../src-tauri/src/core.rs)、[host_privilege.rs](../../src-tauri/src/store/host_privilege.rs)、[use_binding.rs](../../src-tauri/src/store/host_privilege/use_binding.rs)、[secrets.rs](../../src-tauri/src/secrets.rs)、[keys.rs](../../src-tauri/src/keys.rs) 和 [embedded_ssh.rs](../../src-tauri/src/embedded_ssh.rs)。

`CredentialUseService` 由 daemon 持有，用于受控任务或本地终端的一次性送入。任务侧绑定授权计划、经确认的账号、任务和执行通道。终端侧绑定原窗口、pane、连接代次和本地会话。使用时重新核对绑定及当前配置，按用途在 `with_bound_host_password` 中读取同一凭据库快照，验证文件代次、账户槽与 Tag，再在共享凭据锁内将值交给 `ProtectedCredentialReceiver`。调用方只收到状态或送达回执。同步不得经这个通道取值，也不触发登录、提示应答或审批。现有调用见 [credential_use.rs](../../src-tauri/src/prompt_waiter/privilege/credential_use.rs) 和 [use_binding.rs](../../src-tauri/src/store/host_privilege/use_binding.rs)。

### V2 的受控转换

- WDV-07 凭据适配器持有经确认的用途和对象绑定，重新读取本地配对，验证槽位、引用及凭据库代次。只有在此边界内按需解密、比较值和准备目标密文。沿用已配置的解锁方式；预览和探测不会初始化新凭据库。相同值沿用目标库现有条目；写入新值由目标库生成当地 Tag。密码等值只在内存里得出，向合并器传递 `equal`、`different` 或不可比较状态。基线保留受保护的修订关系及本地映射。
- WDV-08 受管密钥适配器验证受管位置、文件类型和私钥对应的公钥身份。在已确认的外部密钥纳管操作中可读取用户选择的来源。迁移内容通过受控适配器与 WDV-05 加密封装交换。解封和封存时的明文限制在经核对的服务进程和用途，使用后尽快清理。事务暂存及回退副本中的秘密用密文保存。实际发布到目标 `keys/` 时才创建应用使用的受管私钥文件，必须先落实 owner-only 权限；专用发布路径必须能清理中断留下的副本。
- WDV-05 封装适配器可在认证后的 V2 读写边界短暂接触可迁移材料。传输只处理密文。合并器消费比较结果，编排和本地事务消费进程内 `SecretHandle` 或已经封存的写集。句柄绑定配置身份、计划、对象、用途和已核对代次，作用域结束或代次变化即失效。句柄不序列化、不落盘，客户端只持计划 ID、分类状态与回执。
- 预览、错误、日志、HTTP、CLI JSON、MCP、通用解密工具和团队导出只接收脱敏数据。原始 `secrets.enc`、设备解锁材料、WebDAV 登录密码、同步口令、服务令牌、临时口令缓存、SSH 信任决定及受控动作句柄属于本机。传输认证和同步包加密分别使用相应配置，不加入可移植凭据集合。

| 情况 | V2 处置 |
|---|---|
| 有有效材料、身份匹配 | `present`。首次发现两端均有材料但值不同，保留原值并提示选择。只有经过可信关联的相同值才复用目标条目。 |
| 锁定、设备密钥不可用、读取失败、Tag 错配或配置代次不符 | 返回相应不可用或过期原因，保留此前的值与基线。阻塞受影响的依赖组。目标匹配或整包校验失败时停止整轮。旧本地配对门禁仍按原有规则执行。 |
| 缺失材料、V1 只有引用、文件丢失 | `missing` 或待补录。保留目标已存有效值。历史裸引用或无法证明归属的条目先由来源端合法补录或完成现有升级流程。 |
| 显式清除 | `cleared` 携带独立修订和用途，校验当前绑定与版本再删除相应槽位。单独清除 su 只动 su，保留登录密码和 sudo 所用的登录槽。仅在无其他引用时处置共享受管密钥。 |
| 硬件密钥、仅能经 SSH Agent 使用、外部路径尚未纳管或用户关闭凭据范围 | `local_only` 或待关联，仅传需求和可显示的身份信息。关闭范围期间保留本地与云端既有材料，不把未纳入项写为清除。 |
| 密钥重名、路径大小写差异或目标文件被占用 | 同名异钥分配合规且不冲突的新名或等待决定。目标端校验大小写、保留名、私钥与 `.pub` 两个位置，以及用于共享引用的公钥身份。占用或拒绝访问按发布失败处理，确保后续恢复可重试。不得原位替换另一密钥、悬空引用或推进对应基线。 |

## 本机多版本历史

同步协调器在确认计划仍有效后、消费计划和发布前保存本机版本。读取和调整保留数量与提交共用操作锁，访问本机目录时再取事务快照锁。每个目标有独立的加密索引和版本包，先写入版本包并回读校验，再原子替换索引，最后清理淘汰文件。若保护性写入失败，返回 HTTP 412 和 `local_backup_failed`，不提交本次同步。

索引丢失但磁盘上仍有历史文件时，停止写入并保留原件。归档只包含所选范围的活动对象和校验引用所需的依赖，范围顺序不影响去重。

恢复计划按原目标、数据集和历史范围验证，通过既有合并、删除确认和本地事务机制应用。恢复前保存当前数据，允许临时多留一个版本，以便在容量为 1 或恢复最早版本时仍能重放中断的事务。提交后清理，若清理中断，下次写入继续。对本机已经明确删除的对象，按删除修订派生新身份，同步改写依赖引用、凭据归属和记忆顺序。原删除记录保持有效，反复预览同一版本不会重复创建对象。事务撤销仍由 `webdav-v2/local/` 单独处理。

## G0 锁序

箭头表示先取得外层锁，再取得内层锁。文件锁是跨进程的 advisory lock。标记为短持的锁由内层函数自行获取和释放。

| 实际入口 | 嵌套与作用 |
|---|---|
| 普通主机保存、带 su 或受控登录写入 | 进程内 `hosts_lock()` 的 mutex → 独占 `.hosts.lock`（进入时尝试重放旧日志）→ `Publication::prepare` 独占 `.known_hosts.lock` → `.secrets.lock`。普通封存按账号短持凭据锁；`PreparedHostSuStore` 持凭据锁经过日志、密文写入和 hosts 发布。 |
| 受控密码读取、库口令替换 | `store_write_lock` → `.secrets.lock`。受控密码检查与送达使用共享叶锁，换库口令使用独占叶锁。通用凭据库写入口也可仅取凭据锁，例如单独改 WebDAV 相关凭据。 |
| 受管密钥 | 库存列表只取共享 `.keys.lock`；带引用的库存共享 `.hosts.lock` → 共享 `.keys.lock`。受保护的删除通过 `store_write_lock` → 独占 `.keys.lock`。生成、单独导入和普通删除各取独占 `.keys.lock`。Netcatty 应用先持 `store_write_lock`，再持 `.keys.lock`（写密钥时）、`.snippets.lock`（需要时），再进入已有 hosts 保存路径的信任和凭据锁。 |
| 桌面 V1、CLI V1 快照和配置模板 | 快照的捕获、应用和回滚共用 `hosts_file_lock`，并在调用 `portable::export` 或 `portable::apply` 时短持 `.known_hosts.lock`（分别共享、独占）。CLI V1 push/pull 外层另有 `.sync.lock`，网络阶段持此同步锁，hosts 文件锁用于本地读写区段。`.webdav_sync.lock`、`.webdav_sync_status.lock` 分别保护目标设置和状态文件。 |
| 配对快照及显式修复 | `config_pair` 的复制和索引无单独快照锁，由调用方持有 hosts 锁。普通提交在 hosts 替换后、清理日志前记配对索引。修复预览做只读检查；应用时重做预览并对比。丢弃日志只取原始独占 `.hosts.lock`；配对恢复取原始独占 `.hosts.lock` → 独占 `.secrets.lock` → `invalidate_for_restore_unlocked` 短持独占 `.known_hosts.lock`。直接取 hosts 锁允许处理日志异常。 |

配对修复与普通 hosts 保存的两个内层锁顺序相反。两条实际路径以同一把独占 hosts 锁互斥。V2 同时涉及这些资源时以 hosts 锁为统一外层，采用已验证的导入方向取得 keys，再进入信任与凭据层。持有任一叶锁时不重新进入获取 hosts 锁的公开入口。接入时为已持锁场景提供明确的内部入口。禁止把叶锁带入网络请求、用户确认或别的业务调用。版本检查须覆盖锁外阶段收到的编辑和解锁状态变化。相关入口见 [store.rs](../../src-tauri/src/store.rs)、[config_pair.rs](../../src-tauri/src/config_pair.rs)、[config_repair.rs](../../src-tauri/src/config_repair.rs)、[netcatty_import.rs](../../src-tauri/src/netcatty_import.rs)、[identity.rs](../../src-tauri/src/host_context/identity.rs)、[portable.rs](../../src-tauri/src/host_context/portable.rs)、[webdav_sync.rs](../../src-tauri/src/webdav_sync.rs)、[desktop_sync.rs](../../src-tauri/src/desktop_sync.rs) 和 [desktop_webdav.rs](../../src-tauri/src/desktop_webdav.rs)。

## G0 中断恢复和缓存现状

1. 普通 `save_config_inner` 预留 `hosts.json.tmp.<pid>`，读旧配置并准备身份变更。普通密码、口令和代理项可逐项更新 `secrets.enc`，早于提交日志。包含 su 变更或受控登录替换时，准备整份新密文并持凭据锁；hosts 临时文件完成写入、`sync_all` 和权限设置后，先写 `.commit.json` 再发布暂存密文。两路在写 hosts 临时文件之前均会处理身份发布。
2. 日志记录两份文件的目标哈希、凭据代次和 hosts 临时文件名。写新 hosts 前尝试保存 `hosts.json.bak`，随后原子替换 hosts 并使缓存失效，尽力复制 `hosts.json.pair`、`secrets.enc.pair` 并写 `config_pair_index.json`，最后清日志。索引可记录多条描述，但实际配对副本复用固定文件名。修复前必须按索引验证两份副本的哈希，旧索引记录不能当成可恢复的历史文件。
3. `hosts_file_lock` 进入时调用 `store_commit::recover`。目标 hosts 哈希已匹配时清尾；若 secrets 哈希不匹配，按现有协议放弃这条日志并保留当前 hosts；若 secrets 已匹配且 hosts 临时文件哈希正确，重放 hosts 替换并清日志；日志损坏或应重放的 hosts 临时文件缺失、被改时拒绝后续写入并保留证据。普通逐项封存早于日志，进程中断时可能留下当前 hosts 未引用的密文，或让旧引用与新内容版本不符。这个协议无法恢复 keys、上下文或基线等多文件状态。
4. `guard_restore` 根据当前账户槽和 Tag 决定载入配置的配对是否有效，可在锁定时检查磁盘元数据。异 Tag 硬拒绝；仅有历史引用时 V1 会告警并继续。此检查不证明能解出值。显式 `config-repair --restore-pair` 先撤销连接绑定，再分别替换 hosts 和凭据库；后一步报错时尽力写回旧 hosts。进程杀在两次替换之间不能依赖该错误分支自动回滚。V1 还原配置快照的回退也依赖错误分支；受管 key pair 先发公钥、后发私钥，可能在两个发布点之间中断。
5. 普通 `load_config` 不取 hosts 文件锁，也不先运行重放。它缓存含已解析凭据的配置，以路径和 mtime/长度识别变化，并检查解锁材料是否仍匹配。已有 hosts 发布、写入口重放、部分恢复与解锁入口会主动清理 hosts 缓存。\`ConfigCache::load_with\` 在持内部 mutex 时调用加载闭包，而凭据解析遇到环境变量解锁可进入凭据写锁。设计新读入口时须一起校验这个嵌套和写侧缓存失效的位置。密钥口令另有进程内缓存，库盐与解锁 key 也有缓存。默认 loopback daemon 启动做绑定初始化时会进入 hosts 恢复路径；该初始化失败时只告警，SSH 可以继续。上述读入口不能直接承担 V2 事务可见性保证。锁争用未在本卡实测。相关实现见 [store_commit.rs](../../src-tauri/src/store_commit.rs)、[config_cache.rs](../../src-tauri/src/config_cache.rs)、[secrets.rs](../../src-tauri/src/secrets.rs)、[keys.rs](../../src-tauri/src/keys.rs) 和 [agent2ssh-daemon.rs](../../src-tauri/src/bin/agent2ssh-daemon.rs)。

## WDV-12 接入条件

1. 锁内捕获本地一致视图，记录配置身份及代次、绑定、相关密文/密钥/上下文的受保护版本。出锁后读取远端和确认计划。只有回读过的远端提交可用于推进共同基线。远端写入成功而本地检查已过期时保留当地编辑，按已知远端提交重新规划。
2. 发布前在统一 hosts 外层锁下重查代次和依赖，准备一份新凭据密文、目标端引用、受管密钥、hosts、上下文、映射和分项基线。验证目标槽与 Tag、密钥及所有引用。将相配的旧代完整保存在仅本机可读的回退集中，创建跨文件日志后才允许发布。日志保存受保护写集的代次、路径、哈希和进度。密文暂存与回退信息只处理本地受管路径。至少在事务终结前保留可验证的前一代及待恢复记录。
3. 将日志恢复和可见性门禁接到 daemon 启动及 CLI/MCP/desktop 的相关读写入口。常规读者必须观察同一完整代次；在未完成恢复时等待或明确报告存储不可用。已有的 `.commit.json` 机制与 V2 多文件日志按互斥协议恢复，不能互相抢占待发布文件。各步按文件哈希和代次判定已完成、可重放、可回滚或待人工修复，重复运行没有额外副作用。锁内不得通过缓存路径反向获取其他叶锁。Windows 上保留现有有界重试语义；遇到仍被占用的文件时用事务日志保存可恢复状态，禁止降级成原位截断。
4. 只有整体发布、配对检查及结果核对完成，才能对外发布新代次、承认分项基线和完成回执。变更或回退时使本进程与独立进程的 hosts、凭据解析、受影响的口令缓存和上下文绑定代次失效。覆盖创建、替换、清除与别名迁移，验证重复恢复及并发读取。应用失败或撤销本地应用不自动回滚已发布的云端提交。

WDV-07 提供受控读取、等值比较、密文写集与目标引用。WDV-08 提供受管密钥写集和引用校验。WDV-12 统一发布、恢复和基线推进。G3 [事务测试](../../src-tauri/src/webdav_v2/transaction/tests.rs)覆盖密钥、凭据、主机、上下文、映射和基线的逐点中断、跨进程读取、回退与重放。显式撤销只作用于最后一笔仍匹配全部落盘结果的本地提交，云端头保持原样。磁盘满、权限拒绝、Windows 占用和回退后实际认证留给独立故障与平台验收。

## 双库探针

[webdav_v2_storage_probe.rs](../../src-tauri/tests/webdav_v2_storage_probe.rs) 为 A、B 建立独立临时 HOME 和配置目录，分别在独立进程中用不同合成主口令初始化库，同一别名、账号与地址分别通过正常 `save_config` 保存同一随机合成登录密码。关闭 OS 自动解锁，清除继承的 Agent2SSH 环境设置。随后在各自的新进程中执行以下断言。

- 两端生成的引用都有有效 Tag，A 和 B 的 Tag 不同。
- 本端引用通过本地配对检查，对端同名槽位的引用因内容 Tag 不同被 `guard_restore` 拒绝。
- 各自解锁后，本地引用均可经正常配置加载解析成最初的合成密码。验证前后 hosts 和库文件的字节保持一致。输出只包含断言结果。

```sh
cargo test -j 4 --manifest-path src-tauri/Cargo.toml --no-default-features --test webdav_v2_storage_probe
```

此探针验证独立库的 Tag 行为和现有本地配对拒绝。V1 真实 daemon 与 WebDAV 行为由 WDV-04 验证。V2 重封存和逐点中断另见[联测及复现步骤](protocol.md)。实际 SSH 认证和跨平台占用需独立验收。
