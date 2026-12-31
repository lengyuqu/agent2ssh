using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

/// <summary>One row the command palette can show. Pure data so filtering is testable.</summary>
internal sealed record PaletteEntry(string Id, string Title, string Detail, string Group, string Keywords = "")
{
    internal string SearchText => $"{Title} {Detail} {Group} {Keywords}";
    internal string AccessibleName => $"{Title} · {Detail}";
    public override string ToString() => AccessibleName;
}

internal sealed record PaletteToolRoute(string Id, string Label, string? Capability = null,
    int MinimumHosts = 0, bool NeedsFilePane = false, string? Note = null)
{
    internal string? UnavailableReason(Func<string, bool>? supports, int hostCount, bool filePaneReady)
    {
        if (Id.Length == 0) return Note;
        if (Capability is { } capability)
        {
            if (supports == null) return "本地 daemon 尚未就绪。";
            if (!supports(capability)) return $"当前 daemon 未声明 {capability} 能力。";
        }
        if (MinimumHosts > hostCount) return $"需要至少 {MinimumHosts} 台已配置主机。";
        if (NeedsFilePane && !filePaneReady) return "请先打开当前 daemon 下已连接的 SSH 文件窗格。";
        return null;
    }
}

/// <summary>
/// PW25 / F72, F47. Filtering and the static command catalog. The palette only navigates,
/// pre-fills, copies a tool name or inserts a snippet — it never approves, deletes or executes.
/// </summary>
internal static class CommandPaletteModel
{
    internal const string ToolsGroup = "MCP 工具";

    internal static IEnumerable<PaletteEntry> HostEntries(HostEntry host)
    {
        string keywords = $"{host.Name} {host.Address} {host.Group} {host.Env} {host.Role} {host.Owner} 主机 ssh";
        yield return new("host:" + host.Name, $"定位主机：{host.Name}",
            $"在主机侧栏选中 · {host.Address}", "主机", $"{keywords} locate 定位");
        yield return new("connect:" + host.Name, $"打开 SSH 终端：{host.Name}",
            $"打开或切换到该主机的终端 · {host.Address}", "连接", $"{keywords} connect 连接 终端");
        yield return new("host-ping:" + host.Name, $"检查连通性：{host.Name}",
            $"在 Ping 页选择该主机，等待手动检测 · {host.Address}", "主机", $"{keywords} ping 连通性检测");
        yield return new("host-files:" + host.Name, $"查看文件：{host.Name}",
            $"在独立文件管理中浏览 · {host.Address}", "文件", $"{keywords} files sftp 双栏");
        yield return new("host-tunnels:" + host.Name, $"查看隧道：{host.Name}",
            $"只显示此主机的规则 · {host.Address}", "隧道", $"{keywords} tunnels forwards 端口转发");
    }

    internal static (string Action, string Name)? HostTarget(string id)
    {
        int colon = id.IndexOf(':');
        if (colon < 1 || colon == id.Length - 1) return null;
        var action = id[..colon];
        return action is "host" or "connect" or "host-ping" or "host-files" or "host-tunnels"
            ? (action, id[(colon + 1)..]) : null;
    }

    // Every action id the client dispatches; kept here so a test can prove none of them decides
    // an approval, deletes data or runs a command.
    internal const string SettingsPrefix = "settings-";
    internal const string ToolPrefix = "tool-";

