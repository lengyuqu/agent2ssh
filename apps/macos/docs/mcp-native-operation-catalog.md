# macOS MCP 原生操作目录

主窗口顶栏点「MCP 工具」，直接输入工具名。全局命令面板用 `>` 进入同一目录。选择结果只导航或预填。写入、执行、停止或处理审批时，在目标界面继续确认。

登记服务的命令面板只提供当前服务可用的原生入口。可按主机预填执行、连通性检查和 SFTP 表单，按完整 ID 定位任务、审批、剧本运行或会话，也可进入片段预览、审计、隧道、传输记录和容器管理。读写、关闭、停止和运行工具只进入相应页面或表单，后续操作由用户确认。没有映射的工具不会回到本机代为执行。

登记服务可按名称路由到 94 项操作。输入 `>ssh_connect 别名` 核对连接状态或准备保持连接，`>ssh_exec_multi 别名` 打开批量表单，`>ssh_sftp_write 别名 /绝对路径` 预填写入窗口，`>ssh_import_config` 打开服务机器上的配置路径表单。常驻环境和会话占用也以所选服务为准。

在支持扩展设置的登记服务中，`ssh_config_export`、`ssh_config_import`、`ssh_config_import_preview` 打开团队配置页，`ssh_sync_diff` 和 `ssh_sync_export` 打开 SSH 同步页，`ssh_doctor` 打开所选服务的只读诊断。具体能力取决于服务版本、授权与连接方式。命令面板不会自动上传、导入或覆盖文件。

`ssh_load_tools` 和 `ssh_events_subscribe` 由 MCP 客户端维护工具组及订阅游标，界面提供说明。

表格按 Rust `src-tauri/src/bin/agent2ssh_mcp/catalog.rs` 的注册顺序排列。专用表示原生界面内能完成对应用户操作。仅导航表示入口定位到相关界面或提供操作指引，协议精确参数可能超出原生交互。协议表示功能面向客户端会话。

在 `ssh_sftp_read` 或 `ssh_sftp_write` 后可用一个空格跟远端绝对路径，保留路径的大小写与内含空格。后台任务查询及停止入口可附完整 ID 进行只读定位。会话工具可按入口附会话 ID 或创建目标。常规搜索支持工具名和中英文关键词。

