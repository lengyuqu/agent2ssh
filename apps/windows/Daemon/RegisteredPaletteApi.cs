using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record RegisteredPaletteScope(RegisteredConnectionBinding Binding,
    HostEntry[] Hosts, ExpectedExecRoute[] Routes, bool Advanced, bool NonFile,
    bool Settings, bool Service, bool Trusted, bool Container)
{
    internal bool Has(string capability) => Binding.Peer.Capabilities?.Contains(capability) == true;
    private bool Both(string capability) => Has(capability) && Binding.Local.Capabilities?.Contains(capability) == true;

    internal string? Refusal(RegisteredPaletteTool tool)
    {
        if (tool.Surface == RegisteredPaletteSurface.Protocol) return null;
        if (tool.Access == RegisteredPaletteAccess.LocalOnly) return HostContextCopy.L("连接档案与共享记忆当前仅支持本机服务。", "Connection profiles and shared memory are available on the local service.");
        string? upstream = tool.Access switch
        {
            RegisteredPaletteAccess.Management => "remote.workflow.management",
            RegisteredPaletteAccess.Connection => "remote.workflow.connection_control",
            RegisteredPaletteAccess.Advanced => "remote.workflow.advanced",
            RegisteredPaletteAccess.NonFile => "remote.workflow.non_file",
            RegisteredPaletteAccess.Settings => "remote.workflow.service_settings",
            RegisteredPaletteAccess.Service => "remote.workflow.service_management",
            RegisteredPaletteAccess.Container => "remote.workflow.service_management",
            _ => null
        };
        if (upstream != null && !Both(upstream)) return $"两端 daemon 需支持 {upstream}。";
        string[] capabilities = tool.Capabilities.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        if (tool.Name is "ssh_config_import" or "ssh_config_import_preview" or "ssh_config_export" or
            "ssh_sync_diff" or "ssh_sync_export" or "ssh_doctor")
        {
            if (!Both("remote.workflow.extended_settings")) return "两端 daemon 需支持登记服务扩展设置。";
        }
        if (capabilities.FirstOrDefault(capability => !Has(capability)) is { } missing)
            return $"所选服务未声明 {missing}。";
        bool authorized = tool.Access switch
        {
            RegisteredPaletteAccess.Management => Binding.CanReadStatus,
            RegisteredPaletteAccess.Connection => Binding.CanControl,
            RegisteredPaletteAccess.Advanced => Advanced,
            RegisteredPaletteAccess.NonFile => NonFile,
            RegisteredPaletteAccess.Settings => Settings && (Trusted || tool.Name.StartsWith("ssh_algo_", StringComparison.Ordinal)),
            RegisteredPaletteAccess.Service => Service,
            RegisteredPaletteAccess.Container => Service && Trusted,
            _ => true
        };
        return authorized ? null : "当前登记、服务令牌或连接方式不允许此操作。";
    }

    internal ExpectedExecRoute Route(string host)
    {
        var configuration = Hosts.SingleOrDefault(entry => entry.Name == host);
        var route = Routes.SingleOrDefault(entry => entry.Profiles.FirstOrDefault()?.Name == host);
        if (configuration == null || route?.Profiles.FirstOrDefault() is not { } first || first.ChangesConnection(configuration))
            throw new InvalidDataException($"登记服务没有可核对的 SSH 路由「{host}」。");
        return route;
    }

    internal bool SameBoundary(RegisteredPaletteScope other) => Binding.SameTarget(other.Binding) &&
        Binding.Management == other.Binding.Management && Advanced == other.Advanced && NonFile == other.NonFile &&
        Settings == other.Settings && Service == other.Service && Trusted == other.Trusted && Container == other.Container &&
        SameRelease(Binding.Local, other.Binding.Local) && SameRelease(Binding.Peer, other.Binding.Peer);

    private static bool SameRelease(MonitorHealth left, MonitorHealth right) =>
        left.Version == right.Version &&
        (left.Capabilities ?? []).ToHashSet(StringComparer.Ordinal).SetEquals(right.Capabilities ?? []);
}

internal sealed record RegisteredPaletteCall(HttpMethod Method, string Path, object? Body = null,
    bool Mutation = false, bool Approval = false)
{
    internal static RegisteredPaletteCall Get(string path) => new(HttpMethod.Get, path);
    internal static RegisteredPaletteCall Post(string path, object? body = null, bool mutation = false) =>
        new(HttpMethod.Post, path, body, mutation);
}

internal sealed partial class DaemonClient
{
    private sealed record RegisteredPaletteBindingReply([property: JsonRequired] MonitorHealth Health,
        [property: JsonRequired] HostEntry[] Hosts, ExpectedExecRoute[]? Routes, bool? Management,
        bool Advanced, bool NonFile, bool ServiceSettings, bool ServiceManagement, bool TrustedServiceManagement,
        bool ContainerTerminal, bool? Terminal, bool? TerminalBoundRoute);

