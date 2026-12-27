using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

internal static class TerminalTabOrderTests
{
    private sealed class Tab(string host, params string[] panes)
    {
        internal string Host { get; } = host;
        internal string[] Panes { get; } = panes;
    }

    internal static void Verify()
    {
        var first = new Tab("same-host", "pty-a");
        var split = new Tab("same-host", "pty-b", "pty-c");
        var last = new Tab("other-host", "pty-d");
        var stale = new Tab("same-host", "pty-a");
        var offline = new Tab("offline");
        var tabs = new List<Tab> { first, split, last };
        Check(split.Host == first.Host && TerminalTabOrder.Move(tabs, split, first) == (1, 0),
            "tabs on one host move by group identity");
        Check(tabs.SequenceEqual([split, first, last]) && tabs[0].Panes.SequenceEqual(["pty-b", "pty-c"]),
            "moving leaves both split panes in their original group");
        Check(TerminalTabOrder.Move(tabs, split, last) == (0, 2) && tabs.SequenceEqual([first, last, split]),
            "moving right uses the target's original index");
        Check(TerminalTabOrder.Adjacent(tabs, first, -1) == null &&
            TerminalTabOrder.Adjacent(tabs, split, 1) == null &&
            TerminalTabOrder.Adjacent(tabs, split, -1) == last, "menu neighbors and boundaries");
        Check(TerminalTabOrder.Move(tabs, first, first) == null &&
            TerminalTabOrder.Move(tabs, stale, first) == null &&
            TerminalTabOrder.Move(tabs, first, stale) == null &&
            TerminalTabOrder.Move(tabs, first, offline) == null &&
            TerminalTabOrder.Move(tabs, offline, first) == null && tabs.SequenceEqual([first, last, split]),
            "same position, stale groups and the offline item cannot move");
        Check(TerminalTabOrder.Cycle(tabs, first, 1) == last &&
            TerminalTabOrder.Cycle(tabs, first, -1) == split && TerminalTabOrder.Cycle(tabs, split, 1) == first &&
            TerminalTabOrder.Cycle(tabs, null, 1) == first && TerminalTabOrder.Cycle(tabs, null, -1) == split,
            "keyboard order, wrap and offline entry match the visible SSH order");
        tabs.Remove(last);
        Check(TerminalTabOrder.Cycle(tabs, first, 1) == split && TerminalTabOrder.Adjacent(tabs, last, 1) == null,
            "a closed group leaves no keyboard or menu position");
        tabs.Remove(first);
        Check(TerminalTabOrder.Cycle(tabs, split, 1) == split && TerminalTabOrder.Adjacent(tabs, split, -1) == null,
            "one remaining group has no move target");
        tabs.Clear();
        Check(TerminalTabOrder.Cycle(tabs, null, 1) == null, "there is nothing to cycle when all groups close");
        Check(!TerminalTabOrder.DragThreshold(5, -5) && TerminalTabOrder.DragThreshold(-6, 0) &&
            TerminalTabOrder.DragThreshold(0, 6), "pointer jitter remains a click");
        Console.WriteLine("PASS terminal tab order by group, fixed offline item, drag threshold, and keyboard cycle");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Terminal tab order: {message}");
    }
}