    /// <summary>The complete shared Rust MCP catalog, independent of the current MCP profile.</summary>
    internal static readonly string[] ToolNames =
    [
        "containers_start_service", "local_environment_inspect", "local_exec", "local_task", "resident_session_close", "resident_session_exec",
        "resident_session_open", "ssh_add_host", "ssh_algo_prefs_clear", "ssh_algo_prefs_get",
        "ssh_algo_prefs_set", "ssh_approval_check", "ssh_approval_list", "ssh_approval_policies_list",
        "ssh_approval_respond", "ssh_audit", "ssh_audit_export", "ssh_config_export",
        "ssh_config_import", "ssh_config_import_preview", "ssh_connect", "ssh_connection_status",
        "ssh_daemon_diagnose", "ssh_daemon_version_check", "ssh_daemons_view", "ssh_disconnect",
        "ssh_doctor", "ssh_events_subscribe", "ssh_exec", "ssh_exec_compare", "ssh_exec_multi",
        "ssh_forward_add", "ssh_forward_control", "ssh_forward_list", "ssh_forward_remove",
        "ssh_gate_status", "ssh_health_snapshot", "ssh_highlight_rule_add", "ssh_highlight_rule_list",
        "ssh_highlight_rule_remove", "ssh_highlight_rule_reset", "ssh_highlight_rule_update",
        "ssh_import_config", "ssh_list_daemons", "ssh_list_hosts",
        "ssh_host_info", "ssh_host_update", "ssh_memory_search", "ssh_memory_read", "ssh_memory_write", "ssh_memory_history",
        "ssh_load_tools", "ssh_metrics",
        "ssh_metrics_trend", "ssh_ping", "ssh_playbook_delete", "ssh_playbook_dry_run",
        "ssh_playbook_list", "ssh_playbook_run", "ssh_playbook_save", "ssh_playbook_status",
        "ssh_preview_exec", "ssh_redact_rule_add", "ssh_redact_rule_list", "ssh_redact_rule_remove",
        "ssh_redact_rule_reset", "ssh_redact_rule_update", "ssh_remove_host", "ssh_risk_check",
        "ssh_session_close", "ssh_session_list", "ssh_session_open", "ssh_session_read",
        "ssh_session_usage", "ssh_session_write", "ssh_sftp_batch", "ssh_sftp_chmod", "ssh_sftp_download",
        "ssh_sftp_file", "ssh_sftp_ls", "ssh_sftp_mkdir", "ssh_sftp_read", "ssh_sftp_rename",
        "ssh_sftp_rm", "ssh_sftp_rm_rf", "ssh_sftp_rmdir", "ssh_sftp_stat", "ssh_sftp_upload",
        "ssh_sftp_write", "ssh_snippet_delete", "ssh_snippet_list", "ssh_snippet_run",
        "ssh_snippet_save", "ssh_sync_diff", "ssh_sync_export", "ssh_task_list", "ssh_task_poll",
        "ssh_task_result", "ssh_task_start", "ssh_task_start_multi", "ssh_task_status",
        "ssh_task_stop", "ssh_transfer", "ssh_webhook_config"
    ];

