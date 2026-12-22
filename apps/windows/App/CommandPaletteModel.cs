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

/// <summary>
/// PW25 / F72, F47. Filtering and the static command catalog. The palette only navigates,
/// pre-fills, copies a tool name or inserts a snippet — it never approves, deletes or executes.
/// </summary>
internal static class CommandPaletteModel
{
    internal const string ToolsGroup = "MCP 工具";

    // Every action id the client dispatches; kept here so a test can prove none of them decides
    // an approval, deletes data or runs a command.
    internal const string SettingsPrefix = "settings-";
    internal const string ToolPrefix = "tool-";

    /// <summary>All 76 tools in the shared Rust MCP registry (tools.rs), including the five that
    /// are not prefixed with ssh_ (local_exec, three resident_session tools, containers).</summary>
    internal static readonly string[] ToolNames =
    [
        "containers_start_service", "local_exec", "resident_session_close", "resident_session_exec",
        "resident_session_open", "ssh_add_host", "ssh_algo_prefs_clear", "ssh_algo_prefs_get",
        "ssh_algo_prefs_set", "ssh_approval_check", "ssh_approval_list", "ssh_approval_policies_list",
        "ssh_approval_respond", "ssh_audit", "ssh_audit_export", "ssh_config_export", "ssh_config_import",
        "ssh_config_import_preview", "ssh_connect", "ssh_connection_status", "ssh_daemon_diagnose",
        "ssh_daemon_version_check", "ssh_daemons_view", "ssh_disconnect", "ssh_doctor",
        "ssh_events_subscribe", "ssh_exec", "ssh_exec_compare", "ssh_exec_multi",
        "ssh_forward_add", "ssh_forward_list", "ssh_forward_remove", "ssh_gate_status",
        "ssh_health_snapshot", "ssh_highlight_rule_add", "ssh_highlight_rule_list",
        "ssh_highlight_rule_remove", "ssh_highlight_rule_reset", "ssh_highlight_rule_update",
        "ssh_import_config", "ssh_list_daemons", "ssh_list_hosts", "ssh_metrics",
        "ssh_metrics_trend", "ssh_ping", "ssh_playbook_dry_run", "ssh_playbook_list",
        "ssh_playbook_run", "ssh_preview_exec", "ssh_redact_rule_add", "ssh_redact_rule_list",
        "ssh_redact_rule_remove", "ssh_redact_rule_reset", "ssh_redact_rule_update",
        "ssh_remove_host", "ssh_risk_check", "ssh_session_close", "ssh_session_list",
        "ssh_session_open", "ssh_session_read", "ssh_session_write", "ssh_sftp_download",
        "ssh_sftp_ls", "ssh_sftp_mkdir", "ssh_sftp_rename", "ssh_sftp_rm",
        "ssh_sftp_rm_rf", "ssh_sftp_rmdir", "ssh_sftp_stat", "ssh_sftp_upload",
        "ssh_snippet_delete", "ssh_snippet_list", "ssh_snippet_save", "ssh_sync_diff",
        "ssh_sync_export", "ssh_webhook_config"
    ];

