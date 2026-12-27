using System;
using System.Collections.Generic;
using System.IO;
using System.Globalization;
using System.Text.Json.Serialization;
using System.Linq;
using System.Text.Json;

namespace Agent2SSHNative;

internal sealed class RegisteredDirectoryPreferences
{
    public HostSortOrder SortOrder { get; set; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? SortByState
    {
        get => null;
        set
        {
            // Preserve the previous two explicitly stored orders. New profiles
            // start with the original order supplied by their registered service.
            if (value.HasValue) SortOrder = value.Value ? HostSortOrder.StatusAscending : HostSortOrder.AliasAscending;
        }
    }
    public HashSet<string> FoldedGroups { get; set; } = new(StringComparer.Ordinal);
    public HashSet<HostAttribute> DisplayFields { get; set; } = new();
}

internal sealed class RegisteredDirectoryPreferencesStore
{
    private readonly string path;
    private readonly Dictionary<string, RegisteredDirectoryPreferences> services;

    internal RegisteredDirectoryPreferencesStore(string? directory = null)
    {
        path = Path.Combine(new LayoutStore(directory).Directory, "registered-directory.json");
        try
        {
            services = JsonSerializer.Deserialize<Dictionary<string, RegisteredDirectoryPreferences>>(File.ReadAllText(path))
                ?? new(StringComparer.Ordinal);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException)
        {
            services = new(StringComparer.Ordinal);
        }
    }

    internal RegisteredDirectoryPreferences ForService(string alias)
    {
        if (services.TryGetValue(alias, out var preferences) && preferences != null)
        {
            if (!Enum.IsDefined(preferences.SortOrder)) preferences.SortOrder = HostSortOrder.Default;
            preferences.FoldedGroups ??= new(StringComparer.Ordinal);
            preferences.DisplayFields ??= new();
            preferences.DisplayFields.IntersectWith(HostAttributes.All);
            return preferences;
        }
        return services[alias] = new();
    }

    internal bool Save()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            string temporary = path + ".tmp";
            File.WriteAllText(temporary, JsonSerializer.Serialize(services));
            File.Move(temporary, path, overwrite: true);
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }
}

internal sealed record RegisteredDirectoryGroup(string Id, string Title, RegisteredConnectionRow[] Rows, bool Expanded);

internal sealed record RegisteredDirectoryView(RegisteredDirectoryGroup[] Groups, int MatchCount, bool RevealsNonMatch)
{
    internal IEnumerable<RegisteredConnectionRow> VisibleRows =>
        Groups.Where(group => group.Expanded).SelectMany(group => group.Rows);
}

internal sealed class RegisteredDirectoryState(RegisteredDirectoryPreferences preferences)
{
    private sealed record Selection(RegisteredConnectionBinding Binding, RegisteredConnectionRow Row)
    {
        internal bool Matches(RegisteredConnectionSnapshot snapshot) => Binding.SameTarget(snapshot.Binding) &&
            snapshot.Find(Row.Host.Name) is { } found && SameHost(Row, found);
    }

    private Selection? selection;
    private Selection? reveal;

    internal RegisteredDirectoryPreferences Preferences { get; } = preferences;
    internal HostAttributeFilter Filter { get; } = new();
    internal string Query { get; set; } = "";
    internal string? SelectedHost => (reveal ?? selection)?.Row.Host.Name;
    internal string? RevealedHost => reveal?.Row.Host.Name;
    internal bool IsFiltering => HostDirectoryView.IsFiltering(Query, Filter);

    internal void Select(RegisteredConnectionSnapshot snapshot, RegisteredConnectionRow row, bool reveal = false)
    {
        var selected = new Selection(snapshot.Binding, row);
        if (reveal) this.reveal = selected;
        else
        {
            selection = selected;
            EndReveal();
        }
    }

    internal void ValidateSelection(RegisteredConnectionSnapshot snapshot)
    {
        if (selection?.Matches(snapshot) == false) selection = null;
        if (reveal?.Matches(snapshot) == false) EndReveal();
    }

