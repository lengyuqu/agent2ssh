using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

internal static class TunnelFilterModel
{
    internal static string[] Aliases(ForwardRule[] rules, HostEntry[]? hosts, string? filter) =>
        rules.Select(rule => rule.Host).Concat(hosts?.Select(host => host.Name) ?? [])
            .Concat(filter == null ? Array.Empty<string>() : new[] { filter })
            .Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).ToArray();

    internal static ForwardRule[] Visible(ForwardRule[] rules, string? filter) =>
        rules.Where(rule => filter == null || rule.Host == filter)
            .OrderBy(rule => rule.Host, StringComparer.Ordinal).ThenBy(rule => rule.BindPort).ToArray();

    internal static ForwardRule[] RestoreSelection(ForwardRule[] visible, IEnumerable<Guid> ids)
    {
        var selected = ids.ToHashSet();
        return visible.Where(rule => selected.Contains(rule.Id)).ToArray();
    }

    internal static bool MatchesSelection(ForwardRule[] expected, ForwardRule[] current) =>
        expected.Length > 0 && expected.Length == current.Length && expected.ToHashSet().SetEquals(current);

    internal static bool ContainsDefinitions(ForwardRule[] visible, ForwardRule[] expected) =>
        expected.Length > 0 && expected.All(visible.Contains);

    internal static string? LocateHost(TunnelPageSnapshot displayed, TunnelPageSnapshot current,
        ForwardRule rule, out HostEntry? host)
    {
        host = null;
        if (displayed.Instance == null || current.Instance == null ||
            displayed.Hosts == null || displayed.Proxies == null || current.Hosts == null || current.Proxies == null)
            return "主机快照未知，请刷新后再定位。";
        if (displayed.Instance != current.Instance || !current.Rules.Contains(rule))
            return "隧道定义或本机服务已变化，请刷新后重新选择。";
        if (!displayed.Hosts.Any(item => item.Name == rule.Host) ||
            !current.Hosts.Any(item => item.Name == rule.Host))
            return $"主机「{rule.Host}」已缺失，请刷新主机目录。";
        var route = SharedHostRoute.Create(rule.Host, displayed.Hosts, displayed.Proxies);
        if (route == null || !route.Matches(current.Hosts, current.Proxies))
            return $"主机「{rule.Host}」的定义已变化或路径未知，请刷新后再定位。";
        host = current.Hosts.First(item => item.Name == rule.Host);
        return null;
    }
}
