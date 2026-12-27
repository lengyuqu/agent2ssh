using System;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    private sealed record RegisteredManagementReply([property: JsonRequired] MonitorHealth Health,
        [property: JsonRequired] HostEntry[] Hosts, bool? Management, bool PrivateManagement,
        bool ServiceSettings, bool TrustedServiceManagement, bool NonFile, bool Advanced,
        bool Files, bool ServiceManagement);

    internal async Task<RegisteredManagementBinding> BindRegisteredManagement(string alias, CancellationToken ct,
        RegisteredConnectionBinding? expected = null)
    {
        if (!Endpoint.IsLoopback) throw new MonitorReadException(MonitorIssue.Refused);
        var local = await ReadLocalMonitorHealth(ct, expected?.Local).ConfigureAwait(false);
        if (local.InstanceId is not { } localId || localId == Guid.Empty ||
            local.Capabilities?.Contains(RegisteredConnectionBinding.Workflow) != true)
            throw new MonitorReadException(MonitorIssue.Unsupported);
        var registry = await ReadMonitorRegistry(ct).ConfigureAwait(false);
        if (!registry.Entries.Any(entry => entry.Alias == alias) ||
            expected != null && (expected.Alias != alias || expected.Registry.Revision != registry.Revision))
            throw new DaemonInstanceChangedException();
        var reply = await Manage<RegisteredManagementReply>(HttpMethod.Post, "remote-workflow/bind",
            new { alias, registry = registry.Revision }, ct, readOnly: true, workflowInstance: localId).ConfigureAwait(false);
        ValidateMonitorHealth(reply.Health);
        if (reply.Health.InstanceId is not { } peer || peer == Guid.Empty || peer == localId)
            throw new DaemonInstanceChangedException();
        var binding = new RegisteredConnectionBinding(alias, registry, local, reply.Health, reply.Management);
        if (expected != null && !expected.SameTarget(binding)) throw new DaemonInstanceChangedException();
        if (reply.Hosts == null || reply.Hosts.Any(item => item is not { Name.Length: > 0 }) ||
            reply.Hosts.Select(item => item.Name).Distinct(StringComparer.Ordinal).Count() != reply.Hosts.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        await ReadLocalMonitorHealth(ct, local).ConfigureAwait(false);
        return new(binding, reply.Hosts, reply.PrivateManagement, reply.ServiceSettings, reply.TrustedServiceManagement,
            reply.NonFile, reply.Advanced, reply.Files, reply.ServiceManagement);
    }

    private async Task<T> RegisteredManagement<T>(RegisteredManagementBinding binding, HttpMethod method, string path,
        CancellationToken ct, object? body = null, Action? sending = null)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        if (sending == null) deadline.CancelAfter(TimeSpan.FromSeconds(18));
        return await Manage<T>(method, binding.Connection.Prefix + path, body, deadline.Token, readOnly: true,
            transport: filesHttp, workflowInstance: binding.Connection.Local.InstanceId, sending: sending).ConfigureAwait(false);
    }

    private static void RequireRegisteredManagement(bool allowed)
    {
        if (!allowed) throw new MonitorReadException(MonitorIssue.Refused);
    }

    internal async Task<DesktopWebDavConfigView> ReadRegisteredWebDav(RegisteredManagementBinding binding, CancellationToken ct)
    {
        RequireRegisteredManagement(binding.CanWebDav);
        var view = await RegisteredManagement<DesktopWebDavConfigView>(binding, HttpMethod.Get, "webdav/config", ct)
            .ConfigureAwait(false);
        RegisteredManagementModel.CheckWebDavView(view);
        return view;
    }

    internal Task<DesktopWebDavConfigView> SaveRegisteredWebDav(RegisteredManagementBinding binding, JsonObject update,
        CancellationToken ct, Action sending)
    {
        RequireRegisteredManagement(binding.CanWebDav);
        return RegisteredManagement<DesktopWebDavConfigView>(binding, HttpMethod.Put, "webdav/config", ct, update, sending);
    }

    internal Task<DesktopWebDavStatus> TestRegisteredWebDav(RegisteredManagementBinding binding,
        DesktopWebDavConfigView before, CancellationToken ct, Action sending) =>
        RunRegisteredWebDav<DesktopWebDavStatus>(binding, RegisteredWebDavAction.Test, "test", before, null, ct, sending);

    internal Task<DesktopWebDavStatus> PushRegisteredWebDav(RegisteredManagementBinding binding,
        DesktopWebDavConfigView before, CancellationToken ct, Action sending) =>
        RunRegisteredWebDav<DesktopWebDavStatus>(binding, RegisteredWebDavAction.Push, "push", before, null, ct, sending);

    internal Task<DesktopWebDavPullResult> PullRegisteredWebDav(RegisteredManagementBinding binding,
        DesktopWebDavConfigView before, CancellationToken ct, Action sending) =>
        RunRegisteredWebDav<DesktopWebDavPullResult>(binding, RegisteredWebDavAction.Pull, "pull", before, null, ct, sending);

    internal Task<DesktopWebDavRestoreResult> RestoreRegisteredWebDav(RegisteredManagementBinding binding,
        DesktopWebDavConfigView before, RegisteredWebDavDownload? download, bool latest, CancellationToken ct, Action sending)
    {
        if (!latest && (download == null || !download.Matches(binding.Connection, before.Target) ||
            !WebDavModel.RestoreDownloadIdUsable(download.Result.Id, out _)))
            throw new InvalidOperationException("下载备份的服务、目标或 ID 已变化。");
        return RunRegisteredWebDav<DesktopWebDavRestoreResult>(binding,
            latest ? RegisteredWebDavAction.RestoreLatest : RegisteredWebDavAction.RestoreDownload,
            "restore", before, latest ? null : download!.Result.Id, ct, sending);
    }

    private Task<T> RunRegisteredWebDav<T>(RegisteredManagementBinding binding, RegisteredWebDavAction action, string path,
        DesktopWebDavConfigView before, string? downloadId, CancellationToken ct, Action sending)
    {
        RequireRegisteredManagement(binding.CanWebDav);
        if (RegisteredManagementModel.WebDavBlock(before, action) is { } block)
            throw new InvalidOperationException(block);
        return RegisteredManagement<T>(binding, HttpMethod.Post, "webdav/" + path, ct, before.Target.Request(downloadId), sending);
    }

    internal async Task<ResidentSummary[]> RegisteredResidentSessions(RegisteredManagementBinding binding, CancellationToken ct)
    {
        RequireRegisteredManagement(binding.CanResident);
        var sessions = await RegisteredManagement<ResidentSummary[]>(binding, HttpMethod.Get, "resident-sessions", ct)
            .ConfigureAwait(false);
        if (sessions.Any(session => session == null || !Guid.TryParseExact(session.Id, "D", out _) ||
            !RegisteredManagementModel.LocalTarget(session.Host) || session.Label == null) ||
            sessions.Select(session => session.Id).Distinct(StringComparer.Ordinal).Count() != sessions.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        return sessions;
    }

    internal async Task<ResidentDetail> RegisteredResidentDetail(RegisteredManagementBinding binding,
        ResidentSummary session, CancellationToken ct)
    {
        RequireRegisteredManagement(binding.CanResident);
        if (!Guid.TryParseExact(session.Id, "D", out _)) throw new ArgumentException("无效的常驻会话 ID。");
        var result = await RegisteredManagement<ResidentDetail>(binding, HttpMethod.Get,
            $"resident-sessions/{Segment(session.Id)}", ct).ConfigureAwait(false);
        if (result.Id != session.Id || result.Host != session.Host || result.Output == null)
            throw new DaemonInstanceChangedException();
        return result;
    }

    internal async Task<string[]> RegisteredExecEnvironments(RegisteredManagementBinding binding, CancellationToken ct)
    {
        RequireRegisteredManagement(binding.CanLocalExec);
        var data = await RegisteredManagement<LocalEnvironmentList>(binding, HttpMethod.Get, "local-environments", ct)
            .ConfigureAwait(false);
        if (data.Environments == null || data.Environments.Any(item => item == null ||
            !RegisteredManagementModel.LocalTarget(item.Id)))
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        return data.Environments.Where(item => item.Valid).Select(item => item.Id).Append("local")
            .Distinct(StringComparer.Ordinal).ToArray();
    }

    internal async Task<ExecResult> ExecuteRegisteredOnce(RegisteredManagementBinding binding, ExecRequest request,
        CancellationToken ct, Action sending)
    {
        RequireRegisteredManagement(binding.CanLocalExec);
        if (!RegisteredManagementModel.LocalTarget(request.Host) || request.Force != false ||
            request.ContainerTarget != null || string.IsNullOrWhiteSpace(request.Command) ||
            string.IsNullOrWhiteSpace(request.ChangeId))
            throw new ArgumentException("一次性执行缺少登记服务环境、命令或回查编号。");
        var result = await RegisteredManagement<ExecResult>(binding, HttpMethod.Post, "local-exec", ct, request, sending)
            .ConfigureAwait(false);
        if (!RemoteContainerService.ValidReceipt(request, result))
            throw new InvalidDataException("一次性执行回执与原请求不匹配。");
        return result;
    }

    internal async Task<AuditEntry?> ReadRegisteredExecAudit(RegisteredManagementBinding binding, ExecRequest request,
        CancellationToken ct)
    {
        RequireRegisteredManagement(binding.CanResident);
        var rows = await RegisteredManagement<AuditEntry[]>(binding, HttpMethod.Get,
            $"audit?host={Segment(request.Host)}&limit=100", ct).ConfigureAwait(false);
        return rows.FirstOrDefault(item => RegisteredManagementModel.AuditMatches(item, request));
    }

    internal async Task<HostProxy[]> ReadRegisteredProxies(RegisteredManagementBinding binding, CancellationToken ct)
    {
        RequireRegisteredManagement(binding.CanProxies);
        var rows = await RegisteredManagement<HostProxy[]>(binding, HttpMethod.Get, "proxies", ct).ConfigureAwait(false);
        if (rows.Any(item => item is not { Id.Length: > 0, Name.Length: > 0, Host.Length: > 0, Protocol.Length: > 0 }) ||
            rows.Select(item => item.Id).Distinct(StringComparer.Ordinal).Count() != rows.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        return rows;
    }

    internal Task<HostProxy> SaveRegisteredProxy(RegisteredManagementBinding binding, HostProxy proxy,
        CancellationToken ct, Action sending)
    {
        RequireRegisteredManagement(binding.CanWriteProxies);
        return RegisteredManagement<HostProxy>(binding, HttpMethod.Post, "proxies", ct, proxy, sending);
    }

    internal Task<JsonElement> RemoveRegisteredProxy(RegisteredManagementBinding binding, HostProxy proxy,
        CancellationToken ct, Action sending)
    {
        RequireRegisteredManagement(binding.CanWriteProxies);
        return RegisteredManagement<JsonElement>(binding, HttpMethod.Delete, $"proxies/{Segment(proxy.Id)}", ct, new { }, sending);
    }

    internal async Task<ApprovalPolicyDocument> ReadRegisteredPolicies(RegisteredManagementBinding binding, CancellationToken ct)
    {
        RequireRegisteredManagement(binding.CanPolicies);
        var result = await RegisteredManagement<ApprovalPolicyDocument>(binding, HttpMethod.Get, ApprovalPolicyEditor, ct)
            .ConfigureAwait(false);
        result.CheckProjection();
        return result;
    }

    internal async Task<ApprovalPolicyDocument> SaveRegisteredPolicies(RegisteredManagementBinding binding,
        ApprovalPolicyEdit edit, CancellationToken ct, Action sending)
    {
        RequireRegisteredManagement(binding.CanWritePolicies);
        var result = await RegisteredManagement<ApprovalPolicyDocument>(binding, HttpMethod.Put, ApprovalPolicyEditor, ct,
            edit, sending).ConfigureAwait(false);
        result.CheckProjection();
        return result;
    }
}
