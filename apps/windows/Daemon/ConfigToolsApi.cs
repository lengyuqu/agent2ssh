using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>PW18 preview of what a team configuration import would change. Names come from the daemon.</summary>
internal sealed record ConfigDiffPreview(
    [property: JsonPropertyName("hosts_to_add")] string[] HostsToAdd,
    [property: JsonPropertyName("hosts_to_skip")] string[] HostsToSkip,
    [property: JsonPropertyName("hosts_to_update")] string[] HostsToUpdate,
    [property: JsonPropertyName("risk_rules_change")] string? RiskRulesChange,
    [property: JsonPropertyName("playbooks_change")] string? PlaybooksChange,
    [property: JsonPropertyName("summary")] string Summary);

internal sealed record ConfigImportResult(
    [property: JsonPropertyName("hosts_added")] int HostsAdded,
    [property: JsonPropertyName("hosts_skipped")] int HostsSkipped,
    [property: JsonPropertyName("hosts_updated")] int HostsUpdated,
    [property: JsonPropertyName("risk_rules_imported")] bool RiskRulesImported,
    [property: JsonPropertyName("playbooks_imported")] bool PlaybooksImported);

internal sealed record SshSyncHostDiff(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("host")] string Host,
    [property: JsonPropertyName("user")] string? User,
    [property: JsonPropertyName("port")] int? Port)
{
    internal string Label => $"{Name} → {(User == null ? "" : User + "@")}{Host}:{Port ?? 22}";
}

internal sealed record SshSyncConflict(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("field")] string Field,
    [property: JsonPropertyName("agent2ssh_value")] string Agent2sshValue,
    [property: JsonPropertyName("ssh_config_value")] string SshConfigValue)
{
    internal string Label => $"{Name} · {Field}：Agent2SSH {Agent2sshValue} ≠ SSH 配置 {SshConfigValue}";
}

internal sealed record SshSyncDiff(
    [property: JsonPropertyName("only_in_agent2ssh")] SshSyncHostDiff[] OnlyInAgent2ssh,
    [property: JsonPropertyName("only_in_ssh_config")] SshSyncHostDiff[] OnlyInSshConfig,
    [property: JsonPropertyName("conflicts")] SshSyncConflict[] Conflicts,
    [property: JsonPropertyName("matching")] string[] Matching,
    [property: JsonPropertyName("summary")] string Summary);

internal sealed record SshSyncExport(
    [property: JsonPropertyName("path")] string Path,
    [property: JsonPropertyName("hosts_exported")] int HostsExported);

/// <summary>
/// PW18 / F70. Team configuration export, import preview and import, plus the read-only SSH
/// config comparison. The import is deliberately not wrapped in a blind retry: the daemon
/// saves hosts first and then writes rules and playbooks, so a failed request may still have
/// changed part of the configuration. Callers read the actual state back after any outcome.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<JsonElement> ExportTeamConfig(CancellationToken ct) =>
        ReadReview<JsonElement>("config/export", ct);

    internal Task<ConfigDiffPreview> PreviewTeamConfig(JsonElement bundle, CancellationToken ct) =>
        Manage<ConfigDiffPreview>(HttpMethod.Post, "config/import/preview", bundle, ct, readOnly: true);

    internal Task<ConfigImportResult> ImportTeamConfig(JsonElement bundle, CancellationToken ct) =>
        Manage<ConfigImportResult>(HttpMethod.Post, "config/import", bundle, ct);

    internal Task<SshSyncDiff> ReadSshSyncDiff(CancellationToken ct) =>
        ReadReview<SshSyncDiff>("ssh-sync/diff", ct);

    internal Task<SshSyncExport> ExportSshSync(CancellationToken ct) =>
        Manage<SshSyncExport>(HttpMethod.Post, "ssh-sync/export", new { }, ct);
}
