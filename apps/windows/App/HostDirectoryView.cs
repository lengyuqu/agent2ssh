using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

internal enum HostAttribute { Env, Role, Owner, Tags }

internal static class HostAttributes
{
    internal static readonly HostAttribute[] All = Enum.GetValues<HostAttribute>();

    internal static string Title(this HostAttribute attribute) => attribute switch
    {
        HostAttribute.Env => "环境",
        HostAttribute.Role => "角色",
        HostAttribute.Owner => "负责人",
        HostAttribute.Tags => "标签",
        _ => throw new ArgumentOutOfRangeException(nameof(attribute))
    };

    internal static string[] Values(this HostAttribute attribute, HostEntry host)
    {
        string?[] raw = attribute switch
        {
            HostAttribute.Env => new string?[] { host.Env },
            HostAttribute.Role => new string?[] { host.Role },
            HostAttribute.Owner => new string?[] { host.Owner },
            HostAttribute.Tags => host.Tags ?? [],
            _ => []
        };
        return raw.Select(value => value?.Trim() ?? "").Where(value => value.Length > 0).ToArray();
    }

    internal static string Display(HostEntry host, IEnumerable<HostAttribute> fields) =>
        string.Join(" · ", fields.Select(field => (Field: field, Values: field.Values(host)))
            .Where(item => item.Values.Length > 0)
            .Select(item => $"{item.Field.Title()}：{string.Join("、", item.Values)}"));
}

/// <summary>Temporary OR within one field, AND across fields. Null denotes an unset attribute.</summary>
internal sealed class HostAttributeFilter
{
    private readonly Dictionary<HostAttribute, HashSet<string?>> selections = new();

    internal int ActiveCount => selections.Count;
    internal void Clear() => selections.Clear();
    internal void Clear(HostAttribute attribute) => selections.Remove(attribute);

    internal bool Contains(HostAttribute attribute, string? value) =>
        selections.TryGetValue(attribute, out var values) && values.Contains(value);

    internal void Set(HostAttribute attribute, string? value, bool enabled)
    {
        if (enabled)
        {
            if (!selections.TryGetValue(attribute, out var values))
                selections.Add(attribute, values = new HashSet<string?>(StringComparer.OrdinalIgnoreCase));
            values.Add(value);
        }
        else if (selections.TryGetValue(attribute, out var values))
        {
            values.Remove(value);
            if (values.Count == 0) selections.Remove(attribute);
        }
    }

    internal bool Matches(HostEntry host) => selections.All(selection =>
    {
        var values = selection.Key.Values(host);
        return values.Length == 0 ? selection.Value.Contains(null) :
            selection.Value.Any(choice => choice != null &&
                values.Any(value => value.Contains(choice, StringComparison.OrdinalIgnoreCase)));
    });

    // Retain active choices after refresh, even when the last host with that value has
    // been edited away. The menu can still explain and remove the stale constraint.
    internal string?[] Options(HostAttribute attribute, IEnumerable<HostEntry> hosts)
    {
        IEnumerable<string?> catalog = hosts.SelectMany(host => attribute.Values(host) is { Length: > 0 } values
            ? values : new string?[] { null });
        if (selections.TryGetValue(attribute, out var chosen)) catalog = catalog.Concat(chosen);
        return catalog.Distinct(StringComparer.OrdinalIgnoreCase)
            .OrderBy(value => value, StringComparer.CurrentCultureIgnoreCase).ToArray();
    }
}

internal sealed record HostSidebarGroup(string Id, string Title, HostEntry[] Hosts, bool Expanded);

internal sealed record HostDirectoryView(HostSidebarGroup[] Groups, int MatchCount)
{
    internal IEnumerable<HostEntry> VisibleHosts => Groups.Where(group => group.Expanded).SelectMany(group => group.Hosts);

    internal static bool IsFiltering(string query, HostAttributeFilter filter) =>
        !string.IsNullOrWhiteSpace(query) || filter.ActiveCount > 0;

    internal static HostDirectoryView Build(HostEntry[] hosts, Func<string, string> groupName, Func<string, int> groupOrder,
        string query, HostAttributeFilter filter, IReadOnlyDictionary<string, bool> collapsedGroups, string? locatedHost)
    {
        bool filtering = IsFiltering(query, filter);
        var matches = hosts.Where(host => host.Matches(query, groupName(host.Group)) && filter.Matches(host)).ToArray();
        var located = hosts.FirstOrDefault(host => host.Name == locatedHost);
        var rows = located != null && !matches.Contains(located) ? matches.Append(located) : matches;
        var groups = rows.GroupBy(host => host.Group, StringComparer.Ordinal)
            .OrderBy(group => groupOrder(group.Key))
            .ThenBy(group => groupName(group.Key), StringComparer.CurrentCulture)
            .ThenBy(group => group.Key, StringComparer.Ordinal)
            .Select(group => new HostSidebarGroup(group.Key, groupName(group.Key),
                group.OrderBy(host => host.Name, StringComparer.CurrentCulture).ToArray(),
                filtering || !collapsedGroups.GetValueOrDefault(group.Key) || group.Any(host => host.Name == locatedHost)))
            .ToArray();
        return new HostDirectoryView(groups, matches.Length);
    }

    internal static string[] HiddenSelection(IEnumerable<string> selected, IEnumerable<HostEntry> visible)
    {
        var names = visible.Select(host => host.Name).ToHashSet(StringComparer.Ordinal);
        return selected.Where(name => !names.Contains(name)).Order(StringComparer.CurrentCulture).ToArray();
    }

    internal static int MoveSelection(int index, int offset, int count) =>
        count == 0 ? -1 : index < 0 ? (offset > 0 ? 0 : count - 1) : Math.Clamp(index + offset, 0, count - 1);
}