    internal static readonly PaletteEntry[] Static =
    [
        new("nav-terminal", "终端", "返回终端页与当前窗格", "页面", "terminal 终端 首页 返回"),
        new("nav-activity", "活动", "活动事件页", "页面", "activity 活动 事件"),
        new("nav-approvals", "审批", "打开审批侧栏，定位待审批请求", "页面", "approval 审批 待审批 侧栏"),
        new("nav-management", "管理", "凭据、密钥、分组、代理、信任、片段、录制、诊断、帮助、Agent 集成", "页面", "management 管理 凭据 密钥 分组 代理"),
        new("nav-audit", "审计", "活动 → 审计记录", "页面", "audit 审计 记录"),
        new("nav-tunnels", "隧道", "活动 → 隧道（端口转发）", "页面", "tunnel forward 隧道 端口转发"),
        new("nav-sessions", "会话", "活动 → 会话（持久 PTY 与常驻会话）", "页面", "session 会话 pty 常驻 resident"),
        new("nav-containers", "容器", "活动 → 容器发现与管理（docker、wslc、k8s）", "页面", "container containers 容器 docker wslc k8s 运行时"),
        new("nav-snippets", "命令片段", "管理 → 命令片段", "页面", "snippet 片段 命令"),
        new("nav-recording", "终端录制", "管理 → 终端录制与回放", "页面", "recording 录制 回放"),
        new("nav-diagnostics", "诊断", "管理 → 诊断日志与 daemon 信息", "页面", "diagnostics 诊断 日志 控制台 健康"),
        new("nav-help", "帮助", "管理 → 帮助与快捷键", "页面", "help 帮助 快捷 关于"),
        new("nav-agent", "Agent 集成", "管理 → Agent 集成（MCP、Skill、CLI 路径）", "页面", "agent mcp skill cli 集成 注册 recommended_command"),
        new("settings-config", "设置：配置与同步", "导出与导入团队配置、导入预览、配置快照与策略模板、SSH 配置差异与导出", "设置", "settings config sync 配置 导入 导出 同步 快照 模板 ssh"),
        new("settings-algo", "设置：SSH 算法", "查看、编辑与恢复 SSH 算法偏好", "设置", "settings algo 算法 ssh 密钥交换 加密 mac 压缩"),
        new("settings-redact", "设置：脱敏规则", "管理敏感数据脱敏规则与终端复制脱敏状态", "设置", "settings redact 脱敏 规则 敏感 替换 复制 剪贴板"),
        new("settings-webhook", "设置：Webhook 通知", "配置 Webhook URL、密钥与事件", "设置", "settings webhook 通知 推送 事件 url"),
        new("settings-highlight", "设置：终端高亮", "管理终端高亮规则（启用、编辑、恢复默认）", "设置", "settings highlight 高亮 终端 规则 颜色"),
        new("settings-webdav", "设置：WebDAV 备份", "配置 WebDAV 加密备份、测试连接、上传、下载校验与恢复", "设置", "settings webdav 备份 云 恢复 同步 上传 下载"),
        new("open-execution", "打开执行工作台", "单机 / 批量 / 对比 / Ping", "工具", "execution exec 执行 工作台 批量 对比 ping"),
        new("open-playbooks", "打开 Playbooks", "管理与运行 Playbook（预演绑定剧本定义）", "工具", "playbook 剧本 管理 运行 预演"),
        new("layout-standard", "切换标准布局", "显示完整面板与工具栏", "布局", "layout standard 标准 布局 模式"),
        new("layout-compact", "切换紧凑布局", "收起侧栏与整行工具栏", "布局", "layout compact 紧凑 布局 模式"),
        new("layout-focus", "切换专注布局", "只保留常驻条与终端内容", "布局", "layout focus 专注 布局 模式")
    ];

    /// <summary>Command ids that RunPaletteCommand can dispatch directly.</summary>
    internal static readonly string[] NavigableIds =
    [
        "nav-terminal", "nav-activity", "nav-approvals", "nav-management", "nav-audit", "nav-tunnels",
        "nav-sessions", "nav-containers", "nav-snippets", "nav-recording", "nav-diagnostics", "nav-help",
        "nav-agent", "open-execution", "open-playbooks", "layout-standard", "layout-compact", "layout-focus"
    ];

    private static readonly Lazy<PaletteEntry[]> staticWithTools = new(() =>
        Static.Concat(ToolNames.Select(name =>
        {
            var route = RouteForTool(name);
            return new PaletteEntry(ToolPrefix + name, name,
                $"{DescribeTool(name)} · MCP 工具（回车复制名称并打开：{route.Label}）", ToolsGroup,
                $"{DescribeTool(name)} mcp tool 工具 {route.Label}");
        })).ToArray());

    internal static PaletteEntry[] BuiltIn => staticWithTools.Value;

