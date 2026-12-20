using System;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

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
    [property: JsonPropertyName("backup_path")] string? BackupPath)
{
    internal string State => !Detected ? "未检测到"
        : NeedsRebind ? "需重绑"
        : Configured ? "已配置" : "未配置";

    public override string ToString() => $"{Name} · {State}";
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
