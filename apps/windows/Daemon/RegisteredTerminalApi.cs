using System;
using System.IO;
using System.Linq;
using System.Net.WebSockets;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record RegisteredTerminalTarget(RegisteredConnectionBinding Binding, HostEntry Host, ExpectedExecRoute Route)
{
    private const string BoundRoute = "terminal.bound_route";
    internal const string Changed = "登记服务、主机或 SSH 路由已变化，请刷新后重新选择。";
    internal const string Unavailable = "两端 daemon 需支持按已核对路由打开登记服务终端。";

    internal static string? Refusal(RegisteredConnectionBinding binding) =>
        binding.Local.Capabilities?.Contains(RegisteredConnectionBinding.Workflow) != true ||
        binding.Peer.Capabilities?.Contains(RegisteredConnectionBinding.Workflow) != true ||
        binding.Local.Capabilities?.Contains(BoundRoute) != true ||
        binding.Peer.Capabilities?.Contains(BoundRoute) != true ||
        binding.TerminalBoundRoute != true || binding.Terminal == null ? Unavailable :
        binding.Terminal != true ? "当前登记或服务令牌不允许打开交互终端。" : null;

    internal bool IsBound => Binding.Local.InstanceId is { } local && local != Guid.Empty &&
        Binding.Peer.InstanceId is { } peer && peer != Guid.Empty && local != peer &&
        Host.Name is { Length: > 0 } name && name != "local" && !name.StartsWith("local:", StringComparison.Ordinal) &&
        RegisteredConnectionSnapshot.ValidRoute(Route) && !Host.ChangesConnection(Route.Profiles[0]);

    // A live pane and a directory can hold snapshots sampled in either order.
    // Chronological health checks belong to the fresh read in VerifyRegisteredTerminal.
    internal bool Matches(RegisteredTerminalTarget other) =>
        IsBound && other.IsBound && Binding.Alias == other.Binding.Alias &&
        Binding.Registry.Revision == other.Binding.Registry.Revision &&
        Binding.Local.SameProcess(other.Binding.Local) && Binding.Peer.SameProcess(other.Binding.Peer) &&
        !Host.ChangesConnection(other.Host) && RegisteredConnectionOperation.SameRoute(Route, other.Route);
}

internal sealed partial class DaemonClient
{
    internal async Task VerifyRegisteredTerminal(RegisteredTerminalTarget target, CancellationToken ct)
    {
        if (!target.IsBound) throw new InvalidDataException(RegisteredTerminalTarget.Changed);
        var snapshot = await ReadRegisteredTerminalWorkspace(target.Binding, ct).ConfigureAwait(false);
        if (snapshot.Find(target.Host.Name) is not { Route: { } route } row ||
            !target.Matches(new(snapshot.Binding, row.Host, route)))
            throw new InvalidDataException(RegisteredTerminalTarget.Changed);
    }

    internal async Task<RegisteredConnectionSnapshot> ReadRegisteredTerminalWorkspace(RegisteredConnectionBinding binding,
        CancellationToken ct)
    {
        var snapshot = await ReadRegisteredConnections(binding.Alias, ct, binding.Registry.Revision,
            binding.Local.InstanceId, binding.Peer.InstanceId, includeStatus: false).ConfigureAwait(false);
        if (!binding.SameTarget(snapshot.Binding)) throw new DaemonInstanceChangedException();
        if (RegisteredTerminalTarget.Refusal(snapshot.Binding) is { } refusal)
            throw new InvalidDataException(refusal);
        return snapshot;
    }

    internal async Task ConnectRegisteredTerminal(ClientWebSocket socket, RegisteredTerminalTarget target, CancellationToken ct)
    {
        if (!Endpoint.IsLoopback || !target.IsBound)
            throw new InvalidDataException(RegisteredTerminalTarget.Changed);
        var binding = target.Binding;
        if (RegisteredTerminalTarget.Refusal(binding) is { } refusal)
            throw new InvalidDataException(refusal);

        var local = await BoundTerminalInstance(ct, binding.Local.InstanceId).ConfigureAwait(false);
        socket.Options.CollectHttpResponseDetails = true;
        socket.Options.Proxy = null;
        socket.Options.SetRequestHeader("Authorization", http.DefaultRequestHeaders.Authorization!.ToString());
        socket.Options.SetRequestHeader("x-agent2ssh-workflow-instance", local.ToString("D"));
        socket.Options.SetRequestHeader("x-agent2ssh-terminal-route", BoundTerminalRouteHeader(target.Route));
        var uri = new UriBuilder(Endpoint)
        {
            Scheme = "ws",
            Path = binding.Prefix + "terminal",
            Query = "host=" + Uri.EscapeDataString(target.Host.Name)
        };
        await socket.ConnectAsync(uri.Uri, ct).ConfigureAwait(false);
    }
}