    internal static readonly PaletteEntry[] Static =
    [
        new("nav-terminal", "终端", "返回终端页与当前窗格", "页面", "terminal 终端 首页 返回"),
        new("nav-activity", "活动事件", "查看本机服务事件", "页面", "activity 活动 事件"),
        new("nav-overview", "活动概览", "主机、审批、异常与最近执行", "页面", "overview dashboard 活动概览 摘要"),
        new("nav-monitor", "服务监控", "查看本地和已登记服务的运行指标", "页面", "monitor metrics 服务监控 运行指标 daemon"),
        new("nav-trend", "指标趋势", "按时间范围与粒度查看服务趋势", "页面", "monitor metrics trend 指标趋势 时间序列"),
        new("nav-health-snapshot", "健康快照", "查看已有快照，主动采集需确认主机范围", "页面", "health snapshot 健康 快照 采集"),
        new("nav-doctor", "本机服务诊断", "打开诊断分区，手动运行 doctor", "页面", "doctor 本机诊断 环境检查"),
        new("nav-environments", "执行环境", "编辑本机或已登记服务的自定义环境", "页面", "local remote environments shell 本机执行环境 远程环境 环境编辑"),
        new("nav-policies", "审批策略", "查看与编辑本地 daemon 的审批规则", "页面", "approval policies policy 审批策略 规则"),
        new("nav-policy-preview", "策略匹配测试", "预览审批条件，不执行命令", "页面", "approval preview check test 策略匹配 测试"),
        new("nav-topology", "连接拓扑", "查看主机、跳板、代理与隧道关系", "页面", "topology graph 连接拓扑 跳板"),
        new("nav-approvals", "审批", "打开审批侧栏，定位待审批请求", "页面", "approval 审批 待审批 侧栏"),
        new("nav-approval-review", "键盘复核审批", "在待审批列表用上下键选择，Enter 查看请求", "工具", "approval keyboard review 审批复核 键盘审批 改写草稿 脱敏复制"),
        new("nav-key-references", "密钥引用主机", "选择受管 SSH 密钥，查看引用它的主机", "页面", "keys references 密钥管理 定位"),
        new("nav-proxy-references", "代理引用主机", "选择代理，查看引用它的主机", "页面", "proxy references 代理管理 定位"),
        new("nav-management", "设置", "窗口与外观、连接与安全、自动化与同步、诊断与关于", "页面", "settings management 管理 偏好"),
        new("nav-audit", "审计", "活动 → 审计记录", "页面", "audit 审计 记录"),
        new("nav-tunnels", "隧道", "活动 → 隧道（端口转发）", "页面", "tunnel forward 隧道 端口转发"),
        new("nav-tunnel-batch", "批量新建隧道", "为同一台主机添加多条转发规则，预览后确认", "工具", "batch create tunnels forwards 批量创建 隧道 端口转发"),
        new("nav-sessions", "会话", "活动 → 会话（持久 PTY 与常驻会话）", "页面", "session 会话 pty 常驻 resident"),
        new("nav-occupancy", "会话占用", "活动 → 会话 → 会话占用", "页面", "session usage occupancy 会话 占用 限额"),
        new("nav-connections", "SSH 连接诊断", "活动 → 会话 → 连接状态", "页面", "ssh connection diagnostic 连接 自动 复用 保持 重连"),
        new("nav-host-context", "连接档案", "查看所选主机的登录身份，更正 sudo 和 su 状态", "页面", "host profile sudo su 连接档案"),
        new("nav-host-memory", "共享记忆", "查看或编辑所选主机的 Markdown 记忆", "页面", "host memory markdown 共享记忆"),
        new("nav-jobs", "后台任务", "活动 → 任务 → SSH 任务", "页面", "jobs task 后台 任务 输出"),
        new("nav-transfers", "文件传输", "活动 → 任务 → 文件传输", "页面", "transfer sftp jobs 文件 后台 传输 续传"),
        new("nav-playbook-runs", "剧本运行记录", "活动 → 任务 → 剧本运行", "页面", "playbook runs jobs 剧本 后台 任务 状态"),
        new("nav-file-batch", "远程文件批处理", "打开文件面板，选中远端文件后使用「共享…」菜单", "工具", "sftp batch 文件 批处理 远程 共享"),
        new("nav-files", "SFTP 目录合并", "打开当前 SSH 文件面板，选择目录后预览合并上传或下载", "工具", "sftp directory merge 文件 同名目录 冲突 目录合并"),
        new("nav-independent-files", "独立文件管理", "双栏浏览与编辑本机或 SSH 文件，拖放后先预览", "工具", "sftp files two panes edit drag drop 双栏文件管理 编辑文件 文本编辑 分类筛选 拖放 同机复制 跨主机 免终端"),
        new("nav-containers", "容器", "查看本机或已登记服务的运行时和容器", "页面", "container containers remote 容器 远程容器 docker wslc k8s 运行时"),
        new("nav-snippets", "命令片段", "管理命令片段，选择单机或多主机预览", "页面", "snippet 片段 命令 多主机"),
        new("nav-recording", "终端录制", "设置 → 录制与回放", "页面", "recording 录制 回放"),
        new("nav-registered-palette", "登记服务命令面板", "MCP 工具、操作表单与所选服务", "工具", "registered palette remote mcp tools 登记服务命令面板"),
        new("nav-registered-files", "登记服务文件", "所选服务的 SSH 文件、批处理与后台队列", "工具", "registered files remote sftp files 登记服务文件"),
        new("nav-registered-management", "登记服务管理", "选择服务，管理代理、策略、常驻会话和 WebDAV", "工具", "registered management remote management webdav 登记服务管理"),
        new("nav-registered-team", "登记服务团队配置", "导入、导出、比较配置及应用内置模板", "工具", "registered team team config import export templates 模板 登记服务团队配置"),
        new("nav-registered-sync", "登记服务 SSH 同步与诊断", "核对对端 SSH 差异、导出 Include、运行只读 Doctor", "工具", "registered sync ssh sync doctor 远程诊断 远程体检 登记服务 SSH 同步与诊断"),
        new("nav-registered-credentials", "登记服务凭据", "查看凭据状态、处理 SSH 提示与临时口令", "工具", "registered credentials credentials ssh prompt cache 临时口令 认证提示 登记服务凭据"),
        new("nav-registered-notifications", "登记服务通知", "查看选中服务的待审批与异常，点击前核对来源", "工具", "registered notifications notifications approvals alerts 登记通知中心 登记服务通知"),
        new("nav-registered-activity", "登记服务活动", "选择服务，查看概览、实时事件、会话占用与连接拓扑", "工具", "registered activity remote overview events topology 远程活动 登记服务概览 远程事件 登记服务拓扑"),
        new("nav-registered-connections", "登记服务连接", "选择已登记服务，查看 SSH 保持状态或管理连接", "工具", "registered connections remote ssh 远程连接 保持 断开 重连"),
        new("nav-registered-keys", "登记服务密钥", "查看对端受管密钥和引用主机", "工具", "registered keys remote key references 远程密钥 受管密钥引用"),
        new("nav-registered-settings", "登记服务设置", "选择服务后管理配置快照和终端录制", "设置", "remote registered service settings snapshots recordings 远程快照 远端录制"),
        new("nav-diagnostics", "诊断", "设置 → 诊断日志与 daemon 信息", "页面", "diagnostics 诊断 日志 控制台 健康"),
        new("nav-help", "帮助", "设置 → 关于与帮助", "页面", "help 帮助 快捷 关于"),
        new("nav-agent", "Agent 集成", "设置 → Agent 集成（MCP、Skill、CLI 路径）", "页面", "agent mcp skill cli 集成 注册 recommended_command"),
        new("settings-mcp", "MCP 客户端", "设置 → Agent 集成 → MCP 客户端", "设置", "mcp 客户端 注册 配置"),
        new("settings-cli", "CLI 命令行工具", "设置 → Agent 集成 → 命令行工具", "设置", "cli path shell"),
        new("settings-skills", "Skills", "设置 → Agent 集成 → Skills", "设置", "技能 安装 skill"),
        new("settings-config", "设置：同步与配置", "导出与导入团队配置、导入预览、配置快照与策略模板、SSH 配置差异与导出", "设置", "settings config sync 配置与同步 配置 导入 导出 同步 快照 模板 ssh"),
        new("settings-algo", "设置：SSH 算法", "查看、编辑与恢复 SSH 算法偏好", "设置", "settings algo 算法 ssh 密钥交换 加密 mac 压缩"),
        new("settings-redact", "设置：脱敏规则", "管理敏感数据脱敏规则与终端复制脱敏状态", "设置", "settings redact 脱敏 规则 敏感 替换 复制 剪贴板"),
        new("settings-webhook", "设置：Webhook 通知", "配置 Webhook URL、密钥与事件", "设置", "settings webhook 通知 推送 事件 url"),
        new("settings-highlight", "设置：终端高亮", "管理终端高亮规则（启用、编辑、恢复默认）", "设置", "settings highlight 高亮 终端 规则 颜色"),
        new("settings-webdav", "设置：WebDAV 备份", "配置 WebDAV 加密备份、测试连接、上传、下载校验与恢复", "设置", "settings webdav 备份 云 恢复 同步 上传 下载"),
        new("open-registered-webdav", "登记服务 WebDAV 立即同步", "选择登记服务并核对上传目标", "工具", "registered webdav backup 登记服务备份"),
        new("open-webdav-sync", "WebDAV 立即同步", "确认后上传本机加密备份到已保存的 WebDAV 目标", "工具", "webdav sync now quick upload 快捷同步 立即上传"),
        new("open-execution-ping", "连通性检测", "打开 Ping 页，查看结果或手动检测已配置主机", "工具", "ping connectivity 连通性探测"),
        new("open-execution", "打开执行工作台", "单机 / 批量 / 对比 / Ping", "工具", "execution exec 执行 工作台 批量 对比 ping"),
        new("open-execution-input", "文件标准输入", "打开单机执行高级选项，选择 UTF-8 文件并设置输出上限", "工具", "stdin file utf-8 bytes mib 标准输入 文件 输出上限 字节"),
        new("open-execution-batch", "打开批量执行", "执行工作台 → 批量", "工具", "execution exec multi batch 工作台 执行 批量 对比"),
        new("open-playbooks", "打开 Playbooks", "管理与运行 Playbook（预演绑定剧本定义）", "工具", "playbook 剧本 管理 运行 预演"),
        new("layout-standard", "切换标准布局", "显示完整面板与工具栏", "布局", "layout standard 标准 布局 模式"),
        new("layout-compact", "切换紧凑布局", "收起侧栏与整行工具栏", "布局", "layout compact 紧凑 布局 模式"),
        new("layout-focus", "切换专注布局", "只保留常驻条与终端内容", "布局", "layout focus 专注 布局 模式")
    ];

