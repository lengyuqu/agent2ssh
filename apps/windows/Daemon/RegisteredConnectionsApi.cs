using System;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    private sealed record RegisteredConnectionsBindReply([property: JsonRequired] MonitorHealth Health,
        [property: JsonRequired] HostEntry[] Hosts, ExpectedExecRoute[]? Routes, bool? Management);
    private sealed record RegisteredConnectionReceipt([property: JsonRequired] bool Ok);

    internal async Task<RegisteredConnectionSnapshot> ReadRegisteredConnections(string alias, CancellationToken ct,
        string? expectedRevision = null, Guid? expectedLocal = null, Guid? expectedPeer = null)
    {
        if (!Endpoint.IsLoopback) throw new MonitorReadException(MonitorIssue.Refused);
        var local = await ReadLocalMonitorHealth(ct).ConfigureAwait(false);
        if (local.InstanceId is not { } instance || instance == Guid.Empty ||
            local.Capabilities?.Contains(RegisteredConnectionBinding.Workflow) != true)
            throw new MonitorReadException(MonitorIssue.Unsupported);
        if (expectedLocal != null && instance != expectedLocal)
            throw new DaemonInstanceChangedException();
        var registry = await ReadMonitorRegistry(ct).ConfigureAwait(false);
        if ((expectedRevision != null && registry.Revision != expectedRevision) ||
            !registry.Entries.Any(entry => entry.Alias == alias))
            throw new DaemonInstanceChangedException();
        var reply = await Manage<RegisteredConnectionsBindReply>(HttpMethod.Post, "remote-workflow/bind",
            new { alias, registry = registry.Revision }, ct, readOnly: true, workflowInstance: instance).ConfigureAwait(false);
        ValidateMonitorHealth(reply.Health);
        if (reply.Health.InstanceId is not { } peer || peer == Guid.Empty || peer == instance ||
            (expectedPeer != null && peer != expectedPeer))
            throw new DaemonInstanceChangedException();
        if (reply.Hosts == null || reply.Hosts.Any(host => host is not { Name.Length: > 0, Host.Length: > 0 }) ||
            reply.Hosts.Select(host => host.Name).Distinct(StringComparer.Ordinal).Count() != reply.Hosts.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);

        var binding = new RegisteredConnectionBinding(alias, registry, local, reply.Health, reply.Management);
        RegisteredConnectionStatus[]? statuses = null;
        MonitorIssue? statusIssue = null;
        if (binding.CanReadStatus)
        {
            var read = await CaptureMonitor(() => Manage<RegisteredConnectionStatus[]>(HttpMethod.Get,
                binding.Prefix + "connections", null, ct, readOnly: true, workflowInstance: instance), ct).ConfigureAwait(false);
            statuses = read.Value;
            statusIssue = read.Issue;
            if (statusIssue == MonitorIssue.Changed || (expectedPeer != null && statusIssue == MonitorIssue.Offline))
                throw new MonitorReadException(statusIssue.Value);
        }
        await ReadLocalMonitorHealth(ct, local).ConfigureAwait(false);
        var hosts = reply.Hosts.Where(host => host.Name != "local" &&
            !(host.Name.StartsWith("local:", StringComparison.Ordinal) && host.Name.Length > "local:".Length)).ToArray();
        return RegisteredConnectionSnapshot.Create(binding, hosts, reply.Routes, statuses,
            statusIssue?.Message(), statusIssue is MonitorIssue.Unsupported or MonitorIssue.Refused);
    }

    internal async Task ChangeRegisteredConnection(RegisteredConnectionOperation operation, CancellationToken ct, Action sending)
    {
        var target = operation.Binding;
        if (!target.CanControl) throw new MonitorReadException(MonitorIssue.Refused);
        var action = operation.Action.ToString().ToLowerInvariant();
        // Preserve the broker's pre-forward refusal / unknown distinction. Manage's
        // readOnly flag controls error translation here. This request is a single POST.
        var receipt = await Manage<RegisteredConnectionReceipt>(HttpMethod.Post,
            $"{target.Prefix}connections/{Segment(operation.Host.Name)}/{action}",
            new { expected_route = PublicConnectionRoute(operation.Route) }, ct, readOnly: true,
            transport: filesHttp, workflowInstance: target.Local.InstanceId, sending: sending).ConfigureAwait(false);
        if (!receipt.Ok) throw new InvalidDataException("登记服务未确认该连接操作。");
    }
}
