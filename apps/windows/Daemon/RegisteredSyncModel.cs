using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

internal sealed record RegisteredSyncPreview(RegisteredConnectionBinding Binding, HostEntry[] Hosts, SshSyncDiff Diff)
{
    // The registered API selects the account by instance. It never accepts a client path.
    internal const string SshConfig = "~/.ssh/config";
    internal const string Include = "~/.ssh/config.d/agent2ssh.conf";

    internal bool Matches(RegisteredSyncPreview current) => Binding.SameTarget(current.Binding) &&
        Binding.Peer.Version == current.Binding.Peer.Version && Binding.Local.Version == current.Binding.Local.Version &&
        SameExportHosts(Hosts, current.Hosts) &&
        Diff.OnlyInAgent2ssh.SequenceEqual(current.Diff.OnlyInAgent2ssh) &&
        Diff.OnlyInSshConfig.SequenceEqual(current.Diff.OnlyInSshConfig) &&
        Diff.Conflicts.SequenceEqual(current.Diff.Conflicts) && Diff.Matching.SequenceEqual(current.Diff.Matching);

    private static bool SameExportHosts(HostEntry[] left, HostEntry[] right) => left.Length == right.Length &&
        left.Zip(right).All(pair =>
        {
            var (a, b) = pair;
            return a.Name == b.Name && a.Host == b.Host && a.User == b.User && a.Port == b.Port &&
                a.KeyPath == b.KeyPath && a.JumpHost == b.JumpHost && a.Group == b.Group && a.Env == b.Env &&
                a.Role == b.Role && (a.Tags ?? []).SequenceEqual(b.Tags ?? []);
        });

    internal static RegisteredSyncPreview Create(RegisteredManagementBinding target, SshSyncDiff diff)
    {
        if (diff.OnlyInAgent2ssh is not { } agent || diff.OnlyInSshConfig is not { } ssh ||
            diff.Conflicts is not { } conflicts || diff.Matching is not { } matching ||
            agent.Concat(ssh).Any(row => row is not { Name.Length: > 0, Host.Length: > 0 } ||
                row.Port is < 0 or > 65535) ||
            conflicts.Any(row => row is not { Name.Length: > 0, Field.Length: > 0, Agent2sshValue: not null, SshConfigValue: not null }) ||
            matching.Any(string.IsNullOrWhiteSpace) ||
            conflicts.Select(row => (row.Name, row.Field)).Distinct().Count() != conflicts.Length)
            throw new InvalidDataException("登记服务返回的 SSH 差异不完整。");

        var shared = matching.Concat(conflicts.Select(row => row.Name).Distinct(StringComparer.Ordinal));
        var allNames = shared.Concat(agent.Select(row => row.Name)).Concat(ssh.Select(row => row.Name)).ToArray();
        if (allNames.Distinct(StringComparer.Ordinal).Count() != allNames.Length)
            throw new InvalidDataException("登记服务返回的 SSH 差异含重复主机。");

        return new(target.Connection, target.Hosts.OrderBy(host => host.Name, StringComparer.Ordinal).ToArray(), diff with
        {
            OnlyInAgent2ssh = agent.OrderBy(row => row.Name, StringComparer.Ordinal).ToArray(),
            OnlyInSshConfig = ssh.OrderBy(row => row.Name, StringComparer.Ordinal).ToArray(),
            Conflicts = conflicts.OrderBy(row => row.Name, StringComparer.Ordinal).ThenBy(row => row.Field, StringComparer.Ordinal).ToArray(),
            Matching = matching.Order(StringComparer.Ordinal).ToArray()
        });
    }

    internal bool HasCompleteHosts => Diff.OnlyInAgent2ssh.Select(row => row.Name)
        .Concat(Diff.Conflicts.Select(row => row.Name)).Concat(Diff.Matching).ToHashSet(StringComparer.Ordinal)
        .SetEquals(Hosts.Select(host => host.Name));

    internal void CheckReceipt(RegisteredSyncReceipt receipt)
    {
        if (receipt.HostsExported != Hosts.Length || !RegisteredSyncModel.IsIncludePath(receipt.Path))
            throw new InvalidDataException("导出回执的路径或主机数量与已核对的预览不符。");
    }
}

internal sealed record RegisteredSyncReceipt([property: JsonRequired] string Path,
    [property: JsonRequired] int HostsExported);

internal sealed record RegisteredDoctorReport([property: JsonRequired] string Version,
    [property: JsonRequired] ulong UptimeSecs, [property: JsonRequired] string OverallStatus,
    [property: JsonRequired] RegisteredDoctorCheck[] Checks)
{
    private static readonly string[] RequiredChecks = ["daemon", "config_directory", "hosts_config", "embedded_ssh", "embedded_keygen"];

    internal void Validate(RegisteredConnectionBinding binding)
    {
        if (Version != binding.Peer.Version || !RegisteredSyncModel.ValidDoctorStatus(OverallStatus) || Checks == null ||
            Checks.Any(item => item is not { Id.Length: > 0, Detail.Length: > 0 } ||
                !RegisteredSyncModel.ValidDoctorStatus(item.Status)) ||
            Checks.Select(item => item.Id).Distinct(StringComparer.Ordinal).Count() != Checks.Length ||
            RequiredChecks.Except(Checks.Select(item => item.Id), StringComparer.Ordinal).Any())
            throw new InvalidDataException("登记服务返回的 Doctor 报告不完整或与绑定版本不符。");
    }
}