    /// <summary>Command ids that RunPaletteCommand can dispatch directly.</summary>
    internal static readonly string[] NavigableIds =
    [
        "nav-terminal", "nav-activity", "nav-overview", "nav-topology", "nav-approvals", "nav-management",
        "nav-key-references", "nav-proxy-references", "nav-audit", "nav-tunnels",
        "nav-monitor", "nav-trend", "nav-policies", "nav-policy-preview",
        "nav-health-snapshot", "nav-doctor", "nav-environments", "nav-tunnel-batch",
        "nav-sessions", "nav-containers", "nav-snippets", "nav-recording", "nav-diagnostics", "nav-help",
        "nav-agent", "open-execution", "open-playbooks", "layout-standard", "layout-compact", "layout-focus",
        "nav-occupancy", "nav-connections", "nav-host-context", "nav-host-memory", "nav-jobs", "nav-transfers", "nav-playbook-runs", "nav-files",
        "nav-file-batch", "nav-independent-files", "nav-approval-review", "nav-registered-activity", "nav-registered-connections",
        "nav-registered-palette", "nav-registered-files", "nav-registered-management",
        "nav-registered-team", "nav-registered-sync",
        "nav-registered-credentials", "nav-registered-notifications",
        "nav-registered-keys", "open-registered-webdav", "open-webdav-sync", "nav-registered-settings", "open-execution-input", "open-execution-single",
        "open-execution-batch", "open-execution-ping", "open-execution-local"
    ];

