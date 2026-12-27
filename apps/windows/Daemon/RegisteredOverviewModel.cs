using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record RegisteredOverviewReview(MonitorRead<Approval[]> Approvals, MonitorRead<GateStatus> Gate,
    MonitorRead<OverviewAuditSample> Audit, DateTimeOffset AuditReadAt);

internal sealed record RegisteredOverviewCard(string Action, string Title, string Value, string Detail, string Link,
    bool Enabled, string Scope = "");

internal static class RegisteredOverviewModel
{
    private static readonly (string Action, string Title, string Link)[] Definitions =
    [
        ("hosts", "主机与连接", "查看主机"),
        ("approvals", "待审批事项", "查看审批"),
        ("anomalies", "异常与失败", "查看异常审计"),
        ("audit", "最近执行与审计", "查看审计"),
        ("credentials", "凭据状态", "查看凭据"),
        ("tunnels", "转发隧道", "查看隧道"),
        ("topology", "服务运行状态", "打开拓扑")
    ];

    private static RegisteredOverviewCard Card(string action, string value, string detail, bool enabled, string scope = "")
    {
        var definition = Definitions.Single(item => item.Action == action);
        return new(action, definition.Title, value, detail, definition.Link, enabled, scope);
    }

    internal static RegisteredOverviewCard[] Build(RegisteredActivitySnapshot? snapshot,
        MonitorRead<RegisteredCredentialSummary>? credential, string state, string stream)
    {
        if (snapshot == null)
            return Definitions.Select(item => Card(item.Action, "未知", state, false)).ToArray();

        var review = snapshot.Overview;
        var audit = review?.Audit.Value;
        var auditScope = audit?.Scope ?? "过去 24 小时";
        var rows = snapshot.Connections.Rows;
        var connectionsKnown = snapshot.ConnectionRead.Value != null;
        int held = rows.Count(row => row.State == RegisteredConnectionState.Retained);
        int reconnecting = rows.Count(row => row.State == RegisteredConnectionState.Reconnecting);
        int automatic = rows.Count(row => row.State == RegisteredConnectionState.Automatic);
        int uncertain = rows.Count(row => row.State == RegisteredConnectionState.Unknown);
        var rules = snapshot.ForwardRead.Value;
        var stats = snapshot.ForwardStatsRead.Value?.ToLookup(row => row.Id);
        var relevant = rules == null ? null : snapshot.Rules;
        var runtime = relevant?.DistinctBy(rule => rule.Id)
            .Select(rule => stats?[rule.Id].SingleOrDefaultIfUnique()).ToArray();
        int listening = runtime?.Count(row => row is { Listening: true, State: "active" }) ?? 0;
        int badTunnels = runtime?.Count(row => row?.State is "error" or "stopping_error" or "failed") ?? 0;
        int withoutStatus = runtime?.Count(row => row == null || row.State is not
            ("error" or "stopping_error" or "failed" or "starting" or "stopped" or "active")) ?? 0;
        var gate = review?.Gate.Value;
        var anomalies = new List<string>();
        var missing = new List<string>();
        int count = 0;
        if (connectionsKnown)
        {
            int bad = rows.Count(row => row.State is RegisteredConnectionState.Unhealthy or RegisteredConnectionState.Reconnecting ||
                row.Connection?.State is "failed" or "unhealthy" or "degraded" or "recovery_failed");
            anomalies.Add($"连接异常 {bad} 台");
            count += bad;
            if (uncertain > 0) missing.Add($"连接状态 {uncertain} 台");
        }
        else missing.Add("连接状态");
        if (rules != null && (stats != null || relevant?.Length == 0))
        {
            anomalies.Add($"隧道失败 {badTunnels} 条");
            count += badTunnels;
            if (withoutStatus > 0) missing.Add($"隧道状态 {withoutStatus} 条");
        }
        else missing.Add("隧道状态");
        if (audit == null) missing.Add("审计");
        else
        {
            anomalies.Add($"执行失败 {audit.Failed} 条");
            count += audit.Failed;
        }
        if (gate == null) missing.Add("执行开关");
        if (gate?.Paused == true)
        {
            anomalies.Add("执行开关已暂停");
            count++;
        }
        if (missing.Count > 0) anomalies.Add($"未确认 {string.Join('、', missing)}");
        string anomalyValue = count > 0 ? $"已确认 {count} 项" :
            missing.Count == 0 ? "未发现异常" : "状态未完全确认";

        string ConnectionDetail() => connectionsKnown
            ? $"保持连接 {held} 台 · 重连中 {reconnecting} 台 · 自动复用 {automatic} 台" +
                (uncertain == 0 ? "" : $" · 状态未知 {uncertain} 台")
            : $"保持连接状态不可读 · {snapshot.ConnectionRead.Issue?.Message()}";
        string TunnelDetail() => relevant is { Length: 0 } ? "可见 SSH 主机暂无配置隧道。" :
            stats == null ? $"运行状态未知 · {Unavailable(snapshot.ForwardStatsRead.Issue)}" :
            $"正在监听 {listening} 条 · 失败 {badTunnels} 条" + (withoutStatus == 0 ? "" : $" · 状态未知 {withoutStatus} 条");
        return
        [
            Card("hosts", $"{rows.Length} 台可见 SSH 主机", ConnectionDetail(), true),
            review?.Approvals.Value is { } approvals
                ? Card("approvals", $"{approvals.Count(row => row.Status == "pending" && row.ExpiresAt > snapshot.ReadAt)} 条待审批",
                    $"已处理 {approvals.Count(row => row.Status != "pending")} 条（本次快照）" +
                    (gate?.Paused == true ? " · 执行已暂停" : gate == null ? " · 执行开关未知" : ""), true)
                : Card("approvals", "未知", Unavailable(review?.Approvals.Issue), false),
            Card("anomalies", anomalyValue, string.Join(" · ", anomalies), audit != null, auditScope),
            audit == null
                ? Card("audit", "未知", Unavailable(review?.Audit.Issue), false, auditScope)
                : Card("audit", $"{audit.Count} 条记录",
                    $"执行成功 {audit.Succeeded} · 失败 {audit.Failed} · 其他结果 {audit.OtherExecutions}", true, auditScope),
            credential?.Value is { } current
                ? Card("credentials", current.Label, current.RecoveryGuide ?? "登记服务凭据已就绪。", true)
                : Card("credentials", "未知", Unavailable(credential?.Issue), false),
            relevant == null
                ? Card("tunnels", "未知", Unavailable(snapshot.ForwardRead.Issue), false)
                : Card("tunnels", $"{relevant.Length} 条可见主机隧道", TunnelDetail(), true),
            Card("topology", $"运行中 · {snapshot.Binding.Target.Peer.Version}",
                $"PID {snapshot.Binding.Target.Peer.Pid} · {stream}", true)
        ];
    }

