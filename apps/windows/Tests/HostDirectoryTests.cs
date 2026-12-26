using Agent2SSHNative;

internal static class HostDirectoryTests
{
    internal static void Verify()
    {
        HostEntry[] hosts =
        [
            new("prod-api", "127.0.0.1", Group: "g-a", Env: "Prod", Role: "api", Owner: "团队", Tags: ["ssh", "Blue"]),
            new("prod-console", "127.0.0.1", Group: "g-a", Env: "Production", Role: "ops", Owner: "团队", Tags: ["green"]),
            new("stage-worker", "127.0.0.1", Group: "g-b", Env: " stage ", Role: "worker", Owner: "Alice", Tags: ["blue", "队列"]),
            new("stage-api", "127.0.0.2", Group: "g-b", Env: "STAGE", Role: "api", Owner: "Bob"),
            new("qa-api", "127.0.0.3", Group: "g-b", Env: "qa", Role: "api", Tags: ["BLUE"]),
            new("生产日志", "127.0.0.4", Group: "g-a", Env: "Prod", Role: "ops", Tags: ["观察", "blue"]),
            new("legacy-a", "127.0.0.5", Env: "  ", Tags: [" "]),
            new("legacy-b", "127.0.0.6", Role: "ops", Owner: "   "),
            new("archive", "127.0.0.7", Group: "g-c", Env: "archive", Tags: ["未设置"])
        ];
        var filter = new HostAttributeFilter();
        var collapsed = new Dictionary<string, bool> { ["g-a"] = true, ["g-b"] = true };
        string GroupName(string key) => key is "g-a" or "g-b" ? "应用分组" : key;
        HostDirectoryView Browse(string query = "", string? locate = null) =>
            HostDirectoryView.Build(hosts, GroupName, _ => 0, query, filter, collapsed, locate);

        Check(filter.Options(HostAttribute.Env, hosts).SequenceEqual(
            new string?[] { null, "archive", "Prod", "Production", "qa", "stage" }), "catalog trim and dedup");
        Check(filter.Options(HostAttribute.Tags, hosts).Any(option => option == null) &&
            filter.Options(HostAttribute.Tags, hosts).Contains("未设置"), "unset is distinct from a literal tag");

        filter.Set(HostAttribute.Env, "prod", true);
        filter.Set(HostAttribute.Env, "stage", true);
        Check(filter.ActiveCount == 1 && Browse().MatchCount == 5, "OR within attribute and case-insensitive substring");
        filter.Set(HostAttribute.Tags, "blue", true);
        Check(filter.ActiveCount == 2 && Browse().VisibleHosts.Select(host => host.Name).ToHashSet()
            .SetEquals(["prod-api", "生产日志", "stage-worker"]), "AND across facets and transient expansion");
        filter.Set(HostAttribute.Owner, null, true);
        Check(Browse().VisibleHosts.Single().Name == "生产日志", "unset owner and Chinese alias");
        Check(Browse("应用分组 不存在").MatchCount == 0, "multiword query combines with the facets");
        Check(Browse("生产 应用分组").VisibleHosts.Single().Name == "生产日志", "multiword alias and group-title search");
        var located = Browse("never-a-match", locate: "prod-console");
        Check(located.MatchCount == 0 && located.VisibleHosts.Single().Name == "prod-console" &&
            filter.ActiveCount == 3, "locate reveals only the exact alias outside the current results");
        Check(collapsed["g-a"] && collapsed["g-b"], "temporary expansion does not edit folding");
        filter.Clear(HostAttribute.Owner);
        filter.Clear();
        Check(!Browse().VisibleHosts.Any(host => host.Group is "g-a" or "g-b") && Browse().MatchCount == hosts.Length,
            "clearing restores saved folds while matches still include folded hosts");
        Check(Browse(locate: "prod-api").VisibleHosts.Count(host => host.Group == "g-a") == 3 &&
            !Browse(locate: "prod-api").VisibleHosts.Any(host => host.Group == "g-b"), "locate uses alias and stable group id");

        Check(HostDirectoryView.HiddenSelection(["prod-api", "prod-console", "legacy-a"], Browse().VisibleHosts)
            .ToHashSet().SetEquals(["prod-api", "prod-console"]), "hidden aliases sharing an address remain independent");
        var selected = new HashSet<string>(["prod-api", "prod-console"], StringComparer.Ordinal);
        hosts[0] = hosts[0] with { Name = "prod-api-renamed" };
        selected.IntersectWith(hosts.Select(host => host.Name));
        Check(selected.SetEquals(["prod-console"]), "inventory rename never retargets a picked alias");
        filter.Set(HostAttribute.Role, "removed", true);
        Check(filter.Options(HostAttribute.Role, hosts).Contains("removed") && Browse().MatchCount == 0,
            "unavailable active choice can still be removed");
        filter.Clear();
        Check(HostAttributes.Display(hosts[2], [HostAttribute.Env, HostAttribute.Owner, HostAttribute.Tags]) ==
            "环境：stage · 负责人：Alice · 标签：blue、队列", "display includes chosen nonempty fields in order");
        Check(HostAttributes.Display(hosts[6], HostAttributes.All).Length == 0, "blank attributes are omitted");
        Check(HostDirectoryView.MoveSelection(-1, 1, 4) == 0 &&
            HostDirectoryView.MoveSelection(-1, -1, 4) == 3 &&
            HostDirectoryView.MoveSelection(3, 1, 4) == 3 &&
            HostDirectoryView.MoveSelection(0, 1, 0) == -1, "keyboard navigation edges");

        string path = Directory.CreateTempSubdirectory("a2s-host-directory-model-").FullName;
        try
        {
            var store = new LayoutStore(path);
            File.WriteAllText(store.Path, """{"Version":1}""");
            var preferences = store.Load();
            Check(preferences.HostDisplayFields.Count == 0, "older preferences default to hidden optional fields");
            preferences.HostDisplayFields.UnionWith([HostAttribute.Env, HostAttribute.Tags]);
            preferences.Standard.CollapsedGroups["g-a"] = true;
            preferences.Compact.CollapsedGroups["g-b"] = true;
            preferences.Focus.CollapsedGroups["g-c"] = true;
            Check(store.Save(preferences), "persist fields and folds");
            preferences = store.Load();
            Check(preferences.HostDisplayFields.SetEquals([HostAttribute.Env, HostAttribute.Tags]) &&
                preferences.Standard.CollapsedGroups.Keys.SequenceEqual(["g-a"]) &&
                preferences.Compact.CollapsedGroups.Keys.SequenceEqual(["g-b"]) &&
                preferences.Focus.CollapsedGroups.Keys.SequenceEqual(["g-c"]), "mode-specific folding and shared field preference restart");
        }
        finally { Directory.Delete(path, recursive: true); }
        Console.WriteLine("PASS host sidebar combinations, folding, visible selection and preferences");
    }

    private static void Check(bool condition, string name)
    {
        if (!condition) throw new InvalidOperationException($"Host directory: {name}");
    }
}
