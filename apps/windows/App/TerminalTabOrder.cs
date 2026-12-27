using System;
using System.Collections.Generic;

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