    private static string Unavailable(MonitorIssue? issue) => issue?.Message() ?? "正在读取登记服务状态…";

    private static T? SingleOrDefaultIfUnique<T>(this IEnumerable<T> source) where T : class =>
        source.Take(2).ToArray() is [var only] ? only : null;
}

/// <summary>Destination-specific identity captured at click time. Monitoring counters
/// may change while a destination opens, but its selected configuration cannot.</summary>
internal sealed record RegisteredOverviewNavigation(RegisteredActivitySnapshot Snapshot, string Action,
    TopologyId? Node, TopologyNavigationBinding? Related, ForwardRule? Tunnel)
{
    internal static RegisteredOverviewNavigation? Capture(RegisteredActivitySnapshot snapshot, string action,
        TopologyId? node, bool credentialsAvailable = false)
    {
        var binding = snapshot.Binding.Target;
        if (binding.Local.InstanceId is not { } local || local == Guid.Empty ||
            binding.Peer.InstanceId is not { } peer || peer == Guid.Empty || peer == local) return null;
        bool allowed = action switch
        {
            "locate" or "terminal" or "focus" or "execute" when node is { Kind: TopologyKind.Host } host =>
                snapshot.Connections.Find(host.Key)?.Route != null &&
                (action is not ("terminal" or "focus") || RegisteredTerminalTarget.Refusal(binding) == null) &&
                (action != "execute" || CanPrefill(binding)),
            "proxy" when node is { Kind: TopologyKind.Proxy } => snapshot.ProxyRead.Value != null,
            "tunnels" when node is null or { Kind: TopologyKind.Endpoint or TopologyKind.Tunnel } => snapshot.ForwardRead.Value != null,
            "hosts" when node == null => true,
            "approvals" when node == null => snapshot.Overview?.Approvals.Value != null,
            "anomalies" or "audit" when node == null => snapshot.Overview?.Audit.Value != null,
            "credentials" when node == null => credentialsAvailable,
            _ => false
        };
        if (!allowed) return null;
        var related = node is { Kind: TopologyKind.Proxy or TopologyKind.Endpoint } target
            ? TopologyNavigationBinding.Capture(peer, target, snapshot.ProxyRead.Value ?? [], snapshot.ForwardRead.Value ?? []) : null;
        if (node is { Kind: TopologyKind.Proxy or TopologyKind.Endpoint } && related == null) return null;
        var tunnel = node is { Kind: TopologyKind.Tunnel } tunnelId && Guid.TryParse(tunnelId.Key, out var id)
            ? FindRule(snapshot.ForwardRead.Value ?? [], id) : null;
        if (node is { Kind: TopologyKind.Tunnel } && tunnel == null) return null;
        return new(snapshot, action, node, related, tunnel);
    }

    internal bool Matches(RegisteredActivitySnapshot? latest, bool credentialsAvailable)
    {
        if (latest == null || !SameBinding(Snapshot.Binding, latest.Binding) ||
            Capture(latest, Action, Node, credentialsAvailable) == null) return false;
        if (Node is { Kind: TopologyKind.Host } host)
            return SameHost(Snapshot.Connections.Find(host.Key), latest.Connections.Find(host.Key));
        if (Related != null) return Related.Matches(latest.Binding.Target.Peer.InstanceId,
            latest.ProxyRead.Value ?? [], latest.ForwardRead.Value ?? []);
        return Action != "tunnels" || MatchesTunnels(latest.ForwardRead.Value!);
    }

    internal static bool SameHost(RegisteredConnectionRow? original, RegisteredConnectionRow? current) =>
        original is { Route: { } before } && current is { Route: { } after } &&
        !original.Host.ChangesConnection(current.Host) && RegisteredConnectionOperation.SameRoute(before, after);

    internal static bool CanPrefill(RegisteredConnectionBinding binding) =>
        binding.Local.Capabilities?.Contains("exec.bound_routes") == true &&
        binding.Peer.Capabilities?.Contains("exec.bound_routes") == true;

    internal bool MatchesTunnels(ForwardRule[] current) =>
        Related?.Endpoint is { } endpoint ? endpoint.Matches(Snapshot.Binding.Target.Peer.InstanceId, current) :
        Tunnel != null ? FindRule(current, Tunnel.Id) == Tunnel : SameRules(Snapshot.ForwardRead.Value!, current);

    private static ForwardRule? FindRule(ForwardRule[] rules, Guid id) =>
        rules.Where(rule => rule.Id == id).Take(2).ToArray() is [var unique] ? unique : null;

    private static bool SameRules(ForwardRule[] before, ForwardRule[] after) =>
        before.OrderBy(rule => rule.Id).SequenceEqual(after.OrderBy(rule => rule.Id));

    internal static bool SameRelease(MonitorHealth current, MonitorHealth previous) =>
        !current.RestartedSince(previous) && current.Version == previous.Version &&
        (current.Capabilities ?? []).ToHashSet(StringComparer.Ordinal).SetEquals(previous.Capabilities ?? []);

    private static bool SameBinding(RegisteredActivityBinding before, RegisteredActivityBinding after) =>
        before.Target.SameTarget(after.Target) && before.NonFile == after.NonFile &&
        before.Target.Management == after.Target.Management && before.Target.Terminal == after.Target.Terminal &&
        before.Target.TerminalBoundRoute == after.Target.TerminalBoundRoute &&
        SameRelease(after.Target.Local, before.Target.Local) && SameRelease(after.Target.Peer, before.Target.Peer);
}
