using System;
using System.IO;
using System.Linq;

namespace Agent2SSHNative;

internal static class RegisteredDirectoryTests
{
    internal static void Verify()
    {
        var capabilities = new[] { RegisteredConnectionBinding.Workflow, RegisteredConnectionBinding.ManagementCapability,
            RegisteredConnectionBinding.ControlCapability };
        var local = new MonitorHealth(true, "0.6.0", 120, "fixture-local", Guid.NewGuid(), 100, null, null, null, capabilities);
        var peer = local with { Pid = 121, ConfigDir = "fixture-peer", InstanceId = Guid.NewGuid() };
        var registry = new MonitorRegistry(new string('a', 64), [new("peer"), new("other")]);
        var binding = new RegisteredConnectionBinding("peer", registry, local, peer, true);
        var worker = new HostEntry("stage-worker", "ssh-left", "tester", 2201,
            Tags: ["Blue", "queue"], Group: "apps", Env: " stage ", Role: "worker", Owner: "Alice");
        var console = new HostEntry("console", "ssh-left", "tester", 2201,
            Tags: ["Blue"], Group: "apps", Env: "PROD", Role: "worker", Owner: "Bob");
        var api = new HostEntry("api", "ssh-api", Group: "apps", Env: "prod", Role: "api", Tags: ["Blue"]);
        var legacy = new HostEntry("legacy", "ssh-legacy", Group: "unknown", Env: " ", Owner: " ", Tags: [" "]);
        var defaultHost = new HostEntry("new", "ssh-new");
        var group = new HostGroup("apps", "Peer Applications", "blue", 10);
        var snapshot = Snapshot(binding, [worker, console, api, legacy, defaultHost]) with { Groups = [group] };

        var temporary = Directory.CreateTempSubdirectory("a2s-registered-directory-");
        try
        {
            File.WriteAllText(Path.Combine(temporary.FullName, "registered-directory.json"),
                """{"old":{"SortByState":true},"otherOld":{"SortByState":false}}""");
            var store = new RegisteredDirectoryPreferencesStore(temporary.FullName);
            Check(store.ForService("old").SortOrder == HostSortOrder.StatusAscending &&
                store.ForService("otherOld").SortOrder == HostSortOrder.AliasAscending, "legacy preference migration");
            var sample = Snapshot(binding, [worker with { Name = "node10", Host = "10.0.0.2" },
                api with { Host = "10.0.0.10", User = "tester", Port = 2201 }, console with { Name = "node2", Host = "10.0.0.2" }]);
            foreach (var (order, expected) in new[]
            {
                (HostSortOrder.Default, "node10,api,node2"), (HostSortOrder.AliasAscending, "api,node2,node10"),
                (HostSortOrder.AliasDescending, "node10,node2,api"), (HostSortOrder.AddressAscending, "node2,node10,api"),
                (HostSortOrder.AddressDescending, "api,node2,node10"), (HostSortOrder.StatusAscending, "node2,node10,api"),
                (HostSortOrder.StatusDescending, "api,node2,node10")
            })
            {
                var test = new RegisteredDirectoryState(new() { SortOrder = order });
                Check(string.Join(",", test.Build(sample).VisibleRows.Select(r => r.Host.Name)) == expected, order.Title());
            }
            Console.WriteLine("PASS B18 seven registered sort orders and preference migration");
            var state = new RegisteredDirectoryState(store.ForService("peer"));
            var other = new RegisteredDirectoryState(store.ForService("other"));
            state.Preferences.FoldedGroups.Add("apps");
            state.Preferences.DisplayFields.Add(HostAttribute.Owner);
            state.Preferences.SortOrder = HostSortOrder.StatusAscending;
            Check(store.Save(), "save directory preferences");
            Check(!File.Exists(Path.Combine(temporary.FullName, "layout.json")), "dedicated file leaves local layout alone");
            Check(other.Preferences.SortOrder == HostSortOrder.Default && other.Preferences.FoldedGroups.Count == 0 &&
                other.Preferences.DisplayFields.Count == 0, "preferences are service-specific");

            var restored = new RegisteredDirectoryPreferencesStore(temporary.FullName);
            var saved = restored.ForService("peer");
            Check(saved.SortOrder == HostSortOrder.StatusAscending && saved.FoldedGroups.SetEquals(["apps"]) &&
                saved.DisplayFields.SetEquals([HostAttribute.Owner]), "sort, fold and display recover after restart");
            Check(new RegisteredDirectoryState(saved) is { Query: "", IsFiltering: false, SelectedHost: null },
                "temporary directory state does not persist");

            var initial = state.Build(snapshot);
            Check(initial.MatchCount == 5 && !initial.Groups[0].Expanded && initial.Groups[0].Title == group.Name &&
                initial.Groups[0].Rows.Select(row => row.Host.Name).SequenceEqual(["console", "stage-worker", "api"]) &&
                initial.Groups.Any(section => section.Id == "unknown" && section.Title == "unknown"), "ordered named, folded and unknown groups");
            state.Preferences.SortOrder = HostSortOrder.AliasAscending;
            Check(state.Build(snapshot).Groups[0].Rows[0].Host.Name == "api", "B14 alias sort remains available");
            state.Preferences.SortOrder = HostSortOrder.StatusAscending;
            Check(HostAttributes.Display(worker, state.Preferences.DisplayFields) == "负责人：Alice", "field preference renders metadata");

            state.Select(snapshot, snapshot.Find(worker.Name)!);
            Check(state.SelectedHost == worker.Name && initial.VisibleRows.All(row => row.Host.Name != worker.Name),
                "a fold hides the selected identity from actionable rows");
            state.Query = "applications TESTER";
            state.Filter.Set(HostAttribute.Env, "stage", true);
            state.Filter.Set(HostAttribute.Env, "prod", true);
            state.Filter.Set(HostAttribute.Role, "work", true);
            state.Filter.Set(HostAttribute.Owner, "Bob", true);
            state.Filter.Set(HostAttribute.Tags, "BLUE", true);
            var filtered = state.Build(snapshot);
            Check(filtered.MatchCount == 1 && filtered.VisibleRows.Single().Host == console &&
                state.SelectedHost == worker.Name, "AND across fields, OR within env, words across searchable fields, hidden selection");
            state.Filter.Set(HostAttribute.Owner, "Alice", true);
            Check(state.Build(snapshot).VisibleRows.Count() == 2, "adding an owner is OR within that field");
            state.Filter.Set(HostAttribute.Owner, "Alice", false);

            state.Select(snapshot, snapshot.Find(worker.Name)!, reveal: true);
            var revealed = state.Build(snapshot);
            Check(revealed.MatchCount == 1 && revealed.RevealsNonMatch &&
                revealed.VisibleRows.Select(row => row.Host.Name).SequenceEqual(["console", worker.Name]) &&
                state.Query == "applications TESTER" && state.Filter.ActiveCount == 4 &&
                state.Preferences.FoldedGroups.Contains("apps"),
                "reveal adds exactly the target without changing search, facets or folds");
            state.EndReveal();
            Check(state.Build(snapshot).VisibleRows.Single().Host == console, "ending a reveal leaves the filter in place");
            state.ClearFilters();
            Check(!state.Build(snapshot).Groups[0].Expanded, "clearing restores the stored fold");
            state.Query = "missing results";
            Check(state.Build(snapshot).VisibleRows.Any() == false && state.SelectedHost == worker.Name,
                "zero matches never select a replacement");
            state.ClearFilters();
            state.Filter.Set(HostAttribute.Env, null, true);
            state.Filter.Set(HostAttribute.Owner, null, true);
            state.Filter.Set(HostAttribute.Tags, null, true);
            Check(state.Build(snapshot).VisibleRows.Select(row => row.Host.Name).ToHashSet().SetEquals(["legacy", "new"]),
                "unset treats whitespace, missing values and empty tags alike");

            var restarted = Snapshot(binding with { Peer = peer with { InstanceId = Guid.NewGuid() } }, [worker]);
            state.ValidateSelection(restarted);
            Check(state.SelectedHost == null && state.RevealedHost == null, "restarted peer invalidates selection");
            var alternateAddress = worker with { Port = 2212 };
            var alternatePeer = Snapshot(binding with { Alias = "other" }, [alternateAddress]);
            Check(other.SelectedHost == null && other.Build(alternatePeer).VisibleRows.Single().Host.Port == 2212,
                "same host and group identity do not cross service selection or preferences");

            state.Select(snapshot, snapshot.Find(worker.Name)!, reveal: true);
            state.ValidateSelection(Snapshot(binding, [alternateAddress]));
            Check(state.SelectedHost == null && state.RevealedHost == null, "same-service route drift invalidates reveal");
            state.Select(snapshot, snapshot.Find(worker.Name)!, reveal: true);
            state.ValidateSelection(Snapshot(binding, [api]));
            Check(state.SelectedHost == null && state.RevealedHost == null, "host removed from the visible scope invalidates selection");
            var scoped = Snapshot(binding with { Management = false }, [worker]);
            Check(other.Build(scoped).VisibleRows.Single().State == RegisteredConnectionState.Unavailable,
                "unreadable groups fall back to the visible host's group ID and preserve restricted state");
        }
        finally { temporary.Delete(recursive: true); }
    }

    private static RegisteredConnectionSnapshot Snapshot(RegisteredConnectionBinding binding, HostEntry[] hosts) =>
        RegisteredConnectionSnapshot.Create(binding, hosts, hosts.Select(host => new ExpectedExecRoute([host], [])).ToArray(),
            hosts.Select(host => new RegisteredConnectionStatus(host.Name, host.Name == "api", host.Name == "api", false,
                host.Name == "api" ? "connected" : "not_connected", null, null, null)).ToArray());

    private static void Check(bool condition, string failure)
    {
        if (!condition) throw new InvalidOperationException($"Registered directory regression: {failure}");
    }
}
