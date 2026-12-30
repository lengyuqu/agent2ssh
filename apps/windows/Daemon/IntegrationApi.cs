using System;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record SetupPrompts(string Mcp, string Skill, string Both, string Report)
{
    internal string Compose(string target, bool report) =>
        (target switch {
            "mcp" => Mcp,
            "skills" => Skill,
            "both" => Both,
            _ => throw new ArgumentOutOfRangeException(nameof(target))
        }) + (report ? "\n\n" + Report : "");
}

internal sealed record IntegrationReport(Guid Receipt, string Id, string Kind, string Status, DateTimeOffset Updated)
{
    public string Summary => $"{Id} · {(Kind == "mcp" ? "MCP" : "Skill")} · " +
        (Status switch { "verified" => "已验证", "configured" => "待验证", "failed" => "失败", _ => Status }) +
        $" · {Updated.ToLocalTime():yyyy-MM-dd HH:mm}";
}

internal sealed record GuidedSetup(SetupPrompts Prompts, IntegrationReport[] Reports,
    [property: JsonPropertyName("report_error")] string? ReportError);

/// <summary>
/// One AI client the daemon can register the agent2ssh MCP server into. The route returns one
/// object per client, and `backup_path` is what lets an uninstall restore the original bytes.
/// </summary>
internal sealed record McpIntegration(
    string Id,
    string Name,
    bool Detected,
    bool Configured,
    [property: JsonPropertyName("needs_rebind")] bool NeedsRebind,
    [property: JsonPropertyName("config_path")] string ConfigPath,
    [property: JsonPropertyName("backup_path")] string? BackupPath,
    [property: JsonPropertyName("recommended_command")] string? RecommendedCommand = null)
{
    internal string State => !Detected ? "未检测到"
        : NeedsRebind ? "需重绑"
        : Configured ? "已配置" : "未配置";

    /// <summary>`recommended_command` is the MCP server **program** path, not a full shell
    /// command; older daemons omit it, so it is optional.</summary>
    internal bool HasRecommendedCommand => !string.IsNullOrWhiteSpace(RecommendedCommand);

    public override string ToString() => $"{Name} · {State}";
}

/// <summary>PW12 registration command helpers. The command uses the CLI shipped beside the
/// client and quotes for PowerShell; it carries no secrets and is only copied, never run.</summary>
internal static class McpRegistrationModel
{
    internal static string PowerShellQuote(string value) => "'" + value.Replace("'", "''") + "'";

    internal static string RegistrationCommand(string cliPath, string clientId) =>
        $"& {PowerShellQuote(cliPath)} integrate add {PowerShellQuote(clientId)}";

    /// <summary>The command only makes sense when the daemon names its MCP server program.</summary>
    internal static string DescribeRecommended(string? recommendedCommand) =>
        string.IsNullOrWhiteSpace(recommendedCommand)
            ? "旧版 daemon 未返回 recommended_command（MCP 服务程序路径），无法确认注册目标；仍可用随包 CLI 生成命令。"
            : $"MCP 服务程序（recommended_command）：{recommendedCommand}";
}

/// <summary>
/// The CLI PATH status the route actually returns. This is the *route* shape
/// (`CliPathRouteStatus`), not the internal `CliPathStatus` — the two differ, and using the
/// internal one leaves every field null.
/// </summary>
internal sealed record CliPathStatus(
    bool Installed,
    [property: JsonPropertyName("path_entry")] string PathEntry,
    [property: JsonPropertyName("shell_config_path")] string ShellConfigPath,
    [property: JsonPropertyName("needs_restart")] bool NeedsRestart,
    [property: JsonPropertyName("backup_path")] string? BackupPath)
{
    internal string State => Installed ? "已加入 PATH" : "未加入 PATH";
}

/// <summary>
/// PW12 / F44, F46. MCP registration and CLI PATH are separate capabilities and are gated
/// separately, so a daemon that has one does not imply the other.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<GuidedSetup> GuidedIntegration(CancellationToken ct) =>
        ReadReview<GuidedSetup>("integrations/guided", ct);

    internal Task<bool> ForgetIntegrationReport(Guid receipt, CancellationToken ct) =>
        Manage<bool>(HttpMethod.Delete, $"integrations/guided/{receipt:D}", null, ct);

    internal Task<McpIntegration[]> McpIntegrations(CancellationToken ct) =>
        ReadReview<McpIntegration[]>("integrations/mcp", ct);

    /// <summary>`action` is `configure` or `rebind`; the daemon defaults it when omitted.</summary>
    internal Task<McpIntegration> ConfigureMcp(string agentId, string action, CancellationToken ct) =>
        Manage<McpIntegration>(HttpMethod.Post,
            $"integrations/mcp/{Uri.EscapeDataString(agentId)}", new { action }, ct);

    internal Task<McpIntegration> UninstallMcp(string agentId, CancellationToken ct) =>
        Manage<McpIntegration>(HttpMethod.Delete,
            $"integrations/mcp/{Uri.EscapeDataString(agentId)}", null, ct);

    internal Task<CliPathStatus> CliPath(CancellationToken ct) => ReadReview<CliPathStatus>("cli/path", ct);

    internal Task<CliPathStatus> InstallCliPath(CancellationToken ct) =>
        Manage<CliPathStatus>(HttpMethod.Post, "cli/path", new { }, ct);

    internal Task<CliPathStatus> RemoveCliPath(CancellationToken ct) =>
        Manage<CliPathStatus>(HttpMethod.Delete, "cli/path", null, ct);
}