    internal static bool SameHost(RegisteredConnectionRow left, RegisteredConnectionRow right) =>
        !left.Host.ChangesConnection(right.Host) && SameRoute(left.Route, right.Route);

    private static bool SameRoute(ExpectedExecRoute? left, ExpectedExecRoute? right) =>
        left == null || right == null ? left == right : RegisteredConnectionOperation.SameRoute(left, right);

    internal void EndReveal() => reveal = null;

    internal void ClearSelection()
    {
        selection = null;
        EndReveal();
    }

    internal void ClearFilters()
    {
        Query = "";
        Filter.Clear();
        EndReveal();
    }

    internal RegisteredDirectoryView Build(RegisteredConnectionSnapshot snapshot)
    {
        var groupNames = (snapshot.Groups ?? []).ToDictionary(group => group.Id, StringComparer.Ordinal);
        static string GroupId(RegisteredConnectionRow row) =>
            string.IsNullOrWhiteSpace(row.Host.Group) ? "default" : row.Host.Group;
        string GroupName(string id) => groupNames.GetValueOrDefault(id)?.Name is { } name &&
            (id != "default" || name != "Default") ? name : id == "default" ? "默认分组" : id;
        var matches = snapshot.Rows.Where(row =>
            Filter.Matches(row.Host) && row.Host.Matches(Query, GroupName(GroupId(row)))).ToArray();
        var revealed = snapshot.Find(RevealedHost);
        bool revealsNonMatch = revealed != null && !matches.Contains(revealed);
        var rows = revealsNonMatch && revealed != null ? matches.Append(revealed) : matches;
        var groups = rows.GroupBy(GroupId, StringComparer.Ordinal)
            .OrderBy(group => groupNames.GetValueOrDefault(group.Key)?.SortOrder ?? int.MaxValue)
            .ThenBy(group => GroupName(group.Key), StringComparer.CurrentCultureIgnoreCase)
            .ThenBy(group => group.Key, StringComparer.Ordinal)
            .Select(group => new RegisteredDirectoryGroup(group.Key, GroupName(group.Key), Sort(group),
                IsFiltering || !Preferences.FoldedGroups.Contains(group.Key) || group.Any(row => row == revealed)))
            .ToArray();
        return new(groups, matches.Length, revealsNonMatch);
    }

    private RegisteredConnectionRow[] Sort(IEnumerable<RegisteredConnectionRow> rows)
    {
        var order = Preferences.SortOrder;
        var entries = rows.ToArray();
        if (order == HostSortOrder.Default || (order.UsesStatus() && entries.All(row => row.StatusUnavailable)))
            return entries;

        var culture = CultureInfo.CurrentCulture.CompareInfo;
        var natural = Comparer<string>.Create((a, b) =>
            culture.Compare(a, b, CompareOptions.IgnoreCase | CompareOptions.NumericOrdering));
        var aliases = Comparer<string>.Create((a, b) =>
        {
            int diff = natural.Compare(a, b);
            return diff != 0 ? diff : string.CompareOrdinal(a, b);
        });
        IOrderedEnumerable<RegisteredConnectionRow> primary = order switch
        {
            HostSortOrder.AliasDescending => entries.OrderByDescending(row => row.Host.Name, aliases),
            HostSortOrder.AddressAscending => entries.OrderBy(row => row.Host.Address, natural),
            HostSortOrder.AddressDescending => entries.OrderByDescending(row => row.Host.Address, natural),
            HostSortOrder.StatusAscending or HostSortOrder.StatusDescending =>
                entries.OrderBy(row => row.State is RegisteredConnectionState.Unknown or RegisteredConnectionState.Unavailable
                    ? int.MaxValue : order == HostSortOrder.StatusDescending ? -(int)row.State : (int)row.State),
            _ => entries.OrderBy(row => row.Host.Name, aliases)
        };
        return primary.ThenBy(row => row.Host.Name, aliases).ToArray();
    }
}
