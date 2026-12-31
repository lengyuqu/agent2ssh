using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;

namespace Agent2SSHNative;

internal enum HostSortOrder
{
    Default, AliasAscending, AliasDescending, AddressAscending, AddressDescending, StatusAscending, StatusDescending
}

internal static class HostSortOrders
{
    internal static bool UsesStatus(this HostSortOrder order) =>
        order is HostSortOrder.StatusAscending or HostSortOrder.StatusDescending;

    internal static string Title(this HostSortOrder order) => order switch
    {
        HostSortOrder.AliasAscending => "别名升序",
        HostSortOrder.AliasDescending => "别名降序",
        HostSortOrder.AddressAscending => "地址升序",
        HostSortOrder.AddressDescending => "地址降序",
        HostSortOrder.StatusAscending => "保持连接状态升序",
        HostSortOrder.StatusDescending => "保持连接状态降序",
        _ => "默认顺序"
    };

    internal static bool IsKept(Retained connection) => connection.Connected || connection.Reconnecting;
}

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
    internal int Revision { get; private set; }

    internal void Clear()
    {
        if (selections.Count == 0) return;
        selections.Clear();
        Revision++;
    }

    internal void Clear(HostAttribute attribute)
    {
        if (selections.Remove(attribute)) Revision++;
    }

    internal bool Contains(HostAttribute attribute, string? value) =>
        selections.TryGetValue(attribute, out var values) && values.Contains(value);

    internal void Set(HostAttribute attribute, string? value, bool enabled)
    {
        if (enabled)
        {
            if (!selections.TryGetValue(attribute, out var values))
                selections.Add(attribute, values = new HashSet<string?>(StringComparer.OrdinalIgnoreCase));
            if (values.Add(value)) Revision++;
        }
        else if (selections.TryGetValue(attribute, out var values))
        {
            if (values.Remove(value)) Revision++;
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
        string query, HostAttributeFilter filter, IReadOnlyDictionary<string, bool> collapsedGroups, string? locatedHost,
        HostSortOrder sortOrder = HostSortOrder.Default, ILookup<string, Retained>? connections = null)
    {
        bool filtering = IsFiltering(query, filter);
        var culture = CultureInfo.CurrentCulture.CompareInfo;
        var natural = Comparer<string>.Create((left, right) =>
            culture.Compare(left, right, CompareOptions.IgnoreCase | CompareOptions.NumericOrdering));
        var aliases = Comparer<string>.Create((left, right) =>
        {
            int comparison = natural.Compare(left, right);
            return comparison == 0 ? string.CompareOrdinal(left, right) : comparison;
        });
        var matches = hosts.Where(host => host.Matches(query, groupName(host.Group)) && filter.Matches(host)).ToArray();
        var located = hosts.FirstOrDefault(host => host.Name == locatedHost);
        var rows = located != null && !matches.Contains(located) ? matches.Append(located) : matches;
        var groups = rows.GroupBy(host => host.Group, StringComparer.Ordinal)
            .OrderBy(group => groupOrder(group.Key))
            .ThenBy(group => groupName(group.Key), StringComparer.CurrentCulture)
            .ThenBy(group => group.Key, StringComparer.Ordinal)
            .Select(group => new HostSidebarGroup(group.Key, groupName(group.Key),
                SortGroup(group, sortOrder, natural, aliases, connections).ToArray(),
                filtering || !collapsedGroups.GetValueOrDefault(group.Key) || group.Any(host => host.Name == locatedHost)))
            .ToArray();
        return new HostDirectoryView(groups, matches.Length);
    }

    private static IEnumerable<HostEntry> SortGroup(IEnumerable<HostEntry> group, HostSortOrder order,
        IComparer<string> natural, IComparer<string> aliases, ILookup<string, Retained>? connections) => order switch
    {
        HostSortOrder.AliasAscending => group.OrderBy(host => host.Name, aliases),
        HostSortOrder.AliasDescending => group.OrderByDescending(host => host.Name, aliases),
        HostSortOrder.AddressAscending => group.OrderBy(host => host.Address, natural).ThenBy(host => host.Name, aliases),
        HostSortOrder.AddressDescending => group.OrderByDescending(host => host.Address, natural).ThenBy(host => host.Name, aliases),
        HostSortOrder.StatusAscending or HostSortOrder.StatusDescending when connections is { Count: > 0 } =>
            group.OrderBy(host => RetentionRank(connections[host.Name].FirstOrDefault(), order))
                .ThenBy(host => host.Name, aliases),
        _ => group.OrderBy(host => host.Name, StringComparer.CurrentCulture)
    };

    private static int RetentionRank(Retained? connection, HostSortOrder order)
    {
        if (connection == null) return 2; // Unknown follows the known states in either direction.
        return HostSortOrders.IsKept(connection) == (order == HostSortOrder.StatusDescending) ? 0 : 1;
    }

    internal static string[] HiddenSelection(IEnumerable<string> selected, IEnumerable<HostEntry> visible)
    {
        var names = visible.Select(host => host.Name).ToHashSet(StringComparer.Ordinal);
        return selected.Where(name => !names.Contains(name)).Order(StringComparer.CurrentCulture).ToArray();
    }

    internal static int MoveSelection(int index, int offset, int count) =>
        count == 0 ? -1 : index < 0 ? (offset > 0 ? 0 : count - 1) : Math.Clamp(index + offset, 0, count - 1);
}