    private static readonly Lazy<PaletteEntry[]> staticWithTools = new(() =>
        Static.Concat(ToolNames.Select(name =>
        {
            var route = RouteForTool(name);
            string destination = route.Id.Length == 0 ? "复制名称" : $"复制名称并定位至{route.Label}";
            string detail = $"{DescribeTool(name)} · {destination}";
            if (route.Note != null) detail += $" · {route.Note}";
            return new PaletteEntry(ToolPrefix + name, name, detail, ToolsGroup,
                $"mcp tool 工具 {route.Label}");
        })).ToArray());

    internal static PaletteEntry[] BuiltIn => staticWithTools.Value;

    internal static string DescribeTool(string name)
    {
        string? description = name switch
        {
            "ssh_task_start" => "启动后台 SSH 任务",
            "ssh_task_start_multi" => "批量启动后台 SSH 任务",
            "ssh_task_poll" => "读取后台任务增量输出",
            "ssh_task_status" => "查看后台任务状态",
            "ssh_task_stop" => "停止后台任务",
            "ssh_task_list" => "列出后台任务",
            "ssh_task_result" => "读取后台任务最终结果",
            "ssh_sftp_read" => "只读预览远端文件",
            "ssh_sftp_write" => "直接写入远端文件内容",
            "ssh_sftp_chmod" => "修改远端文件或目录权限",
            "ssh_sftp_file" => "远端文件附加操作（路径、权限、校验和、搜索）",
            "ssh_sftp_batch" => "有序远程文件批处理",
            "ssh_transfer" => "托管文件传输与断点续传",
            "ssh_forward_control" => "查看、启停、重启及探测端口转发",
            "ssh_session_usage" => "查看会话占用与限额",
            "ssh_snippet_run" => "预览或执行参数化命令片段",
            "ssh_playbook_save" => "新建或保存 Playbook 剧本",
            "ssh_playbook_delete" => "删除 Playbook 剧本",
            "ssh_playbook_status" => "查看 Playbook 剧本运行状态和结果",
            "ssh_host_info" => HostContextCopy.L("查看 SSH 连接档案与共享记忆条数", "View the SSH connection profile and shared memory count"),
            "ssh_host_update" => HostContextCopy.L("更正连接档案中的 sudo 或 su 状态", "Correct sudo or su status on the connection profile"),
            "ssh_memory_search" or "ssh_memory_read" or "ssh_memory_write" or "ssh_memory_history"
                => HostContextCopy.L("打开所选主机的共享记忆", "Open shared memory for the selected host"),
            "ssh_load_tools" => "在当前 MCP 会话动态加载工具组",
            _ => null
        };
        if (description != null) return description;
        if (name == "containers_start_service") return "启动本地容器运行时服务（需要明确确认）";
        if (name == "local_environment_inspect") return "查看本机 Shell 程序与环境";
        if (name == "local_task") return "管理本机后台任务";
        if (name == "local_exec") return "在本机执行命令";
        if (name == "resident_session_open" || name == "resident_session_exec" || name == "resident_session_close")
            return "常驻会话开启、执行与关闭";
        if (name.Contains("algo_prefs", StringComparison.Ordinal)) return "查看、修改或清除 SSH 算法偏好";
        if (name.Contains("redact_rule", StringComparison.Ordinal)) return "管理脱敏规则";
        if (name.Contains("highlight_rule", StringComparison.Ordinal)) return "管理终端高亮规则";
        if (name.Contains("snippet", StringComparison.Ordinal)) return "管理命令片段";
        if (name.Contains("session", StringComparison.Ordinal)) return "管理持久 PTY 与常驻会话";
        if (name.Contains("sftp_", StringComparison.Ordinal)) return "SFTP 文件操作";
        if (name.Contains("config_export", StringComparison.Ordinal) || name.Contains("config_import", StringComparison.Ordinal))
            return "团队配置导出与导入";
        if (name.Contains("sync_", StringComparison.Ordinal)) return "SSH 配置同步差异与导出";
        if (name.Contains("webhook", StringComparison.Ordinal)) return "查看或设置 Webhook 通知配置";
        if (name.Contains("playbook", StringComparison.Ordinal)) return "Playbook 列表、预演与运行";
        if (name == "ssh_approval_policies_list") return "查看审批策略及其顺序";
        if (name == "ssh_approval_check") return "审批策略匹配测试";
        if (name.Contains("approval", StringComparison.Ordinal)) return "审批列表、策略与应答";
        if (name.Contains("audit", StringComparison.Ordinal)) return "审计记录与导出";
        if (name.Contains("forward", StringComparison.Ordinal)) return "端口转发规则";
        if (name.Contains("gate", StringComparison.Ordinal)) return "执行开关状态";
        if (name.Contains("risk", StringComparison.Ordinal)) return "命令风险检查";
        if (name.Contains("metrics_trend", StringComparison.Ordinal)) return "指标趋势";
        if (name.Contains("metrics", StringComparison.Ordinal)) return "daemon 运行指标";
        if (name.Contains("health_snapshot", StringComparison.Ordinal)) return "健康快照";
        if (name.Contains("version_check", StringComparison.Ordinal)) return "远程 daemon 版本兼容检查";
        if (name.Contains("daemon", StringComparison.Ordinal)) return "远程 daemon 列表与诊断";
        if (name.Contains("doctor", StringComparison.Ordinal)) return "环境与配置诊断";
        if (name.Contains("exec_multi", StringComparison.Ordinal)) return "批量执行命令";
        if (name.Contains("exec_compare", StringComparison.Ordinal)) return "对比多主机执行结果";
        if (name.Contains("preview_exec", StringComparison.Ordinal)) return "预演执行风险";
        if (name.Contains("exec", StringComparison.Ordinal)) return "在主机执行命令";
        if (name.Contains("ping", StringComparison.Ordinal)) return "探测主机连通性";
        if (name.Contains("connection_status", StringComparison.Ordinal)) return "查看 SSH 连接状态";
        if (name.Contains("connect", StringComparison.Ordinal)) return "建立或断开 SSH 连接";
        if (name.Contains("events_subscribe", StringComparison.Ordinal)) return "订阅 daemon 事件";
        if (name is "ssh_host_info" or "ssh_host_update") return HostContextCopy.L("查看或更正 SSH 连接档案", "View or correct an SSH connection profile");
        if (name.StartsWith("ssh_memory_", StringComparison.Ordinal)) return HostContextCopy.L("打开 SSH 连接的共享记忆", "Open shared memory for an SSH connection");
        if (name.Contains("list_hosts", StringComparison.Ordinal)) return "列出 SSH 主机";
        if (name.Contains("import_config", StringComparison.Ordinal)) return "导入 OpenSSH 配置";
        if (name.Contains("add_host", StringComparison.Ordinal)) return "新增 SSH 主机";
        if (name.Contains("remove_host", StringComparison.Ordinal)) return "移除 SSH 主机";
        return "MCP 工具";
    }

