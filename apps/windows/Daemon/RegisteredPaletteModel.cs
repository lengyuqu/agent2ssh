using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;

namespace Agent2SSHNative;

internal enum RegisteredPaletteArgument { None, Host, File, Task, Id, Name, Environment, Service, Path }
internal enum RegisteredPaletteAccess { Bound, Management, Connection, NonFile, Advanced, Settings, Service, Container, Protocol, LocalOnly }
internal enum RegisteredPaletteSurface { Form, Connections, Team, Sync, Protocol, LocalOnly }

internal sealed record RegisteredPaletteTool(string Name, string Label, string Group,
    RegisteredPaletteAccess Access = RegisteredPaletteAccess.Bound,
    RegisteredPaletteArgument Argument = RegisteredPaletteArgument.None,
    string Capabilities = "", RegisteredPaletteSurface Surface = RegisteredPaletteSurface.Form)
{
    public override string ToString() => $"{Name}  ·  {Label}";
}

internal sealed record RegisteredPaletteQuery(string Search, RegisteredPaletteTool? Tool, string Raw);
internal sealed record RegisteredPaletteTarget(string? Host = null, string? Path = null, string? Object = null,
    string? Command = null);

internal static class RegisteredPaletteModel
{
    // Names and groups follow the Rust MCP catalog in registration order.
    internal static readonly RegisteredPaletteTool[] Tools =
    [
        new("ssh_list_hosts", "主机目录", "core", Argument: RegisteredPaletteArgument.Host, Surface: RegisteredPaletteSurface.Connections),
        new("ssh_host_info", HostContextCopy.L("连接档案", "Connection profile"), "ops", RegisteredPaletteAccess.LocalOnly, RegisteredPaletteArgument.Host, Surface: RegisteredPaletteSurface.LocalOnly),
        new("ssh_host_update", HostContextCopy.L("更正连接档案", "Correct connection profile"), "ops", RegisteredPaletteAccess.LocalOnly, RegisteredPaletteArgument.Host, DaemonClient.HostContextCapability, Surface: RegisteredPaletteSurface.LocalOnly),
        new("ssh_memory_search", HostContextCopy.L("搜索共享记忆", "Search shared memory"), "ops", RegisteredPaletteAccess.LocalOnly, RegisteredPaletteArgument.Host, DaemonClient.HostMemoryCapability, Surface: RegisteredPaletteSurface.LocalOnly),
        new("ssh_memory_read", HostContextCopy.L("读取共享记忆", "Read shared memory"), "ops", RegisteredPaletteAccess.LocalOnly, RegisteredPaletteArgument.Host, DaemonClient.HostMemoryCapability, Surface: RegisteredPaletteSurface.LocalOnly),
        new("ssh_memory_write", HostContextCopy.L("编辑共享记忆", "Edit shared memory"), "ops", RegisteredPaletteAccess.LocalOnly, RegisteredPaletteArgument.Host, DaemonClient.HostMemoryCapability, Surface: RegisteredPaletteSurface.LocalOnly),
        new("ssh_memory_history", HostContextCopy.L("共享记忆修订", "Shared memory revisions"), "ops", RegisteredPaletteAccess.LocalOnly, RegisteredPaletteArgument.Host, DaemonClient.HostMemoryCapability, Surface: RegisteredPaletteSurface.LocalOnly),
        new("ssh_add_host", "新增 SSH 主机", "core", RegisteredPaletteAccess.Management, Capabilities: "hosts.write"),
        new("ssh_exec", "单机执行", "core", Argument: RegisteredPaletteArgument.Host, Capabilities: "exec.bound_routes"),
        new("ssh_load_tools", "MCP 工具组由客户端会话加载", "core", RegisteredPaletteAccess.Protocol, Surface: RegisteredPaletteSurface.Protocol),
        new("ssh_task_start", "启动后台任务", "core", Argument: RegisteredPaletteArgument.Host, Capabilities: "exec.tasks exec.tasks.bound_routes"),
        new("ssh_task_poll", "读取后台任务增量输出", "core", Argument: RegisteredPaletteArgument.Task, Capabilities: "exec.tasks"),
        new("ssh_task_status", "查看后台任务状态", "core", Argument: RegisteredPaletteArgument.Task, Capabilities: "exec.tasks"),
        new("ssh_task_stop", "停止后台任务", "core", Argument: RegisteredPaletteArgument.Task, Capabilities: "exec.tasks"),
        new("ssh_task_list", "后台任务列表", "core", Argument: RegisteredPaletteArgument.Task, Capabilities: "exec.tasks"),
        new("ssh_task_result", "查看后台任务结果", "core", Argument: RegisteredPaletteArgument.Task, Capabilities: "exec.tasks"),
        new("ssh_exec_multi", "批量执行", "core", Argument: RegisteredPaletteArgument.Host, Capabilities: "exec.bound_routes"),
        new("ssh_ping", "检查 SSH 连通性", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.Host),
        new("ssh_risk_check", "命令风险检查", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.Host),
        new("ssh_audit", "查询审计记录", "core", RegisteredPaletteAccess.NonFile),
        new("ssh_sftp_read", "分段读取 Base64 文件", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.content sftp.content.bound_route"),
        new("ssh_sftp_write", "写入 Base64 文件", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.content sftp.content.bound_route"),
        new("ssh_sftp_ls", "列出目录", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.managed_exchange_tree"),
        new("ssh_sftp_stat", "读取文件属性", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.batch.bound_route"),
        new("ssh_sftp_mkdir", "新建目录", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.batch.bound_route"),
        new("ssh_sftp_rename", "重命名文件或目录", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.batch.bound_route"),
        new("ssh_sftp_rm", "删除文件", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.batch.bound_route"),
        new("ssh_sftp_upload", "上传本机文件", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.content sftp.content.bound_route"),
        new("ssh_sftp_download", "下载到本机文件", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.content sftp.content.bound_route"),
        new("ssh_session_open", "新建持久 SSH 会话", "core", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Host, "terminal.bound_route"),
        new("ssh_session_write", "写入持久 SSH 会话", "core", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id),
        new("ssh_session_read", "消费一次持久会话输出", "core", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id),
        new("ssh_session_close", "关闭持久 SSH 会话", "core", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id),
        new("ssh_session_list", "持久 SSH 会话列表", "core", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id),
        new("ssh_connect", "保持 SSH 连接", "core", RegisteredPaletteAccess.Connection, RegisteredPaletteArgument.Host, Surface: RegisteredPaletteSurface.Connections),
        new("ssh_disconnect", "断开保持的 SSH 连接", "core", RegisteredPaletteAccess.Connection, RegisteredPaletteArgument.Host, Surface: RegisteredPaletteSurface.Connections),
        new("ssh_connection_status", "查看 SSH 连接状态", "core", RegisteredPaletteAccess.Management, RegisteredPaletteArgument.Host, Surface: RegisteredPaletteSurface.Connections),
        new("local_exec", "在所选服务的环境执行", "core", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.Environment, "local-environments.list"),
        new("local_task", "本机后台任务调用说明", "core", RegisteredPaletteAccess.Advanced, Capabilities: "local.tasks"),
        new("resident_session_open", "新建常驻 Shell", "core", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Environment, "local-environments.list"),
        new("resident_session_exec", "执行常驻 Shell 命令", "core", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id),
        new("resident_session_close", "关闭常驻 Shell", "core", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id),
        new("ssh_exec_compare", "比较多主机命令结果", "ops", Argument: RegisteredPaletteArgument.Host, Capabilities: "exec.bound_routes"),
        new("ssh_preview_exec", "预览执行与审批策略", "ops", Argument: RegisteredPaletteArgument.Host, Capabilities: "exec.bound_routes"),
        new("ssh_task_start_multi", "批量启动后台任务", "ops", Argument: RegisteredPaletteArgument.Host, Capabilities: "exec.multi_tasks exec.tasks.bound_routes"),
        new("ssh_transfer", "管理跨主机文件传输", "ops", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.Id, "sftp.managed_transfers"),
        new("ssh_session_usage", "会话占用与配额", "ops", RegisteredPaletteAccess.NonFile, Capabilities: "sessions.usage"),
        new("ssh_sftp_batch", "有序 SFTP 批处理", "ops", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.Host, "sftp.batch.bound_route sftp.batch.stop_on_error"),
        new("ssh_sftp_file", "高级文件操作与校验", "ops", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.batch.bound_route"),
        new("ssh_sftp_chmod", "修改权限", "ops", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.batch.bound_route"),
        new("ssh_sftp_rmdir", "删除空目录", "ops", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.batch.bound_route"),
        new("ssh_sftp_rm_rf", "递归删除目录", "ops", RegisteredPaletteAccess.Advanced, RegisteredPaletteArgument.File, "sftp.batch.bound_route"),
        new("ssh_forward_control", "控制隧道或检查健康", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id, "forwards.control"),
        new("ssh_forward_add", "新增 SSH 隧道", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Host, "forwards.control"),
        new("ssh_forward_list", "隧道规则列表", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id),
        new("ssh_forward_remove", "删除 SSH 隧道", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id, "forwards.control"),
        new("ssh_playbook_save", "新增或编辑剧本", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Name, "playbooks.documents_checked"),
        new("ssh_playbook_delete", "删除剧本", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Name, "playbooks.write"),
        new("ssh_snippet_run", "预览并执行命令片段", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Name, "snippets.params"),
        new("ssh_playbook_list", "剧本列表", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Name),
        new("ssh_playbook_run", "预演并运行剧本", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Name, "playbooks.run_expected playbooks.dry_run_expected"),
        new("ssh_playbook_status", "剧本运行详情", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id, "playbooks.runs"),
        new("ssh_playbook_dry_run", "预演剧本", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Name, "playbooks.dry_run_expected"),
        new("ssh_snippet_list", "命令片段列表", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Name),
        new("ssh_snippet_save", "新增或编辑命令片段", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Name),
        new("ssh_snippet_delete", "删除命令片段", "ops", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Name),
        new("containers_start_service", "启动服务端容器运行时", "ops", RegisteredPaletteAccess.Container, RegisteredPaletteArgument.Name, "containers.discover"),
        new("local_environment_inspect", "读取所选服务的环境目录", "admin", RegisteredPaletteAccess.Advanced, Capabilities: "local-environments.list"),
        new("ssh_list_daemons", "登记服务列表", "admin"),
        new("ssh_import_config", "导入服务端 OpenSSH 配置", "admin", RegisteredPaletteAccess.Management, RegisteredPaletteArgument.Path, "hosts.import_path"),
        new("ssh_remove_host", "移除 SSH 主机", "admin", RegisteredPaletteAccess.Management, RegisteredPaletteArgument.Host, "hosts.remove_by_name"),
        new("ssh_gate_status", "查看执行门禁", "admin", RegisteredPaletteAccess.NonFile),
        new("ssh_approval_list", "查看待审批事项", "admin", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id),
        new("ssh_approval_respond", "审批或拒绝待办", "admin", RegisteredPaletteAccess.NonFile, RegisteredPaletteArgument.Id),
        new("ssh_approval_policies_list", "查看及编辑审批策略", "admin", RegisteredPaletteAccess.Management, Capabilities: "approval.policy_editor"),
        new("ssh_approval_check", "匹配当前审批策略", "admin", RegisteredPaletteAccess.Management, RegisteredPaletteArgument.Host, "approval.policy_editor"),
        new("ssh_webhook_config", "配置 Webhook 通知", "admin", RegisteredPaletteAccess.Settings),
        new("ssh_config_export", "导出团队配置", "admin", RegisteredPaletteAccess.Settings, Surface: RegisteredPaletteSurface.Team),
        new("ssh_config_import", "预览并导入团队配置", "admin", RegisteredPaletteAccess.Settings, Surface: RegisteredPaletteSurface.Team),
        new("ssh_config_import_preview", "预览团队配置差异", "admin", RegisteredPaletteAccess.Settings, Surface: RegisteredPaletteSurface.Team),
        new("ssh_sync_diff", "查看 SSH 同步差异", "admin", RegisteredPaletteAccess.Settings, Surface: RegisteredPaletteSurface.Sync),
        new("ssh_sync_export", "导出 OpenSSH Include", "admin", RegisteredPaletteAccess.Settings, Surface: RegisteredPaletteSurface.Sync),
        new("ssh_redact_rule_list", "脱敏规则列表", "rules", RegisteredPaletteAccess.Settings, RegisteredPaletteArgument.Name),
        new("ssh_redact_rule_add", "新增脱敏规则", "rules", RegisteredPaletteAccess.Settings, RegisteredPaletteArgument.Name),
        new("ssh_redact_rule_update", "编辑脱敏规则", "rules", RegisteredPaletteAccess.Settings, RegisteredPaletteArgument.Name),
        new("ssh_redact_rule_remove", "删除脱敏规则", "rules", RegisteredPaletteAccess.Settings, RegisteredPaletteArgument.Name),
        new("ssh_redact_rule_reset", "恢复默认脱敏规则", "rules", RegisteredPaletteAccess.Settings),
        new("ssh_highlight_rule_list", "高亮规则列表", "rules", RegisteredPaletteAccess.Settings, RegisteredPaletteArgument.Name),
        new("ssh_highlight_rule_add", "新增终端高亮规则", "rules", RegisteredPaletteAccess.Settings, RegisteredPaletteArgument.Name),
        new("ssh_highlight_rule_update", "编辑终端高亮规则", "rules", RegisteredPaletteAccess.Settings, RegisteredPaletteArgument.Name),
        new("ssh_highlight_rule_remove", "删除终端高亮规则", "rules", RegisteredPaletteAccess.Settings, RegisteredPaletteArgument.Name),
        new("ssh_highlight_rule_reset", "恢复默认终端高亮规则", "rules", RegisteredPaletteAccess.Settings),
        new("ssh_algo_prefs_get", "查看 SSH 算法偏好", "rules", RegisteredPaletteAccess.Settings),
        new("ssh_algo_prefs_set", "保存 SSH 算法偏好", "rules", RegisteredPaletteAccess.Settings),
        new("ssh_algo_prefs_clear", "清除 SSH 算法偏好", "rules", RegisteredPaletteAccess.Settings),
        new("ssh_audit_export", "筛选并另存审计记录", "diagnostics", RegisteredPaletteAccess.NonFile),
        new("ssh_doctor", "运行所选服务诊断", "diagnostics", RegisteredPaletteAccess.Settings, RegisteredPaletteArgument.Service, Surface: RegisteredPaletteSurface.Sync),
        new("ssh_metrics", "查看当前运行指标", "diagnostics", RegisteredPaletteAccess.NonFile, Capabilities: "remote.workflow.metrics"),
        new("ssh_metrics_trend", "查看指标趋势", "diagnostics", RegisteredPaletteAccess.NonFile, Capabilities: "remote.workflow.metrics"),
        new("ssh_health_snapshot", "查看或主动采集健康快照", "diagnostics", RegisteredPaletteAccess.NonFile),
        new("ssh_daemon_diagnose", "检查登记服务连通性", "diagnostics", Argument: RegisteredPaletteArgument.Service),
        new("ssh_daemon_version_check", "查看登记服务版本与兼容性", "diagnostics", Argument: RegisteredPaletteArgument.Service),
        new("ssh_daemons_view", "登记服务概况", "diagnostics"),
        new("ssh_events_subscribe", "MCP 客户端维护事件订阅游标", "diagnostics", RegisteredPaletteAccess.Protocol, Surface: RegisteredPaletteSurface.Protocol)
    ];

    internal static RegisteredPaletteQuery Parse(string query)
    {
        string term = query.TrimStart();
        if (term.StartsWith('>')) term = term[1..].TrimStart();
        int length = 0;
        while (length < term.Length && !char.IsWhiteSpace(term[length])) length++;
        var tool = Tools.FirstOrDefault(x => x.Name.Equals(term[..length], StringComparison.OrdinalIgnoreCase));
        return new(term.Trim(), tool, tool == null ? "" : term[length..].TrimStart());
    }

    internal static IEnumerable<RegisteredPaletteTool> Filter(RegisteredPaletteQuery query)
    {
        if (query.Tool != null) return new[] { query.Tool };
        var terms = query.Search.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        return Tools.Where(tool => terms.All(word =>
            $"{tool.Name} {tool.Label} {tool.Group}".Contains(word, StringComparison.OrdinalIgnoreCase)));
    }

    internal static bool TryTarget(RegisteredPaletteTool tool, string raw, string alias,
        IEnumerable<string> hosts, out RegisteredPaletteTarget target, out string? error)
    {
        target = new();
        error = null;
        if (raw.Length == 0) return true;
        if (raw.Contains('\0')) { error = "参数中含有无效字符。"; return false; }
        switch (tool.Argument)
        {
            case RegisteredPaletteArgument.Host:
                if (hosts.Contains(raw, StringComparer.Ordinal)) { target = new(Host: raw); return true; }
                error = "所选登记服务中没有这个完整主机别名。";
                break;
            case RegisteredPaletteArgument.File:
                foreach (string host in hosts.OrderByDescending(x => x.Length))
                {
                    if (!raw.StartsWith(host, StringComparison.Ordinal)) continue;
                    if (raw.Length == host.Length) { target = new(Host: host); return true; }
                    if (!char.IsWhiteSpace(raw[host.Length])) continue;
                    string path = raw[host.Length..].TrimStart();
                    if (AbsolutePath(path)) { target = new(host, path); return true; }
                    error = "请输入 SSH 主机别名和远端绝对路径。";
                    return false;
                }
                if (AbsolutePath(raw)) { target = new(Path: raw); return true; }
                error = "所选登记服务中没有这个完整主机别名。";
                break;
            case RegisteredPaletteArgument.Task:
                if (TaskId(raw)) { target = new(Object: raw); return true; }
                error = "请输入完整的后台任务 ID。";
                break;
            case RegisteredPaletteArgument.Id:
                if (Guid.TryParseExact(raw, "D", out var id) && id != Guid.Empty)
                { target = new(Object: id.ToString("D")); return true; }
                error = "请输入完整的对象 UUID。";
                break;
            case RegisteredPaletteArgument.Service:
                if (raw == alias) { target = new(Object: raw); return true; }
                error = "请输入当前登记服务的完整别名。";
                break;
            case RegisteredPaletteArgument.Environment:
                if (raw == "local" || (raw.StartsWith("local:", StringComparison.Ordinal) && raw.Length > 6))
                { target = new(Object: raw); return true; }
                error = "请输入所选服务上的 local 或 local:<环境>。";
                break;
            case RegisteredPaletteArgument.Name:
                target = new(Object: raw);
                return true;
            case RegisteredPaletteArgument.Path:
                target = new(Path: raw);
                return true;
            default:
                error = "此工具入口不接受附加参数。";
                break;
        }
        return false;
    }

    internal static bool AbsolutePath(string path) => path.StartsWith('/') && !path.Contains('\0') &&
        !path.Split('/').Any(segment => segment is "." or "..");

    internal static RegisteredPaletteTarget OperationTarget(string tool, string raw)
    {
        if (tool is not ("ssh_exec" or "ssh_audit" or "ssh_approval_list" or "ssh_forward_control"))
            throw new System.IO.InvalidDataException("此工具不支持从其他窗口直接打开。");
        if (raw.Length > 64 * 1024)
            throw new System.IO.InvalidDataException("操作预填参数过长。");
        using var document = JsonDocument.Parse(string.IsNullOrWhiteSpace(raw) ? "{}" : raw);
        if (document.RootElement.ValueKind != JsonValueKind.Object)
            throw new System.IO.InvalidDataException("操作预填需要 JSON 对象。");

        string? host = null, command = null, id = null;
        var keys = new HashSet<string>(StringComparer.Ordinal);
        foreach (var field in document.RootElement.EnumerateObject())
        {
            if (!keys.Add(field.Name) || field.Value.ValueKind != JsonValueKind.String ||
                field.Value.GetString() is not { } value || string.IsNullOrWhiteSpace(value) || value.Contains('\0'))
                throw new System.IO.InvalidDataException($"预填参数「{field.Name}」无效。");
            switch (field.Name)
            {
                case "host": host = value; break;
                case "command" when tool == "ssh_exec": command = value; break;
                case "id" when tool is "ssh_approval_list" or "ssh_forward_control" && Guid.TryParseExact(value, "D", out var uuid) && uuid != Guid.Empty:
                    id = uuid.ToString("D"); break;
                default: throw new System.IO.InvalidDataException($"此操作不接受预填参数「{field.Name}」。");
            }
        }
        if (tool == "ssh_exec" && host == null)
            throw new System.IO.InvalidDataException("请从当前登记服务选择完整的 SSH 主机别名。");
        if (tool == "ssh_forward_control" && (id == null || host != null))
            throw new System.IO.InvalidDataException("请从当前登记服务选择完整的隧道 UUID。");
        return new(Host: host, Object: id, Command: command);
    }

    internal static bool TaskId(string id) => id.Length is > 0 and <= 128 && id is not "." and not ".." &&
        id.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_' or '.');
}