Base64 走当前服务 SSH 目标的受控 SFTP，要求 `sftp.content` 和 `sftp.content.bound_route`，上限 5 MiB。目标不存在时可独占创建。替换和追加从同目标的完整读取获取摘要。写入确认展示主机、原路径、变更类型、输入与预期文件的字节数和摘要。结果未知时可以只读核对原目标。远程工作流使用独立服务上下文，需额外支持 remote.workflow.advanced。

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
| `ssh_risk_check` | `core` | 专用 | 独立命令风险检查窗口，可指定主机，检查不会运行命令。 |
| `ssh_audit` | `core` | 专用 | 审计页查询与筛选。 |
| `ssh_sftp_read` | `core` | 专用 | Base64 窗口完整读取、分段、翻页及尾部刷新。 |
| `ssh_sftp_write` | `core` | 专用 | Base64 窗口独占新建、替换和追加，预览后确认。 |
| `ssh_sftp_ls` | `core` | 专用 | 独立文件管理或终端文件面板的远端列表，独立窗口可分类筛选。 |
| `ssh_sftp_stat` | `core` | 专用 | 远端文件属性，可定位路径并显式读取。 |
| `ssh_sftp_mkdir` | `core` | 专用 | 独立文件管理或终端文件面板新建文件夹。 |
| `ssh_sftp_rename` | `core` | 专用 | 独立文件管理或终端文件行重命名。 |
| `ssh_sftp_rm` | `core` | 专用 | 独立文件管理或终端文件行删除确认。 |
| `ssh_sftp_upload` | `core` | 专用 | 独立窗口可跨目录追加上传项。终端文件面板也可上传，按能力核对检查点。 |
| `ssh_sftp_download` | `core` | 专用 | 独立文件管理或终端文件面板选文件下载，支持按能力核对检查点。 |
| `ssh_session_open` | `core` | 专用 | M5-04 持久终端新建表单，面板仅预填 SSH 目标。 |
| `ssh_session_write` | `core` | 专用 | M5-04 持久终端详情启用写入并预览确认。 |
| `ssh_session_read` | `core` | 专用 | M5-04 持久终端详情确认消费读取，面板只选中会话。 |
| `ssh_session_close` | `core` | 专用 | M5-04 持久终端详情确认关闭。 |
| `ssh_session_list` | `core` | 专用 | 活动 → 会话 → 持久终端。 |
| `ssh_connect` | `core` | 仅导航 | 按别名定位主机栏，手动保持连接。 |
| `ssh_disconnect` | `core` | 仅导航 | 按别名定位主机栏，手动断开保持连接。 |
| `ssh_connection_status` | `core` | 专用 | 拓扑详情和连接诊断显示实际状态。 |
| `local_exec` | `core` | 专用 | 执行窗口单次运行，支持本机或所选服务的命名环境和可捕获的容器目标。 |
| `local_task` | `core` | 仅导航 | 打开 Agent 集成。通过 CLI 或 MCP 管理本机后台任务，登记服务面板不代为执行。 |
| `resident_session_open` | `core` | 专用 | M5-04 新建常驻 Shell 表单，面板只预填环境。 |
| `resident_session_exec` | `core` | 专用 | M5-04 常驻 Shell 详情确认命令后执行。 |
| `resident_session_close` | `core` | 专用 | M5-04 常驻 Shell 详情确认关闭。 |
| `ssh_exec_compare` | `ops` | 专用 | 批量执行的结果对比。 |
| `ssh_preview_exec` | `ops` | 专用 | 执行窗口的风险与策略视图预演当前草稿。 |
| `ssh_task_start_multi` | `ops` | 专用 | 批量执行 → 后台执行 → 确认启动。 |
| `ssh_transfer` | `ops` | 专用 | 查看状态、暂停和继续。远程服务窗口支持跨 SSH 主机的托管任务和重启后手动继续。 |
| `ssh_session_usage` | `ops` | 专用 | M5-04 活动 → 会话 → 占用。 |
| `ssh_sftp_batch` | `ops` | 专用 | 有序混合批次的预览、执行、遇错停止与回执查询。 |
| `ssh_sftp_file` | `ops` | 专用 | 文件面板和有序批次提供权限、路径、链接、搜索及 SHA-256 校验。 |
| `ssh_sftp_chmod` | `ops` | 专用 | 打开文件操作，选择 chmod 并确认权限。 |
| `ssh_sftp_rmdir` | `ops` | 专用 | 文件面板空目录删除确认。 |
| `ssh_sftp_rm_rf` | `ops` | 专用 | 文件面板目录递归删除确认。 |
| `ssh_forward_control` | `ops` | 专用 | 活动 → 隧道，选中规则手动启停和检查健康。 |
| `ssh_forward_add` | `ops` | 专用 | 新建单条或批量预览并创建多条隧道。 |
| `ssh_forward_list` | `ops` | 专用 | 隧道规则与统计。 |
| `ssh_forward_remove` | `ops` | 专用 | 隧道规则菜单手动删除。 |
| `ssh_playbook_save` | `ops` | 专用 | Playbooks 编辑定义并保存。 |
| `ssh_playbook_delete` | `ops` | 专用 | Playbooks 选定定义并确认删除。 |
| `ssh_snippet_run` | `ops` | 专用 | 按完整名称打开片段，选择多台主机、预览、逐项查看结果及重新预览失败项。 |
| `ssh_playbook_list` | `ops` | 专用 | Playbooks 窗口定义列表。 |
| `ssh_playbook_run` | `ops` | 专用 | Playbooks 选择剧本与主机后执行。 |
| `ssh_playbook_status` | `ops` | 专用 | 任务 → 剧本运行，选中运行显示结果与事件。 |
| `ssh_playbook_dry_run` | `ops` | 专用 | Playbooks 预演。 |
| `ssh_snippet_list` | `ops` | 专用 | 设置 → 命令片段。 |
| `ssh_snippet_save` | `ops` | 专用 | 设置 → 命令片段，新增或编辑。 |
| `ssh_snippet_delete` | `ops` | 专用 | 设置 → 命令片段，手动删除。 |
| `containers_start_service` | `ops` | 专用 | 活动 → 容器，手动启动有对应能力的运行时。 |
| `ssh_host_info` | `ops` | 专用 | 本机主机栏 → 连接档案。 |
| `ssh_host_update` | `ops` | 专用 | 本机主机栏 → 连接档案，编辑 sudo 和 su 的记录。 |
| `ssh_memory_search` | `ops` | 专用 | 本机主机栏 → 共享记忆，搜寻条目。 |
| `ssh_memory_read` | `ops` | 专用 | 本机主机栏 → 共享记忆，打开条目。 |
| `ssh_memory_write` | `ops` | 专用 | 本机主机栏 → 共享记忆，编辑、归档或恢复条目。 |
| `ssh_memory_history` | `ops` | 专用 | 本机主机栏 → 共享记忆 → 查看历史。 |
| `local_environment_inspect` | `admin` | 仅导航 | 从本机执行表单核对环境。程序版本通过对应机器的 CLI 或 MCP 查询，登记服务面板不代为执行。 |
| `ssh_list_daemons` | `admin` | 专用 | 设置 → 远程服务，列出本地和已登记服务。 |
| `ssh_import_config` | `admin` | 专用 | 导入窗口预览 OpenSSH 配置后导入。 |
| `ssh_remove_host` | `admin` | 仅导航 | 输入完整别名定位主机，另行确认删除。 |
| `ssh_gate_status` | `admin` | 专用 | 概览和顶部执行门禁状态。 |
| `ssh_approval_list` | `admin` | 专用 | 概览与审批侧栏。 |
| `ssh_approval_respond` | `admin` | 仅导航 | 定位审批栏或指定请求，人工核对后决定。可以脱敏复制或带入执行窗口。支持改写的请求可另行确认改写内容。 |
| `ssh_approval_policies_list` | `admin` | 专用 | 设置 → 审阅 → 审批策略，可编辑和确认保存。 |
| `ssh_approval_check` | `admin` | 专用 | 设置 → 审阅，用当前草稿进行匹配测试。 |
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
| `ssh_doctor` | `diagnostics` | 专用 | 服务监控 → 诊断，运行 CLI Doctor，查看完整结果或复制状态摘要。 |
| `ssh_metrics` | `diagnostics` | 专用 | 服务监控 → 运行指标，可比较已登记服务。 |
| `ssh_metrics_trend` | `diagnostics` | 专用 | 服务监控 → 指标趋势，选择窗口与粒度。 |
| `ssh_health_snapshot` | `diagnostics` | 专用 | 服务监控 → 健康快照，可读缓存或指定主机与超时后确认采集。 |
| `ssh_daemon_diagnose` | `diagnostics` | 专用 | 服务监控 → 诊断或设置 → 远程服务，对所选服务运行检查。 |
| `ssh_daemon_version_check` | `diagnostics` | 专用 | 在远程服务页选择服务并确认检查，查看版本、兼容性、差异及后续操作。工具名后可附服务别名定位。 |
| `ssh_daemons_view` | `diagnostics` | 专用 | 设置 → 远程服务，查看本地和远程服务摘要。 |
| `ssh_events_subscribe` | `diagnostics` | 协议 | 活动 → 事件显示实时流，协议游标按客户端会话维护。 |
