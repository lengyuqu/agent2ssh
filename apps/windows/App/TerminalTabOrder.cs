using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

// The list contains SSH groups only. The offline tab lives at visual index zero.
internal static class TerminalTabOrder
{
    internal static (int From, int To)? Move<T>(List<T> tabs, T source, T target) where T : class
    {
        int from = tabs.IndexOf(source), to = tabs.IndexOf(target);
        if (from < 0 || to < 0 || from == to) return null;
        tabs.RemoveAt(from);
        tabs.Insert(to, source);
        return (from, to);
    }

    internal static T? Adjacent<T>(List<T> tabs, T source, int direction) where T : class
    {
        int index = tabs.IndexOf(source), target = index + direction;
        return index >= 0 && target >= 0 && target < tabs.Count ? tabs[target] : null;
    }

    internal static T? Cycle<T>(List<T> tabs, T? current, int direction) where T : class
    {
        if (tabs.Count == 0) return null;
        int index = current == null ? -1 : tabs.IndexOf(current);
        if (index < 0) return direction > 0 ? tabs[0] : tabs[^1];
        return tabs[(index + direction + tabs.Count) % tabs.Count];
    }

    internal static bool DragThreshold(double x, double y) => Math.Abs(x) >= 6 || Math.Abs(y) >= 6;
}

internal readonly record struct TerminalTabWorkspace(string? Alias, string? Revision, Guid? LocalId, Guid? PeerId)
{
    internal static TerminalTabWorkspace Local(Guid? instance) => new(null, null, instance, null);

    internal static TerminalTabWorkspace Registered(RegisteredConnectionBinding binding) =>
        new(binding.Alias, binding.Registry.Revision, binding.Local.InstanceId, binding.Peer.InstanceId);
}

// The frozen strip belongs to a single window. Every group that would change
// position must still occupy the same strip and share the source workspace.
internal sealed class TerminalTabMove<T> where T : class
{
    private readonly T[] order;
    private readonly TerminalTabWorkspace?[] workspaces;
    private readonly int from;

    internal TerminalTabMove(List<T> tabs, T source, Func<T, TerminalTabWorkspace?> workspace)
    {
        order = tabs.ToArray();
        workspaces = order.Select(workspace).ToArray();
        from = Array.IndexOf(order, source);
    }

    internal T? Adjacent(int direction) => from >= 0 && from + direction >= 0 && from + direction < order.Length
        ? order[from + direction] : null;

    internal bool CanMove(List<T> tabs, T target, Func<T, TerminalTabWorkspace?> workspace)
    {
        if (from < 0 || workspaces[from] is not { } expected || !tabs.SequenceEqual(order)) return false;
        int to = Array.IndexOf(order, target);
        if (to < 0 || to == from) return false;
        for (int index = Math.Min(from, to); index <= Math.Max(from, to); index++)
            if (workspaces[index] != expected || workspace(order[index]) != expected) return false;
        return true;
    }
}
