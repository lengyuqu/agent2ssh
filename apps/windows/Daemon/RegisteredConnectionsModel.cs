using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

internal enum RegisteredConnectionAction { Connect, Disconnect, Reconnect }

internal enum RegisteredConnectionState { Unretained, Automatic, Unhealthy, Reconnecting, Retained, Unknown, Unavailable }

internal sealed record RegisteredConnectionBinding(string Alias, MonitorRegistry Registry, MonitorHealth Local,
    MonitorHealth Peer, bool? Management)
{
    internal const string Workflow = "remote.workflow";
    internal const string ManagementCapability = "remote.workflow.management";
    internal const string ControlCapability = "remote.workflow.connection_control";
    internal string Prefix => $"remote-workflow/{Uri.EscapeDataString(Alias)}/{Registry.Revision}/{Peer.InstanceId:D}/";
    internal string Label => $"登记服务「{Alias}」 · {Peer.ConfigDir}";
    internal bool? Terminal { get; init; }
    internal bool? TerminalBoundRoute { get; init; }
    internal bool CanReadStatus => Management == true && SupportsBoth(ManagementCapability);
    internal bool CanControl => CanReadStatus && SupportsBoth(ControlCapability);

    internal string? StatusNotice => !SupportsBoth(ManagementCapability) || Management == null
        ? "当前版本不支持读取登记服务连接状态，请更新两端 daemon。"
        : Management != true ? "当前登记或令牌缺少管理权限，无法读取连接状态。"
        : !CanControl ? "连接状态可读，保持连接管理需要两端 daemon 支持。"
        : null;

    private bool SupportsBoth(string capability) => Local.Capabilities?.Contains(capability) == true &&
        Peer.Capabilities?.Contains(capability) == true;

    internal bool SameTarget(RegisteredConnectionBinding other) =>
        Matches(other.Alias, other.Registry.Revision, other.Local.InstanceId, other.Peer.InstanceId) &&
        !other.Local.RestartedSince(Local) && !other.Peer.RestartedSince(Peer);

    internal bool Matches(string alias, string revision, Guid? localId, Guid? peerId) =>
        Alias == alias && Registry.Revision == revision && Local.InstanceId == localId && Peer.InstanceId == peerId;
}

internal sealed record RegisteredConnectionStatus(
    [property: JsonRequired] string Host,
    [property: JsonRequired] bool Connected,
    [property: JsonRequired] bool Healthy,
    [property: JsonRequired] bool Reconnecting,
    [property: JsonRequired] string State,
    ulong? ActiveChannels, AutoReuseStatus? AutoReuse, ConnectionAttempt? Attempt)
{
    internal RegisteredConnectionState Kind => (Reconnecting, Connected, Healthy, State, AutoReuse, Attempt?.Finished) switch
    {
        (true, _, _, _, _, _) => RegisteredConnectionState.Reconnecting,
        (_, true, true, _, _, _) => RegisteredConnectionState.Retained,
        (_, true, _, _, _, _) or (_, _, _, "recovery_failed", _, _) => RegisteredConnectionState.Unhealthy,
        (_, _, _, _, not null, _) => RegisteredConnectionState.Automatic,
        (_, _, _, "not_connected" or "disconnected" or "failed", _, not false) => RegisteredConnectionState.Unretained,
        _ => RegisteredConnectionState.Unknown
    };
}

internal sealed record RegisteredConnectionRow(HostEntry Host, ExpectedExecRoute? Route,
    RegisteredConnectionStatus? Connection, bool StatusUnavailable)
{
    internal RegisteredConnectionState State => StatusUnavailable ? RegisteredConnectionState.Unavailable :
        Connection?.Kind ?? RegisteredConnectionState.Unknown;

    internal string Title => State switch
    {
        RegisteredConnectionState.Unretained => "未保持",
        RegisteredConnectionState.Automatic => Connection?.AutoReuse?.State switch
        {
            "connecting" => "自动复用 · 正在连接",
            "active" => "自动复用 · 使用中",
            "idle" => "自动复用 · 空闲",
            _ => "自动复用"
        },
        RegisteredConnectionState.Unhealthy => "保持连接异常",
        RegisteredConnectionState.Reconnecting => "保持连接 · 正在重连",
        RegisteredConnectionState.Retained => "已保持 · 健康",
        RegisteredConnectionState.Unavailable => "状态不可用",
        _ => "状态未知"
    };

    internal string Detail
    {
        get
        {
            var channels = Connection?.AutoReuse?.ActiveChannels ?? Connection?.ActiveChannels;
            return $"{Host.Name} · {Host.Address} · {Title}" +
                (channels is { } count ? $" · 活动通道 {count}" : "") +
                (Route == null ? " · 未取得已核对的 SSH 路由" : "");
        }
    }

    internal bool Allows(RegisteredConnectionAction action) => Route != null && (action, State) switch
    {
        (RegisteredConnectionAction.Connect, RegisteredConnectionState.Unretained or RegisteredConnectionState.Automatic) => true,
        (RegisteredConnectionAction.Disconnect or RegisteredConnectionAction.Reconnect,
            RegisteredConnectionState.Retained or RegisteredConnectionState.Unhealthy) => true,
        _ => false
    };

    public override string ToString() => $"{Host.Name}　{Host.Address}　{Title}";
}

