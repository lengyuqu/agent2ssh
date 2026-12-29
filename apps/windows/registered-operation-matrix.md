# Windows 登记服务 MCP 操作能力矩阵

按 Rust MCP 注册顺序逐项列出 96 个名称。Windows 命令面板有 94 个操作入口，其中包含专用窗口定位，以及 2 个协议说明。Mac 对照见 [原生操作目录](../macos/docs/mcp-native-operation-catalog.md)。[复算脚本](scripts/review-b19-operations.ps1) 同时核对 Rust、Windows 模型、Mac 目录与本表的工具名及顺序。

本表用于 0.7.0 对齐。夹具继承上批工具包报告的 CLI 和 daemon 0.6.0。实际功能按 broker 和目标服务声明的能力、登记权限及信任传输逐操作判定，0.7.0 的产品版本本身不能代替运行时绑定检查。空缺的共享契约在逐项限制中列出。

- **源码**表示查过目标视图、预填、字段、共享路由、后续动作与边界。尚未在本批实测该入口。
- **夹具 API**表示本批隔离双 daemon 和 Docker OpenSSH 验证了表中相应操作的合同或真实效果。SFTP 分块传输由 Windows 客户端模型驱动，覆盖预览、并行、暂停续传、冲突、取消和回执恢复。桌面 UI 的额外证据由复算脚本分项输出。
- **协议**表示只有说明。表单打开或预填只属于定位证据，相关操作执行必须独立验证。上一批的 95 项桌面遍历仍可运行。
- 确认项在提交前重新核对原登记、daemon 实例和适用的 SSH 路由。未知结果保留原标识，只可核对原结果。用户明确解除文件定位后才可改用其他路径。
- 文件后台队列可跨同一 Windows 应用进程内的文件窗口重开。未把该行为计作应用或 daemon 重启后的持久恢复。

