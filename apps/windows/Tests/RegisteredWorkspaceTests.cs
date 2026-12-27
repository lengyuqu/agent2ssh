using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

internal static class RegisteredWorkspaceTests
{
    private sealed class Group(TerminalTabWorkspace workspace, params string[] panes)
    {
        internal TerminalTabWorkspace? Workspace { get; set; } = workspace;
        internal string[] Panes { get; } = panes;
    }

    internal static void Verify()
    {
        VerifyMove();
        VerifyReveal();
        Console.WriteLine("PASS B19 frozen terminal workspaces, interval boundaries, and reversible directory reveal");
    }

    private static void VerifyMove()
    {
        var local = TerminalTabWorkspace.Local(Guid.NewGuid());
        var east = new TerminalTabWorkspace("east", "revision", local.LocalId, Guid.NewGuid());
        var west = east with { Alias = "west" };
        var split = new Group(east, "a", "b");
        var neighbor = new Group(east, "c");
        var other = new Group(west, "d");
        var beyond = new Group(east, "e");
        var broker = new Group(local, "f");
        var tabs = new List<Group> { split, neighbor, other, beyond, broker };
        static TerminalTabWorkspace? Workspace(Group group) => group.Workspace;
        var move = new TerminalTabMove<Group>(tabs, split, Workspace);
        Check(move.Adjacent(1) == neighbor && move.CanMove(tabs, neighbor, Workspace), "same workspace, including split groups");
        Check(!move.CanMove(tabs, other, Workspace), "two aliases on one peer stay separate");
        Check(!move.CanMove(tabs, beyond, Workspace), "same workspace cannot jump over another service");
        Check(!move.CanMove(tabs, broker, Workspace), "broker tabs stay local");
        Check(!move.CanMove(tabs, new Group(east, "c"), Workspace), "other window's group identity cannot replace destination");
        foreach (var changed in new TerminalTabWorkspace?[]
        {
            null, east with { Revision = "new" }, east with { LocalId = Guid.NewGuid() }, east with { PeerId = Guid.NewGuid() }
        })
        {
            neighbor.Workspace = changed;
            Check(!move.CanMove(tabs, neighbor, Workspace), "refuse an invalidated or changed workspace");
        }
        neighbor.Workspace = east;
        Check(TerminalTabOrder.Move(tabs, split, neighbor) == (0, 1) && tabs[1] == split && split.Panes.SequenceEqual(["a", "b"]),
            "allowed move preserves the split and group identity");
        Check(!move.CanMove(tabs, neighbor, Workspace), "previous move cannot replay on changed order");
        var menu = new TerminalTabMove<Group>(tabs, split, Workspace);
        Check(menu.Adjacent(1) == other && !menu.CanMove(tabs, menu.Adjacent(1)!, Workspace), "adjacent cross-service menu is blocked");
        tabs[0] = new Group(east, "c");
        Check(!menu.CanMove(tabs, tabs[0], Workspace), "closed and recreated tab is not the original group");
    }

    private static void VerifyReveal()
    {
        var local = new MonitorHealth(true, "0.6.0", 200, "fixture-local", Guid.NewGuid(), 100, null, null, null, []);
        var peer = local with { Pid = 201, ConfigDir = "fixture-peer", InstanceId = Guid.NewGuid() };
        var binding = new RegisteredConnectionBinding("east", new(new string('a', 64), [new("east"), new("west")]), local, peer, true);
        var saved = new HostEntry("original", "left", Group: "visible", Env: "prod");
        var target = new HostEntry("wanted", "right", Group: "closed", Env: "test");
        var state = new RegisteredDirectoryState(new());
        state.Preferences.FoldedGroups.Add("closed");
        state.Query = "original";
        state.Filter.Set(HostAttribute.Env, "prod", true);
        var snapshot = Snapshot(binding, saved, target);
        state.Select(snapshot, snapshot.Find(saved.Name)!);
        state.Select(snapshot, snapshot.Find(target.Name)!, reveal: true);
        var view = state.Build(snapshot);
        Check(state.SelectedHost == target.Name && view.MatchCount == 1 && view.RevealsNonMatch &&
            view.VisibleRows.Select(row => row.Host.Name).ToHashSet().SetEquals([saved.Name, target.Name]),
            "reveal selects exactly the out-of-filter host without counting it as a match");

        state.EndReveal();
        Check(state.SelectedHost == saved.Name && state.Query == "original" && state.Filter.ActiveCount == 1 &&
            state.Preferences.FoldedGroups.Contains("closed") && state.Build(snapshot).VisibleRows.Single().Host == saved,
            "restore recovers the former selection, filter, and fold");
        state.Select(snapshot, snapshot.Find(target.Name)!, reveal: true);
        state.ValidateSelection(Snapshot(binding, saved, target with { Host = "different" }));
        Check(state.SelectedHost == saved.Name && state.RevealedHost == null, "changed route removes temporary reveal only");
        state.Select(snapshot, snapshot.Find(target.Name)!, reveal: true);
        var restarted = Snapshot(binding with { Peer = peer with { InstanceId = Guid.NewGuid() } }, saved, target);
        state.ValidateSelection(restarted);
        Check(state.SelectedHost == null && state.RevealedHost == null, "peer restart cannot select an identically named replacement");
        state.Select(snapshot, snapshot.Find(target.Name)!, reveal: true);
        state.EndReveal();
        Check(state.SelectedHost == null, "restoring with no original selection does not select the first visible row");
    }

    private static RegisteredConnectionSnapshot Snapshot(RegisteredConnectionBinding binding, params HostEntry[] hosts) =>
        RegisteredConnectionSnapshot.Create(binding, hosts,
            hosts.Select(host => new ExpectedExecRoute([host], [])).ToArray(), null);

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Registered workspace: {message}");
    }
}
