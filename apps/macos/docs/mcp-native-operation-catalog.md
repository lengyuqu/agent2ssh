# macOS MCP 原生操作目录

主窗口顶栏点「MCP 工具」，直接输入工具名。全局命令面板用 `>` 进入同一目录。选择结果只导航或预填。写入、执行、停止或处理审批时，在目标界面继续确认。

表格按 Rust `src-tauri/src/bin/agent2ssh_mcp/catalog.rs` 的注册顺序排列。专用表示原生界面内能完成对应用户操作。仅导航表示入口定位到相关界面或提供操作指引，协议精确参数可能超出原生交互。协议表示功能面向客户端会话。第五阶段补齐的原生缺口为 SSH 文件完整 Base64 读写以及 M5-04 的会话创建与常驻执行。

在 `ssh_sftp_read` 或 `ssh_sftp_write` 后可用一个空格跟远端绝对路径，保留路径的大小写与内含空格。后台任务查询及停止入口可附完整 ID 进行只读定位。会话工具可按入口附会话 ID 或创建目标。常规搜索支持工具名和中英文关键词。

Base64 走本地注册 SSH 目标的受控 SFTP，要求 `sftp.content` 和 `sftp.content.bound_route`，上限 5 MiB。目标不存在时可独占创建。替换和追加从同目标的完整读取获取摘要。写入确认展示主机、原路径、变更类型、输入与预期文件的字节数和摘要。结果未知时可以只读核对原目标。M5-05 的远程来源工作流使用独立服务上下文。