    /// <summary>Where a tool name sends the user. This only navigates to the module that owns the
    /// tool; it never calls, configures or approves anything.</summary>
    internal static PaletteToolRoute RouteForTool(string name)
    {
        PaletteToolRoute? direct = name switch
        {
            "local_environment_inspect" => new("nav-environments", "执行环境"),
            "local_task" => new("", "本机后台任务", Note: "请使用 agent2ssh local task 或 MCP local_task 查询和管理本机后台任务。"),
            "local_exec" => new("open-execution-local", "本机执行工作台"),
            "ssh_exec_multi" or "ssh_exec_compare" => new("open-execution-batch", "批量执行工作台"),
            "ssh_ping" => new("open-execution-ping", "连通性探测工作台"),
            "ssh_task_start" => new("open-execution-single", "单机执行工作台", "exec.tasks", MinimumHosts: 1),
            "ssh_task_start_multi" => new("open-execution-batch", "批量执行工作台", "exec.multi_tasks", MinimumHosts: 2),
            "ssh_task_poll" or "ssh_task_status" or "ssh_task_stop" or "ssh_task_list" or "ssh_task_result"
                => new("nav-jobs", "后台任务", "exec.tasks"),
            "ssh_sftp_read" => new("nav-files", "文件面板", "sftp.terminal.read", NeedsFilePane: true),
            "ssh_sftp_write" => new("", "直接写入", Note: "Windows 文件面板支持上传本地文件。直接写入内容请使用 CLI 或 MCP。"),
            "ssh_sftp_batch" => new("nav-file-batch", "文件面板", "sftp.batch", NeedsFilePane: true,
                Note: "选择远端文件后，从「共享…」打开批处理。"),
            "ssh_sftp_chmod" => new("", "修改权限", Note: "本机文件权限请使用 ssh_sftp_chmod，登记服务可打开修改权限表单。"),
            "ssh_sftp_file" => new("nav-file-batch", "文件面板", "sftp.batch", NeedsFilePane: true,
                Note: "可从共享批处理选择校验 SHA-256。权限、软链和 glob 操作请使用 CLI 或 MCP。"),
            "ssh_transfer" => new("nav-transfers", "文件传输", "sftp.managed_transfers"),
            "ssh_forward_control" => new("nav-tunnels", "隧道", "forwards.control"),
            "ssh_session_usage" => new("nav-occupancy", "会话占用", "sessions.usage"),
            "ssh_snippet_run" => new("nav-snippets", "命令片段", "snippets.params", MinimumHosts: 1),
            "ssh_playbook_save" or "ssh_playbook_delete" => new("open-playbooks", "Playbooks", "playbooks.write"),
            "ssh_playbook_status" => new("nav-playbook-runs", "剧本运行记录", "playbooks.runs"),
            "ssh_host_info" => new("nav-host-context", HostContextCopy.ContextLabel, MinimumHosts: 1),
            "ssh_host_update" => new("nav-host-context", HostContextCopy.L("连接档案", "Connection profile"), DaemonClient.HostContextCapability, MinimumHosts: 1),
            "ssh_memory_search" or "ssh_memory_read" or "ssh_memory_write" or "ssh_memory_history"
                => new("nav-host-context", HostContextCopy.L("共享记忆", "Shared memory"), DaemonClient.HostMemoryCapability, MinimumHosts: 1),
            "ssh_load_tools" => new("nav-agent", "Agent 集成",
                Note: "默认列出 core 组 36 项，可在 MCP 会话调用此工具加载其他组，或以 AGENT2SSH_MCP_TOOLS=all 启动 MCP。"),
            "ssh_connect" or "ssh_disconnect" or "ssh_connection_status" => new("nav-connections", "SSH 连接诊断"),
            "ssh_daemons_view" => new("nav-diagnostics", "本地诊断", Note: "Windows 提供本地 daemon 诊断。远端 daemon 视图可使用 MCP。"),
            "ssh_approval_respond" => new("nav-approvals", "审批侧栏", Note: "请在侧栏逐条核对后明确决定。"),
            "ssh_approval_policies_list" => new("nav-policies", "审批策略", "approval.policy_editor"),
            "ssh_approval_check" => new("nav-policy-preview", "策略匹配测试", "approval.policy_editor"),
            "ssh_metrics" => new("nav-monitor", "服务监控"),
            "ssh_metrics_trend" => new("nav-trend", "指标趋势"),
            "ssh_health_snapshot" => new("nav-health-snapshot", "健康快照"),
            "ssh_doctor" => new("nav-doctor", "本机服务诊断"),
            "containers_start_service" => new("nav-containers", "容器", "containers.discover"),
            _ => null
        };
        if (direct != null) return direct;
        if (name.StartsWith("resident_session_", StringComparison.Ordinal)) return new("nav-sessions", "会话");
        if (name.Contains("algo_prefs", StringComparison.Ordinal)) return new("settings-algo", "SSH 算法");
        if (name.Contains("redact_rule", StringComparison.Ordinal)) return new("settings-redact", "脱敏规则");
        if (name.Contains("highlight_rule", StringComparison.Ordinal)) return new("settings-highlight", "终端高亮");
        if (name.Contains("webhook", StringComparison.Ordinal)) return new("settings-webhook", "Webhook 通知");
        if (name.Contains("config_export", StringComparison.Ordinal) || name.Contains("config_import", StringComparison.Ordinal) ||
            name.Contains("sync_", StringComparison.Ordinal)) return new("settings-config", "同步与配置");
        if (name.Contains("playbook", StringComparison.Ordinal)) return new("open-playbooks", "Playbooks");
        if (name.Contains("approval", StringComparison.Ordinal) || name.Contains("gate_status", StringComparison.Ordinal) ||
            name.Contains("risk_check", StringComparison.Ordinal)) return new("nav-approvals", "审批");
        if (name.Contains("audit", StringComparison.Ordinal)) return new("nav-audit", "审计");
        if (name.Contains("forward", StringComparison.Ordinal)) return new("nav-tunnels", "隧道");
        if (name.Contains("sftp_", StringComparison.Ordinal)) return new("nav-files", "文件面板", "sftp.terminal", NeedsFilePane: true);
        if (name.Contains("snippet", StringComparison.Ordinal)) return new("nav-snippets", "命令片段");
        if (name.Contains("events_subscribe", StringComparison.Ordinal)) return new("nav-activity", "活动");
        if (name.Contains("daemon", StringComparison.Ordinal) || name.Contains("doctor", StringComparison.Ordinal) ||
            name.Contains("metrics", StringComparison.Ordinal) || name.Contains("health_snapshot", StringComparison.Ordinal))
            return new("nav-diagnostics", "诊断");
        if (name is "ssh_exec" or "ssh_preview_exec") return new("open-execution-single", "执行工作台");
        if (name.Contains("session", StringComparison.Ordinal)) return new("nav-sessions", "会话");
        return new("nav-management", "设置");
    }

