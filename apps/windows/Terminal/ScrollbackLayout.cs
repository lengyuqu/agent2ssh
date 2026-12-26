using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record TerminalCommandSpan(Guid Id, int FirstRow, int LastRow, int? LastFoldableRow);

internal readonly record struct TerminalCommandFoldState(bool IsFolded, int HiddenRows)
{
    internal static TerminalCommandFoldState Expanded => new(false, 0);
    internal static TerminalCommandFoldState Folded(int hiddenRows) => new(true, hiddenRows);
}

internal sealed record TerminalCommandRange(Guid Id, int FirstRow, int LastRow, int? HeaderRow,
    TerminalCommandFoldState? FoldState);

/// <summary>Maps between the display rows after in-place folding and Ghostty's raw SCREEN
/// row space. Folding only removes display rows for a fold's body; Ghostty's own grid,
/// viewport and recording stream are never modified.</summary>
internal sealed class TerminalScrollbackLayout
{
    internal int Total { get; }
    internal int Height { get; }
    internal int RawTop { get; }
    internal IReadOnlyList<TerminalCommandSpan> Spans { get; }
    internal List<(int First, int Last)> Hidden { get; } = new();
    internal IReadOnlyDictionary<Guid, TerminalCommandFoldState> FoldStates { get; }
    private readonly int visibleCount;

    internal TerminalScrollbackLayout(int total, int height, int rawTop,
        IEnumerable<TerminalCommandSpan> spans, ISet<Guid> folded, int foldBefore)
    {
        Total = Math.Max(1, total);
        Height = Math.Max(1, height);
        RawTop = Math.Clamp(rawTop, 0, Math.Max(0, Total - Height));
        Spans = spans.ToArray();
        var states = new Dictionary<Guid, TerminalCommandFoldState>();
        var ordered = Spans.OrderBy(s => s.FirstRow).ToList();
        for (int index = 0; index < ordered.Count; index++)
        {
            var span = ordered[index];
            int first = span.FirstRow + 1;
            if (span.LastFoldableRow is not int end) continue;
            int last = index + 1 < ordered.Count ? Math.Min(end, ordered[index + 1].FirstRow - 1) : end;
            if (first > last || last >= foldBefore) continue;
            if (folded.Contains(span.Id))
            {
                Hidden.Add((first, last));
                states[span.Id] = TerminalCommandFoldState.Folded(last - first + 1);
            }
            else
            {
                states[span.Id] = TerminalCommandFoldState.Expanded;
            }
        }
        Hidden.Sort((a, b) => a.First.CompareTo(b.First));
        FoldStates = states;
        visibleCount = Total - Hidden.Sum(r => r.Last - r.First + 1);
    }

    internal bool IsAtBottom => RawTop >= Math.Max(0, Total - Height);
    internal int Bottom => Math.Max(0, visibleCount - Height);
    internal int Top => IsAtBottom ? Bottom : Math.Min(Bottom, VisibleRowFor(RawTop));

    internal int VisibleRowFor(int raw)
    {
        int removed = 0;
        foreach (var range in Hidden)
        {
            if (raw < range.First) break;
            if (raw <= range.Last) return range.First - 1 - removed;
            removed += range.Last - range.First + 1;
        }
        return raw - removed;
    }

    internal int RawRowFor(int visible)
    {
        int raw = visible;
        foreach (var range in Hidden)
        {
            if (raw < range.First) break;
            raw += range.Last - range.First + 1;
        }
        return raw;
    }

    internal int[] ScreenRows()
    {
        int first = Top;
        return Enumerable.Range(first, Math.Max(0, Math.Min(first + Height, visibleCount) - first))
            .Select(RawRowFor).ToArray();
    }

    internal List<TerminalCommandRange> CommandRanges(int[] screenRows)
    {
        var result = new List<TerminalCommandRange>();
        foreach (var span in Spans)
        {
            int first = Array.FindIndex(screenRows, r => r >= span.FirstRow && r <= span.LastRow);
            if (first < 0) continue;
            int last = Array.FindLastIndex(screenRows, r => r >= span.FirstRow && r <= span.LastRow);
            FoldStates.TryGetValue(span.Id, out var state);
            bool hasState = FoldStates.ContainsKey(span.Id);
            result.Add(new TerminalCommandRange(span.Id, first, last,
                screenRows[first] == span.FirstRow ? first : null,
                hasState ? state : null));
        }
        return result;
    }

    /// <summary>Splits a raw linear cell selection into contiguous visible segments so
    /// copying skips folded body rows instead of returning hidden output.</summary>
    internal List<(int StartY, int EndY)> VisibleSegments(int startY, int endY)
    {
        int first = Math.Min(startY, endY), last = Math.Max(startY, endY);
        var segments = new List<(int StartY, int EndY)>();
        int cursor = first;
        foreach (var range in Hidden)
        {
            if (range.Last < cursor) continue;
            if (range.First > last) break;
            if (cursor < range.First) segments.Add((cursor, Math.Min(last, range.First - 1)));
            cursor = Math.Max(cursor, range.Last + 1);
            if (cursor > last) break;
        }
        if (cursor <= last) segments.Add((cursor, last));
        return segments;
    }

    internal static bool IsRawCellVisible(IEnumerable<(int First, int Last)> hidden, int rawY) =>
        !hidden.Any(r => rawY >= r.First && rawY <= r.Last);
}