| MCP 工具 | 工具组 | 原生覆盖 | 可达操作或边界 |
| --- | --- | --- | --- |
| `ssh_list_hosts` | `core` | 专用 | 主窗口主机栏、活动概览。 |
| `ssh_add_host` | `core` | 专用 | 新增主机表单，手动保存。 |
| `ssh_exec` | `core` | 专用 | 单机执行，保留预览及审批。 |
| `ssh_load_tools` | `core` | 协议 | 面板工具组和 Agent 集成解释作用域，MCP 运行时加载由客户端调用。 |
| `ssh_task_start` | `core` | 专用 | 单机执行 → 后台执行 → 确认启动。 |
| `ssh_task_poll` | `core` | 专用 | 任务 → 后台执行，选中任务读取增量输出。 |
| `ssh_task_status` | `core` | 专用 | 任务 → 后台执行，选中任务显示状态。 |
| `ssh_task_stop` | `core` | 专用 | 任务 → 后台执行 → 任务详情，手动停止。 |
| `ssh_task_list` | `core` | 专用 | 任务 → 后台执行，显示当前令牌可见的任务。 |
| `ssh_task_result` | `core` | 专用 | 任务 → 后台执行 → 任务详情，查看完成结果。 |
| `ssh_exec_multi` | `core` | 专用 | 执行窗口直达批量执行。 |
| `ssh_ping` | `core` | 专用 | 执行窗口直达连通性检查。 |
| `ssh_risk_check` | `core` | 仅导航 | 执行窗口显示草稿风险与策略；独立请求参数在协议层。 |
| `ssh_audit` | `core` | 专用 | 审计页查询与筛选。 |
| `ssh_sftp_read` | `core` | 专用 | Base64 窗口完整读取并复制；字节或行范围参数在协议层。 |
| `ssh_sftp_write` | `core` | 专用 | Base64 窗口独占新建、替换和追加，预览后确认。 |
| `ssh_sftp_ls` | `core` | 专用 | 终端文件面板远端列表。 |
| `ssh_sftp_stat` | `core` | 仅导航 | 终端文件行显示类型、大小和时间，高级文件菜单按能力显示其他字段。 |
| `ssh_sftp_mkdir` | `core` | 专用 | 终端文件面板新建文件夹。 |
| `ssh_sftp_rename` | `core` | 专用 | 终端文件行重命名。 |
| `ssh_sftp_rm` | `core` | 专用 | 终端文件行删除确认。 |
| `ssh_sftp_upload` | `core` | 专用 | 终端文件面板本机选文件上传。 |
| `ssh_sftp_download` | `core` | 专用 | 终端文件面板远端选文件下载。 |
| `ssh_session_open` | `core` | 专用 | M5-04 持久终端新建表单，面板仅预填 SSH 目标。 |
| `ssh_session_write` | `core` | 专用 | M5-04 持久终端详情启用写入并预览确认。 |
| `ssh_session_read` | `core` | 专用 | M5-04 持久终端详情确认消费读取，面板只选中会话。 |
| `ssh_session_close` | `core` | 专用 | M5-04 持久终端详情确认关闭。 |
| `ssh_session_list` | `core` | 专用 | 活动 → 会话 → 持久终端。 |
| `ssh_connect` | `core` | 仅导航 | 主机栏或拓扑的交互连接，MCP 保持连接生命周期由协议层控制。 |
| `ssh_disconnect` | `core` | 仅导航 | 主机栏或拓扑的连接操作，MCP 保持连接按其协议关闭。 |
| `ssh_connection_status` | `core` | 专用 | 拓扑详情和连接诊断显示实际状态。 |
| `local_exec` | `core` | 专用 | 执行窗口本机或命名环境的单机执行。 |
| `resident_session_open` | `core` | 专用 | M5-04 新建常驻 Shell 表单，面板只预填环境。 |
| `resident_session_exec` | `core` | 专用 | M5-04 常驻 Shell 详情确认命令后执行。 |
| `resident_session_close` | `core` | 专用 | M5-04 常驻 Shell 详情确认关闭。 |
| `ssh_exec_compare` | `ops` | 专用 | 批量执行的结果对比。 |
| `ssh_preview_exec` | `ops` | 专用 | 执行窗口的风险与策略视图预演当前草稿。 |
| `ssh_task_start_multi` | `ops` | 专用 | 批量执行 → 后台执行 → 确认启动。 |
| `ssh_transfer` | `ops` | 专用 | 任务的文件传输分段查看状态、取消和续传，从终端文件面板发起。 |
| `ssh_session_usage` | `ops` | 专用 | M5-04 活动 → 会话 → 占用。 |
| `ssh_sftp_batch` | `ops` | 仅导航 | 原生所选文件批处理预检后确认，通用有序混合 RPC 批次在协议层。 |
| `ssh_sftp_file` | `ops` | 仅导航 | 高级文件菜单查看权限、路径和搜索；旧服务可在批处理中校验。 |
| `ssh_sftp_rmdir` | `ops` | 专用 | 文件面板空目录删除确认。 |
| `ssh_sftp_rm_rf` | `ops` | 专用 | 文件面板目录递归删除确认。 |
| `ssh_forward_control` | `ops` | 专用 | 活动 → 隧道，选中规则手动启停和检查健康。 |
| `ssh_forward_add` | `ops` | 专用 | 新建隧道表单。 |
| `ssh_forward_list` | `ops` | 专用 | 隧道规则与统计。 |
| `ssh_forward_remove` | `ops` | 专用 | 隧道规则菜单手动删除。 |
| `ssh_playbook_save` | `ops` | 专用 | Playbooks 编辑定义并保存。 |
| `ssh_playbook_delete` | `ops` | 专用 | Playbooks 选定定义并确认删除。 |
| `ssh_snippet_run` | `ops` | 专用 | 命令片段设置 → 参数执行 → 单主机预览和执行。 |
| `ssh_playbook_list` | `ops` | 专用 | Playbooks 窗口定义列表。 |
| `ssh_playbook_run` | `ops` | 专用 | Playbooks 选择剧本与主机后执行。 |
| `ssh_playbook_status` | `ops` | 专用 | 任务 → 剧本运行，选中运行显示结果与事件。 |
| `ssh_playbook_dry_run` | `ops` | 专用 | Playbooks 预演。 |
| `ssh_snippet_list` | `ops` | 专用 | 设置 → 命令片段。 |
| `ssh_snippet_save` | `ops` | 专用 | 设置 → 命令片段，新增或编辑。 |
| `ssh_snippet_delete` | `ops` | 专用 | 设置 → 命令片段，手动删除。 |
| `containers_start_service` | `ops` | 专用 | 活动 → 容器，手动启动有对应能力的运行时。 |
| `ssh_list_daemons` | `admin` | 专用 | 设置 → 远程服务，列出本地和已登记服务。 |
| `ssh_import_config` | `admin` | 专用 | 导入窗口预览 OpenSSH 配置后导入。 |
| `ssh_remove_host` | `admin` | 仅导航 | 面板列出说明，主机栏右键进入独立确认。 |
| `ssh_gate_status` | `admin` | 专用 | 概览和顶部执行门禁状态。 |
| `ssh_approval_list` | `admin` | 专用 | 概览与审批侧栏。 |
| `ssh_approval_respond` | `admin` | 仅导航 | 面板列出说明，审批侧栏逐条人工处理。 |
| `ssh_approval_policies_list` | `admin` | 专用 | 设置 → 审批策略。 |
| `ssh_approval_check` | `admin` | 仅导航 | 执行窗口显示所填命令的审批需求。 |
| `ssh_webhook_config` | `admin` | 专用 | 设置 → 通知，编辑和保存。 |
| `ssh_config_export` | `admin` | 专用 | 设置 → 配置同步 → 导入导出，另存配置文件。 |
| `ssh_config_import` | `admin` | 专用 | 设置 → 配置同步 → 导入导出，选择文件预览和确认。 |
| `ssh_config_import_preview` | `admin` | 专用 | 团队配置导入向导差异预览。 |
| `ssh_sync_diff` | `admin` | 专用 | 设置 → 配置同步 → SSH 同步，刷新差异。 |
| `ssh_sync_export` | `admin` | 专用 | 设置 → 配置同步 → SSH 同步，确认导出 include。 |
| `ssh_redact_rule_list` | `rules` | 专用 | 设置 → 安全，脱敏规则列表。 |
| `ssh_redact_rule_add` | `rules` | 专用 | 设置 → 安全，新增脱敏规则。 |
| `ssh_redact_rule_update` | `rules` | 专用 | 设置 → 安全，编辑选择的规则。 |
| `ssh_redact_rule_remove` | `rules` | 专用 | 设置 → 安全，手动移除规则。 |
| `ssh_redact_rule_reset` | `rules` | 专用 | 设置 → 安全，确认恢复默认规则。 |
| `ssh_highlight_rule_list` | `rules` | 专用 | 设置 → 终端规则，高亮列表。 |
| `ssh_highlight_rule_add` | `rules` | 专用 | 设置 → 终端规则，添加高亮。 |
| `ssh_highlight_rule_update` | `rules` | 专用 | 设置 → 终端规则，编辑选择的高亮。 |
| `ssh_highlight_rule_remove` | `rules` | 专用 | 设置 → 终端规则，手动移除。 |
| `ssh_highlight_rule_reset` | `rules` | 专用 | 设置 → 终端规则，确认恢复默认高亮。 |
| `ssh_algo_prefs_get` | `rules` | 专用 | 设置 → 连接，查看算法偏好。 |
| `ssh_algo_prefs_set` | `rules` | 专用 | 设置 → 连接，保存算法偏好。 |
| `ssh_algo_prefs_clear` | `rules` | 专用 | 设置 → 连接，清除算法偏好。 |
| `ssh_audit_export` | `diagnostics` | 专用 | 审计 → 导出，保留范围及保存确认。 |
| `ssh_doctor` | `diagnostics` | 仅导航 | 设置诊断及诊断报告提供产品状态；CLI 诊断结果保持文本形式。 |
| `ssh_metrics` | `diagnostics` | 专用 | 设置 → 诊断的运行指标。 |
| `ssh_metrics_trend` | `diagnostics` | 仅导航 | 设置诊断展示当前指标，指标时间序列需要协议窗口及粒度参数。 |
| `ssh_health_snapshot` | `diagnostics` | 仅导航 | 活动概览与设置诊断展示健康状态；结构化快照由协议返回。 |
| `ssh_daemon_diagnose` | `diagnostics` | 仅导航 | 设置远程服务可按服务刷新，结构化诊断由协议返回。 |
| `ssh_daemon_version_check` | `diagnostics` | 仅导航 | 设置远程服务展示本地及对端版本，结构化兼容性结果由协议返回。 |
| `ssh_daemons_view` | `diagnostics` | 专用 | 设置 → 远程服务，查看本地和远程服务摘要。 |
| `ssh_events_subscribe` | `diagnostics` | 协议 | 活动 → 事件显示实时流，协议游标按客户端会话维护。 |