    internal async Task<RegisteredPaletteScope> BindRegisteredPalette(string alias, CancellationToken ct,
        RegisteredConnectionBinding? expected = null)
    {
        if (!Endpoint.IsLoopback) throw new MonitorReadException(MonitorIssue.Refused);
        var local = await ReadLocalMonitorHealth(ct, expected?.Local).ConfigureAwait(false);
        if (local.InstanceId is not { } instance || instance == Guid.Empty ||
            local.Capabilities?.Contains(RegisteredConnectionBinding.Workflow) != true)
            throw new MonitorReadException(MonitorIssue.Unsupported);
        var registry = await ReadMonitorRegistry(ct).ConfigureAwait(false);
        if (!registry.Entries.Any(entry => entry.Alias == alias) ||
            expected != null && (expected.Alias != alias || expected.Registry.Revision != registry.Revision))
            throw new DaemonInstanceChangedException();
        var reply = await Manage<RegisteredPaletteBindingReply>(HttpMethod.Post, "remote-workflow/bind",
            new { alias, registry = registry.Revision }, ct, readOnly: true, workflowInstance: instance).ConfigureAwait(false);
        ValidateMonitorHealth(reply.Health);
        if (reply.Health.InstanceId is not { } peer || peer == Guid.Empty || peer == instance ||
            expected != null && (reply.Health.RestartedSince(expected.Peer) || reply.Health.Version != expected.Peer.Version ||
                local.Version != expected.Local.Version || reply.Management != expected.Management))
            throw new DaemonInstanceChangedException();
        if (reply.Hosts == null || reply.Hosts.Any(host => host is not { Name.Length: > 0, Host.Length: > 0 }) ||
            reply.Hosts.Select(host => host.Name).Distinct(StringComparer.Ordinal).Count() != reply.Hosts.Length ||
            (reply.Routes ?? []).Any(route => route is not { Profiles.Length: > 0, Proxies: not null }
                || route.Profiles.Any(profile => profile is not { Name.Length: > 0, Host.Length: > 0 })
                || route.Proxies.Any(proxy => proxy is not { Id.Length: > 0, Host.Length: > 0 })) ||
            (reply.Routes ?? []).Select(route => route.Profiles[0].Name).Distinct(StringComparer.Ordinal).Count() != (reply.Routes?.Length ?? 0))
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        await ReadLocalMonitorHealth(ct, local).ConfigureAwait(false);
        return new(new RegisteredConnectionBinding(alias, registry, local, reply.Health, reply.Management)
            { Terminal = reply.Terminal, TerminalBoundRoute = reply.TerminalBoundRoute }, reply.Hosts, reply.Routes ?? [],
            reply.Advanced, reply.NonFile, reply.ServiceSettings, reply.ServiceManagement,
            reply.TrustedServiceManagement, reply.ContainerTerminal);
    }

    internal async Task<JsonElement> RunRegisteredPalette(RegisteredPaletteScope scope, RegisteredPaletteCall call,
        CancellationToken ct, Action? sending = null)
    {
        var binding = scope.Binding;
        if (!Endpoint.IsLoopback || binding.Local.InstanceId is not { } local || binding.Peer.InstanceId is not { } peer ||
            local == peer || call.Path.Length == 0 || call.Path.StartsWith('/'))
            throw new DaemonInstanceChangedException();
        bool sent = false;
        try
        {
            return await Manage<JsonElement>(call.Method, binding.Prefix + call.Path, call.Body, ct,
                readOnly: !call.Mutation, transport: filesHttp, workflowInstance: local,
                approvalInstance: call.Approval ? peer : null, sending: () =>
                {
                    ct.ThrowIfCancellationRequested();
                    sending?.Invoke();
                    sent = true;
                }).ConfigureAwait(false);
        }
        catch (Exception error) when (sent && call.Mutation && (error is OperationCanceledException or JsonException or InvalidDataException ||
            error is DaemonApiException { Code: "remote_unavailable" or "remote_service_receipt_unknown" } ||
            call.Path == "sftp/write" && error is DaemonApiException { StatusCode: HttpStatusCode.BadRequest } fileError &&
            fileError.Code is not ("sftp_conflict" or "sftp_not_found" or "sftp_permission_denied" or "sftp_unsupported")))
        {
            throw new ManagementResultUnknownException(error);
        }
    }

    internal async Task<string> ExportRegisteredPaletteAudit(RegisteredPaletteScope scope, string query,
        CancellationToken ct, Action sending)
    {
        var binding = scope.Binding;
        if (!Endpoint.IsLoopback || binding.Local.InstanceId is not { } local || binding.Peer.InstanceId == local)
            throw new DaemonInstanceChangedException();
        await Verify(ct).ConfigureAwait(false);
        using var request = new HttpRequestMessage(HttpMethod.Get, binding.Prefix + "audit/export" + query);
        request.Headers.Add("x-agent2ssh-workflow-instance", local.ToString("D"));
        sending();
        using var response = await managementHttp.SendAsync(request, ct).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        return await response.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
    }
}
