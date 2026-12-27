using System;
using System.Linq;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record RegisteredKeyBinding(string Alias, string Revision, MonitorHealth Local, MonitorHealth Peer)
{
    internal const string Capability = "remote.workflow.private_management";

    internal string Prefix => $"remote-workflow/{Uri.EscapeDataString(Alias)}/{Revision}/{Peer.InstanceId:D}/";

    internal bool SameTarget(RegisteredKeyBinding current) =>
        Alias == current.Alias && Revision == current.Revision &&
        !current.Local.RestartedSince(Local) && !current.Peer.RestartedSince(Peer);
}

internal sealed record RegisteredKeyInventory(RegisteredKeyBinding Binding, HostEntry[] Hosts, ManagedKey[] Keys);

internal sealed partial class DaemonClient
{
    private sealed record RegisteredKeyBindReply([property: JsonRequired] MonitorHealth Health,
        [property: JsonRequired] HostEntry[] Hosts, bool? Management, bool? PrivateManagement);

    internal async Task<RegisteredKeyInventory> ReadRegisteredKeyInventory(string alias,
        RegisteredKeyBinding? expected, CancellationToken ct)
    {
        var (target, _) = await BindRegisteredKeys(alias, expected, ct).ConfigureAwait(false);
        using var read = CancellationTokenSource.CreateLinkedTokenSource(ct);
        read.CancelAfter(TimeSpan.FromSeconds(65));
        var keys = await Manage<ManagedKey[]>(HttpMethod.Get, target.Prefix + "keys", null, read.Token,
            readOnly: true, transport: filesHttp, workflowInstance: target.Local.InstanceId).ConfigureAwait(false);
        if (keys.Any(key => key == null || string.IsNullOrWhiteSpace(key.Name) ||
                string.IsNullOrWhiteSpace(key.PrivatePath) || string.IsNullOrWhiteSpace(key.KeyType)) ||
            keys.Select(key => key.Name).Distinct(StringComparer.Ordinal).Count() != keys.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);

        // Recheck the registration and permission after reading the keys. Use the broker's
        // latest visible host list to reconcile each reference before exposing it in the UI.
        var (confirmed, hosts) = await BindRegisteredKeys(alias, target, ct).ConfigureAwait(false);
        return new(confirmed, hosts, keys.OrderBy(key => key.Name, StringComparer.Ordinal).ToArray());
    }

    private async Task<(RegisteredKeyBinding Binding, HostEntry[] Hosts)> BindRegisteredKeys(string alias,
        RegisteredKeyBinding? expected, CancellationToken ct)
    {
        if (!Endpoint.IsLoopback) throw new MonitorReadException(MonitorIssue.Refused);
        var local = await ReadLocalMonitorHealth(ct, expected?.Local).ConfigureAwait(false);
        if (local.InstanceId is not { } localId || localId == Guid.Empty ||
            local.Capabilities?.Contains(RegisteredKeyBinding.Capability) != true)
            throw new MonitorReadException(MonitorIssue.Unsupported);

        string revision;
        if (expected == null)
        {
            var registry = await ReadMonitorRegistry(ct).ConfigureAwait(false);
            if (!registry.Entries.Any(entry => entry.Alias == alias))
                throw new MonitorReadException(MonitorIssue.Changed);
            revision = registry.Revision;
        }
        else
        {
            if (expected.Alias != alias) throw new MonitorReadException(MonitorIssue.Changed);
            revision = expected.Revision;
        }

        using var bind = CancellationTokenSource.CreateLinkedTokenSource(ct);
        bind.CancelAfter(TimeSpan.FromSeconds(25));
        var reply = await Manage<RegisteredKeyBindReply>(HttpMethod.Post, "remote-workflow/bind",
            new { alias, registry = revision }, bind.Token, readOnly: true, workflowInstance: localId)
            .ConfigureAwait(false);
        ValidateMonitorHealth(reply.Health);
        if (reply.Health.InstanceId is not { } peerId || peerId == Guid.Empty || peerId == localId)
            throw new DaemonInstanceChangedException();
        var target = new RegisteredKeyBinding(alias, revision, local, reply.Health);
        if (expected != null && !expected.SameTarget(target))
            throw new DaemonInstanceChangedException();

        if (reply.Management == null || reply.PrivateManagement == null ||
            reply.Health.Capabilities?.Contains(RegisteredKeyBinding.Capability) != true ||
            reply.Health.Capabilities?.Contains("keys.manage") != true)
            throw new MonitorReadException(MonitorIssue.Unsupported);
        if (reply.Management != true || reply.PrivateManagement != true)
            throw new MonitorReadException(MonitorIssue.Refused);
        if (reply.Hosts == null || reply.Hosts.Any(host => host == null ||
                string.IsNullOrWhiteSpace(host.Name) || string.IsNullOrWhiteSpace(host.Host)))
            throw new MonitorReadException(MonitorIssue.InvalidResponse);

        await ReadLocalMonitorHealth(ct, local).ConfigureAwait(false);
        return (target, reply.Hosts);
    }
}
