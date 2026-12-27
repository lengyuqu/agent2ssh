namespace Agent2SSHNative;

internal static class HostSortTests
{
    internal static void Verify()
    {
        HostEntry[] hosts =
        [
            new("srv10", "node2", Group: "second", Env: "Prod"),
            new("srv2", "node2", Group: "second", Env: "Stage"),
            new("srv1", "node10", Group: "second", Env: "Prod"),
            new("srv20", "node1", Group: "second", Env: "Prod"),
            new("srv3", "node4", Group: "second", Env: "Stage"),
            new("first", "other", Group: "first", Env: "Other")
        ];
        Retained[] rows =
        [
            new("srv10", true, false),
            new("srv2", false, false) { Reconnecting = true },
            new("srv3", false, false) { AutoReuse = new("active", 1, 1, null) },
            new("srv20", false, false)
        ];
        var collapsed = new Dictionary<string, bool>();
        var filter = new HostAttributeFilter();
        string[] original = hosts.Select(host => host.Name).ToArray();

        HostDirectoryView Browse(HostSortOrder order, Retained[]? snapshot = null, string query = "",
            string? located = null) =>
            HostDirectoryView.Build(hosts, id => id == "first" ? "Z" : "A", id => id == "first" ? 0 : 1,
                query, filter, collapsed, located, order, snapshot?.ToLookup(row => row.Host, StringComparer.Ordinal));

        void Expect(HostSortOrder order, string[] aliases, Retained[]? snapshot = null)
        {
            var directory = Browse(order, snapshot);
            Check(directory.Groups.Select(group => group.Id).SequenceEqual(["first", "second"]),
                $"{order} keeps group order");
            Check(directory.Groups[1].Hosts.Select(host => host.Name).SequenceEqual(aliases),
                $"{order} orders members as {string.Join(", ", aliases)}");
        }

        string[] baseline = hosts.Where(host => host.Group == "second").Select(host => host.Name)
            .Order(StringComparer.CurrentCulture).ToArray();
        Expect(HostSortOrder.Default, baseline, rows);
        Expect(HostSortOrder.AliasAscending, ["srv1", "srv2", "srv3", "srv10", "srv20"]);
        Expect(HostSortOrder.AliasDescending, ["srv20", "srv10", "srv3", "srv2", "srv1"]);
        Expect(HostSortOrder.AddressAscending, ["srv20", "srv2", "srv10", "srv3", "srv1"]);
        Expect(HostSortOrder.AddressDescending, ["srv1", "srv3", "srv2", "srv10", "srv20"]);
        Expect(HostSortOrder.StatusAscending, baseline);
        Expect(HostSortOrder.StatusDescending, baseline, []);
        Expect(HostSortOrder.StatusAscending, ["srv3", "srv20", "srv2", "srv10", "srv1"], rows);
        Expect(HostSortOrder.StatusDescending, ["srv2", "srv10", "srv3", "srv20", "srv1"], rows);

        var changed = rows.Select(row => row.Host == "srv20" ? row with { Connected = true, Healthy = true } :
            row.Host == "srv10" ? row with { Connected = false } : row).ToArray();
        Expect(HostSortOrder.StatusDescending, ["srv2", "srv20", "srv3", "srv10", "srv1"], changed);
        Check(hosts.Select(host => host.Name).SequenceEqual(original), "sorting only changes the view");

        collapsed["second"] = true;
        Check(Browse(HostSortOrder.AddressDescending).VisibleHosts.Single().Name == "first",
            "sorting preserves a saved fold");
        filter.Set(HostAttribute.Env, "Prod", true);
        var located = Browse(HostSortOrder.AliasDescending, query: "srv", located: "srv2");
        Check(located.MatchCount == 3 &&
            located.VisibleHosts.Select(host => host.Name).SequenceEqual(["srv20", "srv10", "srv2", "srv1"]),
            "sort combines query, facets, reveal, and exact count");
        string[] selected = ["srv2", "srv10", "srv3"];
        Check(HostDirectoryView.HiddenSelection(selected, located.VisibleHosts).SequenceEqual(["srv3"]),
            "hidden batch selection is tracked by alias");
        filter.Clear();
        Check(collapsed["second"] &&
            HostDirectoryView.HiddenSelection(selected, Browse(HostSortOrder.AliasDescending).VisibleHosts)
                .ToHashSet().SetEquals(selected), "clearing restores the original fold and hidden aliases");
        collapsed.Clear();
        Array.Reverse(hosts);
        Check(HostDirectoryView.HiddenSelection(selected, Browse(HostSortOrder.AddressDescending).VisibleHosts).Length == 0 &&
            Browse(HostSortOrder.AddressDescending).VisibleHosts.Select(host => host.Name).Where(selected.Contains)
                .SequenceEqual(["srv3", "srv2", "srv10"]), "reverse inventory and reorder leave the selected identities intact");

        VerifyLayout();
        Console.WriteLine("PASS host sort order, live snapshot ranking, filtering, selection identity and isolated layout");
    }

    private static void VerifyLayout()
    {
        var directory = Directory.CreateTempSubdirectory("a2s-host-sort-model-");
        try
        {
            var store = new LayoutStore(directory.FullName);
            File.WriteAllText(store.Path, """{"Version":1,"LastMode":"Compact","HostDisplayFields":["Env"]}""");
            var preferences = store.Load();
            Check(!preferences.Recovered && preferences.HostSidebarSortOrder == HostSortOrder.Default &&
                preferences.LastMode == LayoutMode.Compact, "missing sort in an existing layout");
            foreach (var order in Enum.GetValues<HostSortOrder>())
            {
                preferences.HostSidebarSortOrder = order;
                Check(store.Save(preferences) && store.Load().HostSidebarSortOrder == order, $"round-trip {order}");
            }

            File.WriteAllText(store.Path, """
                {"Version":1,"LastMode":"Compact","HostDisplayFields":["Env"],"HostSidebarSortOrder":"FutureSort"}
                """);
            preferences = store.Load();
            Check(!preferences.Recovered && preferences.HostSidebarSortOrder == HostSortOrder.Default &&
                preferences.LastMode == LayoutMode.Compact && preferences.HostDisplayFields.SetEquals([HostAttribute.Env]),
                "an unknown sort only falls back for the sort preference");

            File.WriteAllText(store.Path, """{"Version":1,"HostSidebarSortOrder":{"future":true}}""");
            preferences = store.Load();
            Check(!preferences.Recovered && preferences.HostSidebarSortOrder == HostSortOrder.Default,
                "a future structured value is consumed without breaking the layout");
        }
        finally { directory.Delete(recursive: true); }
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Host sort: {message}");
    }
}
