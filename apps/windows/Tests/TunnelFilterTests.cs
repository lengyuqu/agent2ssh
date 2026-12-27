using System;
using System.Linq;

namespace Agent2SSHNative;

internal static class TunnelFilterTests
{
    internal static void Verify()
    {
        static void Check(bool condition, string message)
        {
            if (!condition) throw new InvalidOperationException("Windows tunnel filter: " + message);
        }

        var primary = new HostEntry("Alpha", "first.example", JumpHost: "jump");
        var secondary = new HostEntry("alpha", "second.example");
        var jump = new HostEntry("jump", "jump.example", ProxyId: "proxy-a");
        var proxy = new HostProxy("proxy-a", "Proxy", "socks5", "127.0.0.1", 1080, null);
        var orphan = new ForwardRule(Guid.NewGuid(), "orphan", "local", 0, "127.0.0.1", 22, null, null, null);
        var first = orphan with { Id = Guid.NewGuid(), Host = primary.Name, BindPort = 10001 };
        var second = first with { Id = Guid.NewGuid(), BindPort = 10002 };
        var hidden = orphan with { Id = Guid.NewGuid(), Host = secondary.Name, BindPort = 10003 };
        ForwardRule[] all = [orphan, second, first, hidden];
        HostEntry[] hosts = [primary, secondary, jump];
        var visible = TunnelFilterModel.Visible(all, primary.Name);

        Check(visible.SequenceEqual([first, second]), "the alias match is ordinal and sorted by port");
        Check(TunnelFilterModel.Visible(all, null).Length == 4, "all includes orphan rules");
        Check(TunnelFilterModel.Visible(all, "empty").Length == 0, "empty scope does not fall back to all");
        Check(TunnelFilterModel.Aliases(all, hosts, "empty").SequenceEqual(["Alpha", "alpha", "empty", "jump", "orphan"]),
            "the menu retains configured, active, orphan and zero-rule aliases");

        var afterFiltering = TunnelFilterModel.RestoreSelection(visible, [first.Id, hidden.Id]);
        Check(afterFiltering.SequenceEqual([first]), "filtering drops the hidden selection");
        Check(TunnelFilterModel.RestoreSelection(TunnelFilterModel.Visible(all, null), afterFiltering.Select(rule => rule.Id))
            .SequenceEqual([first]), "clearing the filter does not restore hidden selections");
        var updated = first with { TargetPort = 2022 };
        var afterRefresh = TunnelFilterModel.RestoreSelection([updated], [first.Id, second.Id]);
        Check(afterRefresh.SequenceEqual([updated]), "refresh retains only existing IDs and uses the latest rule values");
        Check(TunnelFilterModel.MatchesSelection([first, second], [second, first]), "reordering leaves the selection intact");
        Check(!TunnelFilterModel.MatchesSelection([first, second], [first]), "a target disappearing cancels the captured selection");
        Check(!TunnelFilterModel.ContainsDefinitions([updated, second], [first, second]), "an edited definition cancels the whole operation");
        Check(!TunnelFilterModel.ContainsDefinitions(visible, [first, hidden]), "no hidden definition can be sent");
        Check(!TunnelFilterModel.ContainsDefinitions(visible, []), "an empty selection cannot authorize a write");

        var displayed = new TunnelPageSnapshot(Guid.NewGuid(), all, Hosts: hosts, Proxies: [proxy]);
        Check(TunnelFilterModel.LocateHost(displayed, displayed, first, out var located) == null && located == primary,
            "locate resolves the exact alias");
        Check(TunnelFilterModel.LocateHost(displayed, displayed, orphan, out located)?.Contains("已缺失") == true && located == null,
            "a missing host gives an explicit result");
        Check(TunnelFilterModel.LocateHost(displayed, displayed with { Hosts = null }, first, out located)?.Contains("未知") == true &&
            located == null, "a failed host snapshot does not locate");
        Check(TunnelFilterModel.LocateHost(displayed, displayed with { Instance = Guid.NewGuid() }, first, out located) != null &&
            located == null, "a replacement daemon cannot satisfy the lookup");
        Check(TunnelFilterModel.LocateHost(displayed, displayed with { Rules = [updated, second] }, first, out located) != null &&
            located == null, "a changed rule cannot satisfy a displayed reference");
        Check(TunnelFilterModel.LocateHost(displayed, displayed with { Hosts = [primary, secondary, jump with { Host = "new.example" }] },
            first, out located)?.Contains("定义已变化") == true && located == null, "a changed jump definition blocks the location");
        Check(TunnelFilterModel.LocateHost(displayed, displayed with { Proxies = [proxy with { Port = 1081 }] }, first, out located) != null &&
            located == null, "a changed proxy definition blocks the location");
        Console.WriteLine("PASS Windows tunnel filter selections and host references");
    }
}
