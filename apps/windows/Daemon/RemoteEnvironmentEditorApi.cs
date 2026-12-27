using System;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    private sealed record EnvironmentBindReply(MonitorHealth Health, bool ServiceManagement, bool TrustedServiceManagement);

    internal async Task<RemoteEnvironmentBinding> BindEnvironmentService(string alias, CancellationToken ct)
    {
        if (!Endpoint.IsLoopback)
            throw new LocalEnvironmentEditException("remote_local_required", "请先连接本机 daemon。");
        var local = await ReadLocalMonitorHealth(ct).ConfigureAwait(false);
        if (local.InstanceId is not { } localInstance || localInstance == Guid.Empty ||
            local.Capabilities?.Contains("remote.workflow") != true)
            throw new LocalEnvironmentEditException("remote_local_unsupported", "请升级本机 daemon 后重新打开编辑器。");
        var registry = await ReadMonitorRegistry(ct).ConfigureAwait(false);
        if (!registry.Entries.Any(entry => entry.Alias == alias))
            throw new LocalEnvironmentEditException("remote_registry_changed", "登记服务已更改。请刷新来源并重新选择。");
        var reply = await Manage<EnvironmentBindReply>(HttpMethod.Post, "remote-workflow/bind",
            new { alias, registry = registry.Revision }, ct, readOnly: true, workflowInstance: localInstance).ConfigureAwait(false);
        ValidateMonitorHealth(reply.Health);
        if (reply.Health.InstanceId is not { } instance || instance == Guid.Empty || instance == localInstance)
            throw new DaemonInstanceChangedException();
        if (reply.Health.Capabilities?.Contains(RemoteEnvironmentBinding.Capability) != true)
            throw new LocalEnvironmentEditException("remote_service_management_unsupported", "请升级登记服务的 daemon。");
        if (!reply.ServiceManagement)
            throw new LocalEnvironmentEditException("remote_workflow_scoped", "请为登记服务配置无限制的管理员令牌。");
        await ReadLocalMonitorHealth(ct, local).ConfigureAwait(false);
        return new(local, reply.Health, alias, registry.Revision, reply.TrustedServiceManagement);
    }

    internal Task<RemoteEnvironmentSnapshot> ReadRemoteEnvironments(RemoteEnvironmentBinding target, CancellationToken ct) =>
        SendEnvironmentEdit(HttpMethod.Get, target, "local-environments/editor", null, ct);

    internal Task<RemoteEnvironmentSnapshot> PreviewRemoteEnvironment(RemoteEnvironmentBinding target,
        RemoteEnvironmentEdit edit, CancellationToken ct) =>
        SendEnvironmentEdit(HttpMethod.Post, target, "local-environments/editor/preview", edit, ct);

    internal Task<RemoteEnvironmentSnapshot> WriteRemoteEnvironment(RemoteEnvironmentBinding target,
        RemoteEnvironmentEdit edit, CancellationToken ct, Action sending) =>
        SendEnvironmentEdit(HttpMethod.Put, target, "local-environments/editor", edit, ct, sending);

    private async Task<RemoteEnvironmentSnapshot> SendEnvironmentEdit(HttpMethod method, RemoteEnvironmentBinding target,
        string path, RemoteEnvironmentEdit? edit, CancellationToken ct, Action? sending = null)
    {
        if (edit != null && !target.Trusted)
            throw new LocalEnvironmentEditException("remote_service_transport_required", "请登记 HTTPS 或回环地址，或在服务设备上编辑。");

        // Use a body object so the shared client submits the write once. The service
        // applies its own revision check inside the file lock.
        var body = edit == null ? null : JsonSerializer.SerializeToNode(edit, LocalEnvironmentEditorApi.EditorJson);
        var result = await Manage<RemoteEnvironmentSnapshot>(method, target.Prefix + path, body, ct,
            readOnly: method != HttpMethod.Put, transport: filesHttp, workflowInstance: target.Local.InstanceId,
            sending: sending).ConfigureAwait(false);
        return result.Verify();
    }
}