internal sealed record RegisteredConnectionSnapshot(RegisteredConnectionBinding Binding,
    RegisteredConnectionRow[] Rows, string? Notice)
{
    internal HostGroup[]? Groups { get; init; }
    internal string? GroupNotice { get; init; }
    internal RegisteredConnectionRow? Find(string? alias) => Rows.FirstOrDefault(row => row.Host.Name == alias);

    internal IEnumerable<RegisteredConnectionRow> Filter(string query, bool byState)
    {
        var rows = Rows.Where(row => row.Host.Matches(query));
        return byState ? rows.OrderBy(row => row.State).ThenBy(row => row.Host.Name, StringComparer.OrdinalIgnoreCase)
            : rows.OrderBy(row => row.Host.Name, StringComparer.OrdinalIgnoreCase);
    }

    internal static RegisteredConnectionSnapshot Create(RegisteredConnectionBinding binding, HostEntry[] hosts,
        ExpectedExecRoute[]? routes, RegisteredConnectionStatus[]? statuses, string? notice = null, bool statusUnavailable = false)
    {
        var routeByHost = (routes ?? []).Where(ValidRoute).ToLookup(row => row.Profiles[0].Name, StringComparer.Ordinal);
        var statusByHost = (statuses ?? []).Where(row => row is { Host.Length: > 0 })
            .ToLookup(row => row.Host, StringComparer.Ordinal);
        var rows = hosts.Select(host =>
        {
            var route = Unique(routeByHost[host.Name]);
            return new RegisteredConnectionRow(host,
                route != null && !host.ChangesConnection(route.Profiles[0]) ? route : null,
                Unique(statusByHost[host.Name]), !binding.CanReadStatus || statusUnavailable);
        }).ToArray();
        return new(binding, rows, notice ?? binding.StatusNotice);
    }

    private static T? Unique<T>(IEnumerable<T> items) where T : class
    {
        using var values = items.GetEnumerator();
        if (!values.MoveNext()) return null;
        var first = values.Current;
        return values.MoveNext() ? null : first;
    }

    internal static bool ValidRoute(ExpectedExecRoute? route) =>
        route is { Profiles.Length: >= 1 and <= 5, Proxies: not null } &&
        route.Profiles.All(host => host is { Name.Length: > 0, Host.Length: > 0 }) &&
        route.Proxies.All(proxy => proxy is { Id.Length: > 0, Host.Length: > 0, Protocol.Length: > 0 });
}

internal sealed record RegisteredConnectionOperation(RegisteredConnectionBinding Binding, ExpectedExecRoute Route,
    RegisteredConnectionAction Action)
{
    internal HostEntry Host => Route.Profiles[0];
    internal string Caption => Action switch
    {
        RegisteredConnectionAction.Connect => "保持连接",
        RegisteredConnectionAction.Disconnect => "断开保持连接",
        _ => "重连保持连接"
    };

    internal string Target => $"{Binding.Label}\n主机：{Host.Name} · {Host.Address}\n操作：{Caption}";
    internal string Confirmation => Target + (Action switch
    {
        RegisteredConnectionAction.Connect => "\n\n保持 SSH 连接供后续操作复用。",
        RegisteredConnectionAction.Disconnect => "\n\n将关闭保持连接，使用该连接的活动通道可能中断。",
        _ => "\n\n将用新连接替换当前保持连接，使用该连接的活动通道可能中断。"
    });

    internal RegisteredConnectionRow? Observe(RegisteredConnectionSnapshot current)
    {
        if (!Binding.SameTarget(current.Binding) || current.Find(Host.Name) is not { Route: { } route } row ||
            !SameRoute(Route, route)) return null;
        return row;
    }

    internal bool CanSubmit(RegisteredConnectionSnapshot current) =>
        current.Binding.CanControl && Observe(current)?.Allows(Action) == true;

    internal static bool SameRoute(ExpectedExecRoute left, ExpectedExecRoute right) =>
        left.Profiles.Length == right.Profiles.Length &&
        left.Profiles.Zip(right.Profiles).All(pair => !pair.First.ChangesConnection(pair.Second)) &&
        left.Proxies.SequenceEqual(right.Proxies);

    internal static bool IsUnknown(Exception error, bool sent) => sent && error switch
    {
        DaemonApiException { Code: "remote_connection_result_unknown" } => true,
        // Before forwarding the action, the broker reads access and health from the peer.
        DaemonApiException { Code: "remote_unavailable" } => false,
        DaemonApiException { StatusCode: { } status } => (int)status >= 500,
        _ => true
    };
}