/// <summary>One batch for the rendered host scope. A settled scope is reusable
/// across sidebar rebuilds, including the periodic retained-connection sort.</summary>
internal sealed class HostDirectoryContext
{
    internal sealed record Batch(object Service, HostEntry[] Hosts, string Query, int Filters, string? Selection);

    private Batch? current;
    private bool settled;
    private Dictionary<string, HostContextSummary> rows = new(StringComparer.Ordinal);
    private string? failure;

    internal bool HasScope => current != null;

    internal void Clear()
    {
        current = null;
        settled = false;
        rows.Clear();
        failure = null;
    }

    internal Batch? Begin(object service, IEnumerable<HostEntry> visibleHosts, string query, int filters,
        string? selection, bool refresh)
    {
        var hosts = visibleHosts.OrderBy(host => host.Name, StringComparer.Ordinal).ToArray();
        if (hosts.Length == 0)
        {
            Clear();
            return null;
        }
        if (!refresh && current is { } prior && ReferenceEquals(prior.Service, service) &&
            prior.Query == query && prior.Filters == filters && (settled || prior.Selection == selection) &&
            hosts.Length == prior.Hosts.Length && !hosts.Zip(prior.Hosts).Any(pair => pair.First.ChangesConnection(pair.Second)))
            return null;

        Clear();
        return current = new(service, hosts, query, filters, selection);
    }

    internal bool Complete(Batch batch, HostContextSummary[] summaries, string? unavailable = null)
    {
        if (!ReferenceEquals(batch, current)) return false;
        var aliases = batch.Hosts.Select(host => host.Name).ToHashSet(StringComparer.Ordinal);
        foreach (var summary in summaries)
            if (aliases.Contains(summary.Host)) rows.TryAdd(summary.Host, summary);
        failure = unavailable;
        settled = true;
        return true;
    }

    internal HostContextSummary? Summary(string alias) => rows.GetValueOrDefault(alias);

    internal string? Hint(string alias)
    {
        if (!rows.TryGetValue(alias, out var summary)) return failure;
        var profile = summary.Profile;
        string? profileText = profile == null ? summary.ProfileError?.Text :
            $"{HostContextCopy.L("登录身份", "Login identity")} {HostContextCopy.Identity(profile.Identity)}" +
            $" · sudo {HostContextCopy.State(profile.Sudo)} · su {HostContextCopy.State(profile.Su)}";
        string? memoryText = summary.Memory is { } count ? HostContextCopy.L($"记忆 {count.Count} 条", $"Memory entries: {count.Count}") : summary.MemoryError?.Text;
        if (profileText == null) return memoryText;
        return memoryText == null || memoryText == profileText ? profileText : $"{profileText}\n{memoryText}";
    }

}
