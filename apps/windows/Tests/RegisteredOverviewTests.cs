using System;
using System.Linq;

namespace Agent2SSHNative;

internal static class RegisteredOverviewTests
{
    internal static void Verify()
    {
        var capabilities = new[] { RegisteredConnectionBinding.Workflow, RegisteredConnectionBinding.ManagementCapability,
            RegisteredActivityBinding.NonFileCapability, "terminal.bound_route", "exec.bound_routes" };
        var local = new MonitorHealth(true, "0.6.0", 101, "broker", Guid.NewGuid(), 10, true, true, true, capabilities);
        var peer = local with { Pid = 202, ConfigDir = "peer", InstanceId = Guid.NewGuid() };
        var registry = new MonitorRegistry(new('1', 64), [new("office")]);
        var binding = new RegisteredActivityBinding(new("office", registry, local, peer, true)
        {
            Terminal = true,
            TerminalBoundRoute = true
        }, true);
        var proxy = new HostProxy("shared", "Peer Proxy", "socks5", "peer-proxy", 1080, null);
        var host = new HostEntry("same", "peer-host", Port: 2222, JumpHost: "jump");
        var jump = new HostEntry("jump", "peer-jump", ProxyId: proxy.Id);
        var route = new ExpectedExecRoute([host, jump], [proxy]);
        var rule = new ForwardRule(Guid.NewGuid(), host.Name, "local", 0, "destination", 80, "peer-visible", null, null);
        var hidden = rule with { Id = Guid.NewGuid(), Host = "unlisted", Name = "peer-hidden" };
        var endpoint = TopologyModel.EndpointId(rule);
        var hostId = new TopologyId(TopologyKind.Host, host.Name);
        var proxyId = new TopologyId(TopologyKind.Proxy, proxy.Id);
        var now = DateTimeOffset.UtcNow;

        RegisteredActivitySnapshot Snapshot(RegisteredActivityBinding service, HostEntry profile, ExpectedExecRoute ssh,
            HostProxy[]? proxies, ForwardRule[]? tunnels, bool readConnections = true)
        {
            return RegisteredActivitySnapshot.Create(service, new([profile], [ssh], service.Target.Management, service.NonFile),
                readConnections ? new([new(profile.Name, false, false, false, "not_connected", 0, null, null)], null)
                    : new(null, MonitorIssue.Refused), new(null, MonitorIssue.Unsupported),
                new(proxies, proxies == null ? MonitorIssue.Refused : null),
                new(tunnels, tunnels == null ? MonitorIssue.Refused : null), new(null, MonitorIssue.Unsupported)) with { ReadAt = now };
        }

        var original = Snapshot(binding, host, route, [proxy], [rule, hidden]);
        var overview = OverviewAuditWindow.EndingAt(now);
        var ready = original with
        {
            Overview = new(new([
                new(Guid.NewGuid(), host.Name, "fixture", "medium", now.AddSeconds(-2), 300, "pending", null),
                new(Guid.NewGuid(), host.Name, "expired", "medium", now.AddSeconds(-4), 1, "pending", null)
            ], null), new(new("paused", null, null, null), null),
                new(new(overview, 2, 1, 1, 0, false), null), now)
        };
        var cards = RegisteredOverviewModel.Build(ready, new(new(true, false), null), "", "事件流在线");
        RegisteredOverviewCard Card(string key) => cards.Single(card => card.Action == key);
        Check(Card("hosts").Value == "1 台可见 SSH 主机" && Card("hosts").Detail.Contains("保持连接 0"),
            "visible host total and verified empty retained state");
        Check(Card("approvals").Value == "1 条待审批" && Card("approvals").Detail.Contains("已暂停") &&
            Card("audit").Enabled && Card("audit").Value == "2 条记录" && Card("audit").Scope.Contains("24 小时"),
            "approval expiry and scoped audit sample");
        Check(Card("anomalies").Value == "已确认 2 项" && Card("anomalies").Detail.Contains("未确认 隧道状态") &&
            Card("tunnels").Value == "1 条可见主机隧道" && Card("tunnels").Detail.Contains("状态未知"),
            "visible tunnel counts never turn an unread runtime into stopped or failure counts");

        var restricted = Snapshot(binding with { NonFile = false }, host, route, null, null, readConnections: false);
        cards = RegisteredOverviewModel.Build(restricted, new(null, MonitorIssue.Refused), "", "不可用");
        Check(Card("approvals").Value == "未知" && !Card("approvals").Enabled && Card("tunnels").Value == "未知" &&
            !Card("credentials").Enabled && Card("hosts").Detail.Contains("不可读") &&
            Card("anomalies").Value == "状态未完全确认", "refused inputs remain unknown");
        cards = RegisteredOverviewModel.Build(null, null, "服务离线", "");
        Check(cards.All(card => card.Value == "未知" && !card.Enabled), "offline view drops prior cards and actions");

        var terminal = RegisteredOverviewNavigation.Capture(original, "terminal", hostId)!;
        var focus = RegisteredOverviewNavigation.Capture(original, "focus", hostId)!;
        var selectedProxy = RegisteredOverviewNavigation.Capture(original, "proxy", proxyId)!;
        var tunnels = RegisteredOverviewNavigation.Capture(original, "tunnels", endpoint)!;
        var tunnelRule = RegisteredOverviewNavigation.Capture(original, "tunnels", new(TopologyKind.Tunnel, rule.Id.ToString("D")))!;
        Check(terminal.Matches(ready, false) && focus.Matches(ready, false) && selectedProxy.Matches(ready, false) &&
            tunnels.Related?.Endpoint?.Rules.Length == 2 && tunnels.Matches(ready, false),
            "runtime updates leave navigation intact and endpoint captures complete rule set beyond visible rows");
        Check(!tunnels.Matches(Snapshot(binding, host, route, [proxy], [rule]), false) &&
            !tunnels.Matches(Snapshot(binding, host, route, [proxy], [rule, hidden with { BindPort = 4545 }]), false) &&
            RegisteredOverviewNavigation.Capture(Snapshot(binding, host, route, [proxy], [rule, rule]), "tunnels", endpoint) == null,
            "related rule removal, edits, duplicate identity invalidate endpoint navigation");
        Check(tunnelRule.Matches(Snapshot(binding, host, route, [proxy], [rule]), false) &&
            !tunnelRule.Matches(Snapshot(binding, host, route, [proxy], [rule with { Name = "changed" }]), false),
            "single tunnel navigation binds the exact rule independently of other endpoint members");
        Check(!selectedProxy.Matches(Snapshot(binding, host, route, [proxy with { Host = "another" }], [rule]), false) &&
            RegisteredOverviewNavigation.Capture(restricted, "proxy", proxyId) == null,
            "proxy identity must match the accessible directory, including its address");
        Check(!terminal.Matches(Snapshot(binding, host, route with { Profiles = [host, jump with { Port = 9999 }] }, [proxy], [rule]), false) &&
            !terminal.Matches(Snapshot(binding, host, route with { Proxies = [proxy with { Port = 9999 }] }, [proxy], [rule]), false),
            "same alias with changed jump hop or proxy cannot open a terminal");
        Check(!terminal.Matches(Snapshot(binding with { Target = binding.Target with
            { Registry = registry with { Revision = new('2', 64) } } }, host, route, [proxy], [rule]), false) &&
            !terminal.Matches(Snapshot(binding with { Target = binding.Target with
            { Peer = peer with { InstanceId = Guid.NewGuid() } } }, host, route, [proxy], [rule]), false) &&
            !terminal.Matches(Snapshot(binding with { Target = binding.Target with
            { Local = local with { InstanceId = Guid.NewGuid() } } }, host, route, [proxy], [rule]), false) &&
            !terminal.Matches(Snapshot(binding with { Target = binding.Target with
            { Peer = peer with { Capabilities = [] } } }, host, route, [proxy], [rule]), false),
            "registry revision, broker instance, peer instance and capabilities each identify the frozen selection");
        Check(RegisteredOverviewNavigation.Capture(Snapshot(binding with { Target = binding.Target with
            { Terminal = false } }, host, route, [proxy], [rule]), "terminal", hostId) == null,
            "terminal permission disables the action");
        Check(RegisteredOverviewNavigation.Capture(original, "execute", hostId) != null &&
            RegisteredOverviewNavigation.Capture(Snapshot(binding with { Target = binding.Target with
            { Peer = peer with { Capabilities = capabilities.Where(value => value != "exec.bound_routes").ToArray() } } },
                host, route, [proxy], [rule]), "execute", hostId) == null,
            "execution prefill requires bound SSH route capability");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Registered overview regression: {message}");
    }
}
