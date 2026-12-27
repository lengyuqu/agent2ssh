using System;
using System.IO;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    private sealed record RemoteContainerBindReply(MonitorHealth Health, bool ServiceManagement, bool Advanced);

    internal async Task<RemoteContainerService> BindContainerService(string alias, string revision, CancellationToken ct,
        RemoteContainerService? expected = null)
    {
        var local = await ReadLocalMonitorHealth(ct, expected?.Local).ConfigureAwait(false);
        if (local.InstanceId is not { } localId || localId == Guid.Empty ||
            !RemoteContainerService.Supports(local, RemoteContainerService.Workflow) ||
            !RemoteContainerService.Supports(local, RemoteContainerService.DiscoveryWorkflow))
            throw new MonitorReadException(MonitorIssue.Unsupported);

        var reply = await Manage<RemoteContainerBindReply>(HttpMethod.Post, "remote-workflow/bind",
            new { alias, registry = revision }, ct, readOnly: true, workflowInstance: localId).ConfigureAwait(false);
        var remote = reply.Health;
        ValidateMonitorHealth(remote);
        if (remote.InstanceId is not { } remoteId || remoteId == Guid.Empty || remoteId == localId)
            throw new MonitorReadException(MonitorIssue.Changed);
        bool discoverySupported = RemoteContainerService.Supports(remote, RemoteContainerService.DiscoveryWorkflow) &&
            RemoteContainerService.Supports(remote, RemoteContainerService.Discovery);
        if (!discoverySupported) throw new MonitorReadException(MonitorIssue.Unsupported);
        bool execute = reply.Advanced &&
            RemoteContainerService.Supports(local, RemoteContainerService.ExecutionWorkflow) &&
            RemoteContainerService.Supports(remote, RemoteContainerService.ExecutionWorkflow) &&
            RemoteContainerService.Supports(remote, RemoteContainerService.Capture);
        var current = new RemoteContainerService(alias, revision, local, remote, reply.ServiceManagement, execute);
        if (expected != null && !expected.Matches(current)) throw new MonitorReadException(MonitorIssue.Changed);
        if (!current.CanDiscover) throw new MonitorReadException(MonitorIssue.Refused);
        return current;
    }

    internal Task<ContainerRuntimesResponse> RemoteContainerRuntimes(RemoteContainerService service, CancellationToken ct) =>
        Manage<ContainerRuntimesResponse>(HttpMethod.Get, service.Prefix + "containers/runtimes", null, ct,
            readOnly: true, workflowInstance: service.Local.InstanceId);

    internal Task<ContainersResponse> RemoteContainers(RemoteContainerService service, bool includeStopped, string? runtime,
        CancellationToken ct) =>
        Manage<ContainersResponse>(HttpMethod.Get, service.Prefix + RemoteContainerService.ContainersPath(includeStopped, runtime),
            null, ct, readOnly: true, workflowInstance: service.Local.InstanceId);

    internal Task<RiskCheck> CheckRemoteContainerRisk(RemoteContainerService service, string command, string host,
        CancellationToken ct) =>
        Manage<RiskCheck>(HttpMethod.Post, service.Prefix + "risk/check", new { command, host }, ct,
            readOnly: true, workflowInstance: service.Local.InstanceId);

    internal async Task<ExecResult> ExecRemoteContainer(RemoteContainerService service, ExecRequest request,
        CancellationToken ct, Action sending)
    {
        if (!service.CanExecute || request.ContainerTarget is not { } target ||
            target.Host != request.Host || request.Stdin != null || request.Force != false)
            throw new InvalidOperationException("已登记服务的容器执行请求缺少绑定的目标。");

        // The forwarded POST can wait for the selected service's approval and must be
        // dispatched once. The workflow header binds the local daemon too.
        bool sent = false;
        ExecResult result;
        try
        {
            result = await Manage<ExecResult>(HttpMethod.Post, service.Prefix + "local-exec", request, ct,
                transport: filesHttp, workflowInstance: service.Local.InstanceId, sending: () =>
                {
                    sending();
                    sent = true;
                }).ConfigureAwait(false);
        }
        catch (Exception error) when (sent && (error is ObjectDisposedException ||
            error is IOException and not ManagementResultUnknownException))
        {
            throw new ManagementResultUnknownException(error);
        }
        if (!RemoteContainerService.ValidReceipt(request, result))
            throw new ManagementResultUnknownException(new InvalidDataException("执行回执与提交不匹配"));
        return result;
    }
}
