using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

internal sealed record HealthServiceBinding(string? Alias, string? RegistryRevision, string Prefix,
    MonitorHealth Local, MonitorHealth Target)
{
    internal bool Matches(HealthServiceBinding current) => Alias == current.Alias &&
        RegistryRevision == current.RegistryRevision && Prefix == current.Prefix &&
        !current.Local.RestartedSince(Local) && !current.Target.RestartedSince(Target);
}

internal sealed record HealthTarget(string Host, HostEntry[] Profiles, HostProxy[] Proxies)
{
    internal string Display => string.Join(" → ", Profiles.Select(profile => $"{profile.Name} ({profile.Address})")) +
        (Proxies.Length == 0 ? "" : $" · 代理 {string.Join(" → ", Proxies.Select(proxy => $"{proxy.Name} ({proxy.Host}:{proxy.Port})"))}");

    internal bool Matches(HealthTarget other) => Host == other.Host &&
        Profiles.Length == other.Profiles.Length && Profiles.Zip(other.Profiles).All(pair =>
            SharedHostRoute.SameConnection(pair.First, pair.Second)) && Proxies.SequenceEqual(other.Proxies);
}

internal sealed record HealthCollectionOptions(HealthServiceBinding Binding, HealthTarget[] Targets)
{
    internal HealthCollectionPlan? Plan(IReadOnlySet<string> hosts, string seconds)
    {
        if (hosts.Count == 0 || !int.TryParse(seconds, NumberStyles.None, CultureInfo.InvariantCulture, out var timeout) ||
            timeout is < 1 or > 120 || Binding.Target.InstanceId is not { } id || id == Guid.Empty) return null;
        var selected = Targets.Where(target => hosts.Contains(target.Host)).ToArray();
        return selected.Length == hosts.Count ? new HealthCollectionPlan(Binding, selected, timeout) : null;
    }
}

internal sealed record HealthCollectionPlan(HealthServiceBinding Binding, HealthTarget[] Targets, int TimeoutSecs)
{
    internal bool Matches(HealthCollectionOptions current) => Binding.Matches(current.Binding) &&
        Targets.All(target => current.Targets.Any(target.Matches));

    internal HealthCollectionRequest Request() => new(Targets.Select(target => target.Host).ToArray(), TimeoutSecs,
        Binding.Target.InstanceId!.Value, Targets.Select(target => new ExpectedExecRoute(target.Profiles, target.Proxies)).ToArray());
}

internal sealed record HealthCollectionRequest(string[] Hosts, int TimeoutSecs, Guid ExpectedInstance,
    ExpectedExecRoute[] ExpectedRoutes);

internal sealed record HealthSnapshotHost([property: JsonRequired] string Host, [property: JsonRequired] bool Reachable,
    [property: JsonRequired] DateTimeOffset CollectedAt, ulong? LatencyMs, string? Uptime, string? LoadAvg,
    string? DiskUsage, string? MemoryUsage, string? Error)
{
    internal bool TimedOut
    {
        get
        {
            var message = Error?.ToLowerInvariant() ?? "";
            return !Reachable && (message.StartsWith("timed out after ", StringComparison.Ordinal) ||
                message.StartsWith("the ssh handshake did not finish within ", StringComparison.Ordinal) ||
                message.StartsWith("ssh session channel open timed out after ", StringComparison.Ordinal) ||
                message.StartsWith("ssh command timed out", StringComparison.Ordinal) ||
                message.StartsWith("ssh connection timed out", StringComparison.Ordinal) ||
                message.StartsWith("ssh keyboard-interactive challenge timed out", StringComparison.Ordinal) ||
                message.StartsWith("failed to connect to ", StringComparison.Ordinal) &&
                (message.Contains(": connection timed out") || message.Contains(": operation timed out")));
        }
    }
    internal string Status => Reachable ? "可达" : TimedOut ? "采集超时" : "不可达";
}

internal sealed record HealthSnapshot(DateTimeOffset? CollectedAt, ulong? TotalMs, HealthSnapshotHost[]? Hosts, string? Error)
{
    internal bool IsAbsent => Error == "no health snapshot available" && CollectedAt == null && Hosts == null;
    internal bool IsStale(DateTimeOffset now) => CollectedAt is { } timestamp && now - timestamp >= TimeSpan.FromMinutes(15);
    internal bool IsValid => CollectedAt is { } timestamp && timestamp != default && TotalMs != null && Error == null &&
        Hosts != null && Hosts.All(host => host != null && !string.IsNullOrWhiteSpace(host.Host) && host.CollectedAt != default) &&
        Hosts.Select(host => host.Host).Distinct(StringComparer.Ordinal).Count() == Hosts.Length;
    internal bool Matches(HealthCollectionPlan plan) => IsValid &&
        Hosts!.Select(host => host.Host).ToHashSet(StringComparer.Ordinal).SetEquals(plan.Targets.Select(target => target.Host));
}

internal sealed record HealthDoctorCheck([property: JsonRequired] string Name, [property: JsonRequired] string Status,
    [property: JsonRequired] string Detail)
{
    internal string DisplayStatus => Status switch { "pass" => "通过", "warn" => "警告", _ => "失败" };
}

internal static class HealthDoctorSummary
{
    private static readonly Dictionary<string, string> CheckIds = new(StringComparer.Ordinal)
    {
        ["embedded SSH transport"] = "ssh_transport", ["embedded key generation"] = "key_generation",
        ["config directory"] = "config_directory", ["hosts.json"] = "hosts_config", ["credential tags"] = "credential_tags",
        ["daemon.token"] = "daemon_token", ["daemon health"] = "daemon_health", ["risk_rules.toml (risk rules)"] = "risk_rules",
        ["playbooks.toml (playbooks)"] = "playbooks", ["remotes.toml (remote daemons)"] = "remotes",
        ["webhook.toml (webhook config)"] = "webhook", ["audit log"] = "audit_log"
    };

    internal static HealthDoctorCheck[] Parse(string json)
    {
        var rows = JsonSerializer.Deserialize<HealthDoctorCheck[]>(json, DaemonClient.ReviewJson);
        if (rows is not { Length: > 0 } || rows.Any(row => row == null || string.IsNullOrWhiteSpace(row.Name) ||
            row.Detail == null || row.Status is not ("pass" or "warn" or "fail")))
            throw new JsonException("无法识别 doctor 检查项目");
        return rows;
    }

    internal static string Redacted(HealthDoctorCheck[] rows) => JsonSerializer.Serialize(new
    {
        Checks = rows.Select(check => new
        {
            Id = CheckIds.GetValueOrDefault(check.Name, "other"),
            Status = check.Status is "pass" or "warn" or "fail" ? check.Status : "unknown"
        })
    }, DaemonClient.ReviewJson);
}