internal sealed record RegisteredDoctorCheck([property: JsonRequired] string Id,
    [property: JsonRequired] string Status, [property: JsonRequired] string Detail)
{
    internal string Label => Id switch
    {
        "daemon" => "服务进程", "config_directory" => "配置目录", "hosts_config" => "主机配置",
        "embedded_ssh" => "内置 SSH 传输", "embedded_keygen" => "内置密钥生成", _ => Id
    };

    internal string Explanation => Detail switch
    {
        "serving" => "正在响应请求。", "available" => "服务配置目录可用。", "unavailable" => "服务配置目录不可用。",
        "loaded" => "主机配置可读取且格式有效。", "defaults" => "服务正在使用默认主机配置。",
        "invalid" => "主机配置格式无效。", "unreadable" => "无法读取主机配置。",
        "not_checked" => "配置目录不可用，无法检查主机配置。", "built_in" => "随当前服务构建提供。", _ => Detail
    };
}

internal static class RegisteredSyncModel
{
    internal const string ExtendedCapability = "remote.workflow.extended_settings";
    internal const string Stale = "登记服务或原实例已变化。请刷新登记服务列表并重新选择。";
    internal const string PreviewChanged = "SSH 差异或导出主机配置已变化。请核对最新差异并重新确认。";
    private const string NoPermission = "当前登记或服务令牌缺少完整管理权限。";
    private const string OldPeer = "所选服务版本不支持此操作。请更新对端 daemon。";
    private const string Offline = "登记服务失联，或请求超时。请检查本机登记代理和所选服务。";

    internal static string? Block(RegisteredManagementBinding target)
    {
        if (!Supports(target.Connection.Local)) return "本机登记代理版本缺少 SSH 同步及 Doctor 的扩展能力。请更新本机 daemon。";
        if (!Supports(target.Connection.Peer)) return OldPeer;
        if (!target.Settings) return NoPermission;
        return target.Trusted ? null : "此项设置需要 HTTPS 或回环 IP 登记地址。";
    }

    private static bool Supports(MonitorHealth health) => health.Capabilities?.Contains(ExtendedCapability) == true &&
        health.Capabilities.Contains(RegisteredManagementBinding.SettingsCapability);

    internal static bool IsIncludePath(string? path)
    {
        if (string.IsNullOrWhiteSpace(path) || path.Any(char.IsControl)) return false;
        bool windows = path.StartsWith("\\\\", StringComparison.Ordinal) ||
            path.Length >= 3 && char.IsAsciiLetter(path[0]) && path[1] == ':' && path[2] is '\\' or '/';
        if (!windows && !path.StartsWith('/')) return false;
        var parts = (windows ? path.Replace('\\', '/') : path).Split('/', StringSplitOptions.RemoveEmptyEntries);
        return parts.Length >= 3 && !parts.Any(part => part is "." or "..") &&
            string.Join('/', parts[^3..]).Equals(RegisteredSyncPreview.Include[2..],
                windows ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal);
    }

    internal static bool ValidDoctorStatus(string? status) => status is "ok" or "warning" or "error";
    internal static string DoctorStatus(string status) => status switch { "ok" => "通过", "warning" => "警告", _ => "失败" };

    internal static string Describe(Exception error) => error switch
    {
        DaemonInstanceChangedException or MonitorReadException { Issue: MonitorIssue.Changed } => Stale,
        DaemonApiException { Code: "remote_workflow_unsupported" or "remote_service_settings_unsupported" or
            "remote_settings_upgrade_required" } => OldPeer,
        DaemonApiException { Code: "remote_service_transport_required" } => "此项设置需要 HTTPS 或回环 IP 登记地址。",
        DaemonApiException { Code: "remote_unavailable" } => Offline,
        HttpRequestException { StatusCode: HttpStatusCode.Conflict or HttpStatusCode.PreconditionFailed } => Stale,
        HttpRequestException { StatusCode: HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden } or
            MonitorReadException { Issue: MonitorIssue.Refused } => NoPermission,
        HttpRequestException { StatusCode: HttpStatusCode.NotFound or HttpStatusCode.MethodNotAllowed or HttpStatusCode.NotImplemented } => OldPeer,
        HttpRequestException { StatusCode: null } or OperationCanceledException or
            MonitorReadException { Issue: MonitorIssue.Offline } => Offline,
        MonitorReadException { Issue: MonitorIssue.Unsupported } => "本机登记代理缺少所需能力。请更新本机 daemon。",
        JsonException or MonitorReadException { Issue: MonitorIssue.InvalidResponse } => "登记服务返回了无法识别的数据。",
        HttpRequestException request => $"所选服务请求失败（HTTP {(int?)request.StatusCode}）。{request.Message}",
        _ => error.Message
    };
}