| MCP 工具 | 工具组 | Windows 分类 | 登记入口 | 证据 | 预填、后续操作及限制 |
| --- | --- | --- | --- | --- | --- |
| `ssh_list_hosts` | core | 专用窗口 | 登记主机连接 | 源码 | 可选主机别名，打开同登记的主机目录并选中。目录与状态可读。 |
| `ssh_add_host` | core | 原生表单 | 新增 SSH 主机 | 源码 | 别名、地址、端口、用户、标签、服务端密钥路径。确认创建，返回登记服务响应。 |
| `ssh_exec` | core | 原生表单 | 单机执行 | 夹具 API | 预填完整别名并锁定路由。填写命令、超时、标准输入、原因和变更编号。先预览风险，再确认执行。未公开 force 和命令输出上限等 MCP 参数。 |
| `ssh_load_tools` | core | 协议说明 | 面板说明 | 协议 | 说明本次 MCP 客户端会话的工具组加载。 |
| `ssh_task_start` | core | 原生表单 | 启动后台任务 | 夹具 API | 别名绑定后台启动表单。预览风险，确认后读取新任务 ID。 |
| `ssh_task_poll` | core | 原生表单 | 读取后台任务增量输出 | 夹具 API | 完整任务 ID、输出位移、字节上限。显式读取 stdout 与 stderr 后更新游标。 |
| `ssh_task_status` | core | 原生表单 | 查看后台任务状态 | 夹具 API | 完整任务 ID，显式读取后台状态。 |
| `ssh_task_stop` | core | 原生表单 | 停止后台任务 | 源码 | 完整任务 ID，复核原对象后确认停止。结果由服务回执决定。 |
| `ssh_task_list` | core | 原生表单 | 后台任务列表 | 源码 | 读取保留任务，或者按完整任务 ID 定位。绑定网关无任务批次登记簿查询路由。 |
| `ssh_task_result` | core | 原生表单 | 查看后台任务结果 | 夹具 API | 完整任务 ID，显式读最终结果。 |
| `ssh_exec_multi` | core | 原生表单 | 批量执行 | 源码 | 预填一台主机，可明确多选，再预览、确认并查看逐主机执行结果。 |
| `ssh_ping` | core | 原生表单 | 检查 SSH 连通性 | 夹具 API | 预填一台主机，可明确多选和设置超时，再检查每台 SSH 连通性。 |
| `ssh_risk_check` | core | 原生表单 | 命令风险检查 | 源码 | 检查命令分类。指定主机时通过绑定执行预览评估其策略。 |
| `ssh_audit` | core | 原生表单 | 查询审计记录 | 夹具 API | 查询主机、Agent、决定、日期和关键词。管理页/活动入口可直达。绑定服务最多 5,000 条。 |
| `ssh_sftp_read` | core | 原生表单 | 分段读取 Base64 文件 | 夹具 API | 主机及远端绝对路径，分段/行范围/尾部读取校验回执摘要。至多 5 MiB。 |
| `ssh_sftp_write` | core | 原生表单 | 写入 Base64 文件 | 夹具 API | 独占新建，或读取原摘要后替换/追加。确认展示原摘要和结果摘要，支持对原目标只读核对。至多 5 MiB。 |
| `ssh_sftp_ls` | core | 原生表单 | 列出目录 | 夹具 API | 目录表单分页、名称筛选，或将原登记主机/路径带入文件窗口再连接。目录定位不启动传输。 |
| `ssh_sftp_stat` | core | 原生表单 | 读取文件属性 | 夹具 API | 绑定单项 stat，明确读取属性与结果。 |
| `ssh_sftp_mkdir` | core | 原生表单 | 新建目录 | 夹具 API | 预填绝对目录路径，确认独占创建，读取单项批次回执。 |
| `ssh_sftp_rename` | core | 原生表单 | 重命名文件或目录 | 夹具 API | 预填来源并输入新路径，复核来源、目标，确认重命名。 |
| `ssh_sftp_rm` | core | 原生表单 | 删除文件 | 源码 | 预填绝对文件路径，复核属性后确认删除文件。 |
| `ssh_sftp_upload` | core | 原生表单 | 上传本机文件 | 夹具 API | 小文件内容写入至多 5 MiB。分块窗口锁定所选路径，预览冲突后手动入队，可续传。 |
| `ssh_sftp_download` | core | 原生表单 | 下载到本机文件 | 夹具 API | 小文件内容读取至多 5 MiB，再由系统对话框另存。分块窗口按实选路径预览并入队，可续传。 |
| `ssh_session_open` | core | 原生表单 | 新建持久 SSH 会话 | 源码 | 指定 SSH 别名后确认创建新持久会话，检查 UUID。未公开复用现有 PTY 参数。 |
| `ssh_session_write` | core | 原生表单 | 写入持久 SSH 会话 | 源码 | 完整会话 UUID，确认消费前的输入内容，可发送仅换行的输入。 |
| `ssh_session_read` | core | 原生表单 | 消费一次持久会话输出 | 源码 | 完整会话 UUID，可设置等候毫秒数。确认消耗本轮输出，导航仅列举会话。 |
| `ssh_session_close` | core | 原生表单 | 关闭持久 SSH 会话 | 源码 | 完整会话 UUID，确认关闭。 |
| `ssh_session_list` | core | 原生表单 | 持久 SSH 会话列表 | 源码 | 读取列表。可附 UUID 定位会话。 |
| `ssh_connect` | core | 精确定位 | 登记主机连接 | 源码 | 定位主机，在登记连接窗人工点击保持。不同登记、令牌或路由不接替。 |
| `ssh_disconnect` | core | 精确定位 | 登记主机连接 | 源码 | 定位主机，在登记连接窗人工点击断开保持。不同登记、令牌或路由不接替。 |
| `ssh_connection_status` | core | 专用窗口 | 登记主机连接 | 源码 | 定位主机，查看实际保留连接、健康状况等。 |
| `local_exec` | core | 原生表单 | 在所选服务的环境执行 | 源码 | 由服务提供的命名环境或满足能力的容器。检查风险并确认运行。对未提供的环境拒绝回落。 |
| `resident_session_open` | core | 原生表单 | 新建常驻 Shell | 源码 | 由服务提供的命名环境。确认新开常驻 Shell。 |
| `resident_session_exec` | core | 原生表单 | 执行常驻 Shell 命令 | 源码 | 完整常驻 Shell UUID。可独立读取缓冲，确认执行命令。 |
| `resident_session_close` | core | 原生表单 | 关闭常驻 Shell | 源码 | 完整常驻 Shell UUID。先核对详情，再关闭。 |
| `ssh_exec_compare` | ops | 原生表单 | 比较多主机命令结果 | 源码 | 至少两个绑定主机，预览并确认实际执行后比较退出及输出。未提供导入现有结果的字段。 |
| `ssh_preview_exec` | ops | 原生表单 | 预览执行与审批策略 | 夹具 API | 主机、命令、超时。仅请求预览与审批策略。 |
| `ssh_task_start_multi` | ops | 原生表单 | 批量启动后台任务 | 源码 | 明确选择多台主机、命令。预览并确认，后续按任务 ID 检查；远端网关未开放登记簿查询。 |
| `ssh_transfer` | ops | 原生表单 | 管理跨主机文件传输 | 源码 | 按传输 UUID 查看及暂停、继续。跨 SSH 主机的交换可通过相应能力启动。该页未开放服务机器任意本地路径；Windows 客户端磁盘双向传输走登记文件窗。 |
| `ssh_session_usage` | ops | 原生表单 | 会话占用与配额 | 源码 | 查看登记服务会话占用及限额。 |
| `ssh_sftp_batch` | ops | 原生表单 | 有序 SFTP 批处理 | 夹具 API | 按选中顺序预览并提交，同批 ID 只读核对。文件窗支持逐项属性、读取、校验、删除。面板支持单主机混合步骤。首错停止。 |
| `ssh_sftp_file` | ops | 原生表单 | 高级文件操作与校验 | 源码 | 高级操作选项包括 home、resolve、chmod、readlink、copy、checksum、fingerprint、search。写入型操作需要确认。 |
| `ssh_sftp_chmod` | ops | 原生表单 | 修改权限 | 源码 | 填写八进制权限后预览并确认。 |
| `ssh_sftp_rmdir` | ops | 原生表单 | 删除空目录 | 夹具 API | 复核对象，确认删除空目录。 |
| `ssh_sftp_rm_rf` | ops | 原生表单 | 递归删除目录 | 源码 | 复核对象，确认递归删除。 |
| `ssh_forward_control` | ops | 原生表单 | 控制隧道或检查健康 | 源码 | 按完整 UUID 定位，可从隧道规则直达并复核定义。检查健康或确认启停、重启。面板为单条控制，未开放批量和保存停用规则的 MCP 参数。 |
| `ssh_forward_add` | ops | 原生表单 | 新增 SSH 隧道 | 源码 | 主机、方向、监听及目标端口。确认单条创建；面板未提供批量或跳板覆盖参数。 |
| `ssh_forward_list` | ops | 原生表单 | 隧道规则列表 | 源码 | 列出规则及服务支持的统计，可附 UUID 查看具体项目。 |
| `ssh_forward_remove` | ops | 原生表单 | 删除 SSH 隧道 | 源码 | 完整 UUID、精确规则详情、再次确认删除。 |
| `ssh_playbook_save` | ops | 原生表单 | 新增或编辑剧本 | 源码 | 可定位同名定义，基于已读定义编辑完整 JSON，确认保存并核对版本。 |
| `ssh_playbook_delete` | ops | 原生表单 | 删除剧本 | 源码 | 定位同名剧本，确认删除。 |
| `ssh_snippet_run` | ops | 原生表单 | 预览并执行命令片段 | 源码 | 定位同名片段，明确选主机、填参数、预览并确认运行。 |
| `ssh_playbook_list` | ops | 原生表单 | 剧本列表 | 源码 | 读列表，或以完整名称定位定义。 |
| `ssh_playbook_run` | ops | 原生表单 | 预演并运行剧本 | 源码 | 同名剧本、绑定主机、参数，预演并确认运行。 |
| `ssh_playbook_status` | ops | 原生表单 | 剧本运行详情 | 源码 | 完整运行 UUID，显式读该次运行及结果。 |
| `ssh_playbook_dry_run` | ops | 原生表单 | 预演剧本 | 源码 | 同名剧本、参数，只读预演并显示结果。 |
| `ssh_snippet_list` | ops | 原生表单 | 命令片段列表 | 源码 | 读取片段清单，可附完整名称定位。 |
| `ssh_snippet_save` | ops | 原生表单 | 新增或编辑命令片段 | 源码 | 打开已有定义或新建 JSON 定义，保存前确认。 |
| `ssh_snippet_delete` | ops | 原生表单 | 删除命令片段 | 源码 | 选择同名片段后明确确认删除。 |
| `containers_start_service` | ops | 原生表单 | 启动服务端容器运行时 | 源码 | 发现可用运行时，显式确认服务端启动。需要受信任连接与扩展管理。 |
| `ssh_list_daemons` | admin | 原生表单 | 登记服务列表 | 源码 | 所选服务与 broker 版本、登记别名列表。该入口不对其他登记逐一发请求。 |
| `ssh_import_config` | admin | 原生表单 | 导入服务端 OpenSSH 配置 | 源码 | 所选登记服务的绝对 OpenSSH 配置路径，展示目标后确认导入。基线绑定接口无导入差异预览。 |
| `ssh_remove_host` | admin | 原生表单 | 移除 SSH 主机 | 源码 | 完整别名，复核原定义和 SSH 路由后确认删除。 |
| `ssh_gate_status` | admin | 原生表单 | 查看执行门禁 | 源码 | 查询所选服务的门禁状态。 |
| `ssh_approval_list` | admin | 原生表单 | 查看待审批事项 | 夹具 API | 默认待审批列表；可按 UUID 定位，跨窗口可限定原主机。进入表单无审批提交。 |
| `ssh_approval_respond` | admin | 原生表单 | 审批或拒绝待办 | 源码 | 按完整 UUID 明确选择批准或拒绝。能力支持时可填替换命令，确认后发送。已变化的审批拒绝提交。 |
| `ssh_approval_policies_list` | admin | 原生表单 | 查看及编辑审批策略 | 源码 | 读取带版本的策略规则，重新核对后确认保存。 |
| `ssh_approval_check` | admin | 原生表单 | 匹配当前审批策略 | 源码 | 预填主机，按现行策略匹配命令，显示匹配回执。 |
| `ssh_webhook_config` | admin | 原生表单 | 配置 Webhook 通知 | 源码 | 登记通知表单设置 URL、事件与密钥，人工确认保存。保留未改密钥。 |
| `ssh_config_export` | admin | 专用窗口 | 登记团队配置 | 源码 | 团队配置专用窗口，配置范围和另存由用户确认。 |
| `ssh_config_import` | admin | 专用窗口 | 登记团队配置 | 源码 | 团队配置专用窗口，人工选文件、预览并确认导入。 |
| `ssh_config_import_preview` | admin | 专用窗口 | 登记团队配置 | 源码 | 团队配置专用窗口，通过人工选文件查看差异，不自动提交。 |
| `ssh_sync_diff` | admin | 专用窗口 | 登记 SSH 同步与诊断 | 源码 | SSH 同步专用窗口，在原登记服务读差异。 |
| `ssh_sync_export` | admin | 专用窗口 | 登记 SSH 同步与诊断 | 源码 | SSH 同步专用窗口，确认写入归属所选服务的 Include。 |
| `ssh_redact_rule_list` | rules | 原生表单 | 脱敏规则列表 | 源码 | 读取规则或按名称选择，展示详情。 |
| `ssh_redact_rule_add` | rules | 原生表单 | 新增脱敏规则 | 源码 | 录入脱敏规则字段，确认新增。 |
| `ssh_redact_rule_update` | rules | 原生表单 | 编辑脱敏规则 | 源码 | 按名称定位规则并确认编辑。 |
| `ssh_redact_rule_remove` | rules | 原生表单 | 删除脱敏规则 | 源码 | 按名称定位规则并确认移除。 |
| `ssh_redact_rule_reset` | rules | 原生表单 | 恢复默认脱敏规则 | 源码 | 显示恢复范围，明确确认重置。 |
| `ssh_highlight_rule_list` | rules | 原生表单 | 高亮规则列表 | 源码 | 读取规则或按名称选择，展示详情。 |
| `ssh_highlight_rule_add` | rules | 原生表单 | 新增终端高亮规则 | 源码 | 录入高亮规则字段，确认新增。 |
| `ssh_highlight_rule_update` | rules | 原生表单 | 编辑终端高亮规则 | 源码 | 按名称定位规则并确认编辑。 |
| `ssh_highlight_rule_remove` | rules | 原生表单 | 删除终端高亮规则 | 源码 | 按名称定位规则并确认移除。 |
| `ssh_highlight_rule_reset` | rules | 原生表单 | 恢复默认终端高亮规则 | 源码 | 显示恢复范围，明确确认重置。 |
| `ssh_algo_prefs_get` | rules | 原生表单 | 查看 SSH 算法偏好 | 源码 | 读取所选服务的 SSH 算法偏好。 |
| `ssh_algo_prefs_set` | rules | 原生表单 | 保存 SSH 算法偏好 | 源码 | 修改所选服务的算法偏好并确认。 |
| `ssh_algo_prefs_clear` | rules | 原生表单 | 清除 SSH 算法偏好 | 源码 | 确认清空偏好。 |
| `ssh_audit_export` | diagnostics | 原生表单 | 筛选并另存审计记录 | 源码 | 同审计筛选，再用系统另存为 JSON Lines 或 CSV。 |
| `ssh_doctor` | diagnostics | 专用窗口 | 登记 SSH 同步与诊断 | 源码 | SSH 同步/诊断专用窗口，显示绑定服务的只读 Doctor。 |
| `ssh_metrics` | diagnostics | 原生表单 | 查看当前运行指标 | 源码 | 读取所选服务实时指标。操作面板为单服务视图。 |
| `ssh_metrics_trend` | diagnostics | 原生表单 | 查看指标趋势 | 源码 | 选择 24h、7d、30d 或 all，只读趋势。基线绑定网关仅接受 period。 |
| `ssh_health_snapshot` | diagnostics | 原生表单 | 查看或主动采集健康快照 | 源码 | 读取上次快照；指定主机及超时并确认后采集。 |
| `ssh_daemon_diagnose` | diagnostics | 原生表单 | 检查登记服务连通性 | 源码 | 核对选中服务可达性、实例和登记信息。 |
| `ssh_daemon_version_check` | diagnostics | 原生表单 | 查看登记服务版本与兼容性 | 源码 | 核对所选服务的版本、能力及与 broker 的差异。 |
| `ssh_daemons_view` | diagnostics | 原生表单 | 登记服务概况 | 源码 | 读取登记别名、选中服务与 broker 摘要；该入口不汇聚所有远端实时指标。 |
| `ssh_events_subscribe` | diagnostics | 协议说明 | 面板说明 | 协议 | 说明订阅和游标归本次 MCP 客户端会话。 |