    internal static string DescribeTool(string name)
    {
        if (name == "containers_start_service") return "启动本地容器运行时服务（需要明确确认）";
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
        if (name.Contains("list_hosts", StringComparison.Ordinal)) return "列出 SSH 主机";
        if (name.Contains("import_config", StringComparison.Ordinal)) return "导入 OpenSSH 配置";
        if (name.Contains("add_host", StringComparison.Ordinal)) return "新增 SSH 主机";
        if (name.Contains("remove_host", StringComparison.Ordinal)) return "移除 SSH 主机";
        return "MCP 工具";
    }

    /// <summary>Where a tool name sends the user. This only navigates to the module that owns the
    /// tool; it never calls, configures or approves anything.</summary>
    internal static (string Id, string Label) RouteForTool(string name)
    {
        if (name == "containers_start_service") return ("nav-containers", "容器");
        if (name == "local_exec" || name.StartsWith("resident_session_", StringComparison.Ordinal))
            return ("nav-sessions", "会话");
        if (name.Contains("algo_prefs", StringComparison.Ordinal)) return ("settings-algo", "SSH 算法");
        if (name.Contains("redact_rule", StringComparison.Ordinal)) return ("settings-redact", "脱敏规则");
        if (name.Contains("highlight_rule", StringComparison.Ordinal)) return ("settings-highlight", "终端高亮");
        if (name.Contains("webhook", StringComparison.Ordinal)) return ("settings-webhook", "Webhook 通知");
        if (name.Contains("config_export", StringComparison.Ordinal) || name.Contains("config_import", StringComparison.Ordinal) ||
            name.Contains("sync_", StringComparison.Ordinal)) return ("settings-config", "配置与同步");
        if (name.Contains("playbook", StringComparison.Ordinal)) return ("open-playbooks", "Playbooks");
        if (name.Contains("approval", StringComparison.Ordinal) || name.Contains("gate_status", StringComparison.Ordinal) ||
            name.Contains("risk_check", StringComparison.Ordinal)) return ("nav-approvals", "审批");
        if (name.Contains("audit", StringComparison.Ordinal)) return ("nav-audit", "审计");
        if (name.Contains("forward", StringComparison.Ordinal)) return ("nav-tunnels", "隧道");
        if (name.Contains("sftp_", StringComparison.Ordinal)) return ("nav-terminal", "终端 / SFTP");
        if (name.Contains("snippet", StringComparison.Ordinal)) return ("nav-snippets", "命令片段");
        if (name.Contains("events_subscribe", StringComparison.Ordinal)) return ("nav-activity", "活动");
        if (name.Contains("daemon", StringComparison.Ordinal) || name.Contains("doctor", StringComparison.Ordinal) ||
            name.Contains("metrics", StringComparison.Ordinal) || name.Contains("health_snapshot", StringComparison.Ordinal))
            return ("nav-diagnostics", "诊断");
        if (name == "ssh_exec" || name.Contains("exec_multi", StringComparison.Ordinal) ||
            name.Contains("exec_compare", StringComparison.Ordinal) || name.Contains("preview_exec", StringComparison.Ordinal) ||
            name.Contains("ping", StringComparison.Ordinal)) return ("open-execution", "执行工作台");
        if (name.Contains("connect", StringComparison.Ordinal) || name.Contains("session", StringComparison.Ordinal))
            return ("nav-sessions", "会话");
        if (name.Contains("host", StringComparison.Ordinal)) return ("nav-management", "管理");
        return ("nav-management", "管理");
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
                if (entry.Title.StartsWith(text, StringComparison.OrdinalIgnoreCase)) score = 3;
                else if (entry.Title.Contains(text, StringComparison.OrdinalIgnoreCase)) score = 2;
                else if (entry.Keywords.Contains(text, StringComparison.OrdinalIgnoreCase)) score = 1;
            }
            scored.Add((entry, score, index++));
        }
        return scored.OrderByDescending(item => item.Score).ThenBy(item => item.Index)
            .Select(item => item.Entry).ToList();
    }
}