    /// <summary>
    /// Filters the catalog. A leading <c>&gt;</c> restricts the list to MCP tool names, mirroring
    /// the design note that the prefix is reserved for tools. Every whitespace-separated token
    /// must match somewhere in the row (case-insensitive), so Chinese and English both work.
    /// </summary>
    internal static List<PaletteEntry> Filter(IEnumerable<PaletteEntry> entries, string? query)
    {
        string text = (query ?? "").Trim();
        bool toolsOnly = text.StartsWith('>');
        if (toolsOnly) text = text[1..].Trim();
        var tokens = text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        var scored = new List<(PaletteEntry Entry, int Score, int Index)>();
        int index = 0;
        foreach (var entry in entries)
        {
            if (toolsOnly && entry.Group != ToolsGroup) { index++; continue; }
            string haystack = entry.SearchText;
            if (!tokens.All(token => haystack.Contains(token, StringComparison.OrdinalIgnoreCase))) { index++; continue; }
            int score = 0;
            if (text.Length > 0)
            {
                if (entry.Title.Equals(text, StringComparison.OrdinalIgnoreCase)) score = 4;
                else if (entry.Title.StartsWith(text, StringComparison.OrdinalIgnoreCase)) score = 3;
                else if (entry.Title.Contains(text, StringComparison.OrdinalIgnoreCase)) score = 2;
                else if (entry.Keywords.Contains(text, StringComparison.OrdinalIgnoreCase)) score = 1;
            }
            scored.Add((entry, score, index++));
        }
        return scored.OrderByDescending(item => item.Score).ThenBy(item => item.Index)
            .Select(item => item.Entry).ToList();
    }
}
