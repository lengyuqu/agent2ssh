using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using static Agent2SSHNative.Ghostty;

namespace Agent2SSHNative;

internal static unsafe partial class Ghostty
{
    [StructLayout(LayoutKind.Sequential)]
    internal struct Scrollbar { internal ulong Total, Offset, Length; }

    [StructLayout(LayoutKind.Explicit, Size = 24)]
    internal struct Scroll { [FieldOffset(0)] internal int Tag; [FieldOffset(8)] internal nint Value; }

    [LibraryImport(Library)] internal static partial int ghostty_terminal_scroll_viewport(nint vt, Scroll scroll);
    [LibraryImport(Library)] internal static partial int ghostty_render_state_new(nint allocator, out nint state);
    [LibraryImport(Library)] internal static partial void ghostty_render_state_free(nint state);
    [LibraryImport(Library)] internal static partial int ghostty_render_state_update(nint state, nint vt);
    [LibraryImport(Library)] internal static partial int ghostty_render_state_get(nint state, int key, void* value);
    [LibraryImport(Library)] internal static partial int ghostty_render_state_clean(nint state);
    [LibraryImport(Library)] internal static partial int ghostty_render_state_row_iterator_new(nint allocator, out nint iterator);
    [LibraryImport(Library)] internal static partial void ghostty_render_state_row_iterator_free(nint iterator);
    [LibraryImport(Library)] internal static partial byte ghostty_render_state_row_iterator_next_dirty(nint iterator, out ushort y);
}

// Cells are owned copies. Unchanged rows keep their identities across frames.
// A renderer may drop intermediate frames and compare to its last presented rows.
internal sealed record VtFrame(VtCell[][] Rows, int Offset, int History, int X, int Y, bool Visible, bool Alternate)
{
    internal int Columns => Rows[0].Length;
    // Raw SCREEN row backing each displayed row (identity when nothing is folded).
    internal int[]? RawRows { get; init; }
    internal IReadOnlyList<TerminalCommandRange>? CommandRanges { get; init; }
    internal IReadOnlyDictionary<Guid, TerminalCommandFoldState>? FoldStates { get; init; }
    internal Guid? HighlightedCommandId { get; init; }
}

internal sealed unsafe partial class VtSession
{
    private VtFrame? previous;

    internal void ScrollTo(int row) => ScrollToVisible(row);

    internal void ScrollLines(int deltaLines)
    {
        lock (handle)
        {
            var layout = ScrollbackLayoutLocked();
            ScrollVisibleRaw(layout, layout.Top + deltaLines);
        }
    }

    internal void ScrollToVisible(int row)
    {
        lock (handle)
        {
            var layout = ScrollbackLayoutLocked();
            ScrollVisibleRaw(layout, row);
        }
    }

    private void ScrollRawLocked(int row)
    {
        int maxRaw = Math.Max(0, checked((int)Get<Scrollbar>(Data.Scrollbar).Total) - Math.Max(1, (int)Get<Scrollbar>(Data.Scrollbar).Length));
        Check(ghostty_terminal_scroll_viewport(Terminal, new Scroll { Tag = 3, Value = Math.Clamp(row, 0, maxRaw) }), "scroll");
    }

    internal string SelectScreen(ushort x1, uint y1, ushort x2, uint y2)
    {
        lock (handle)
        {
            var layout = ScrollbackLayoutLocked();
            if (layout.Hidden.Count == 0)
                return FormatText(new Selection { Start = At(x1, y1, true), End = At(x2, y2, true) });
            return FormatScreenSelectionSkippingFolds(x1, y1, x2, y2);
        }
    }

    internal VtFrame Frame(bool force = false)
    {
        lock (handle)
        {
            nint vt = Terminal;
            if (handle.RenderState == 0)
                Check(ghostty_render_state_new(0, out handle.RenderState), "render state");
            if (handle.Iterator == 0)
                Check(ghostty_render_state_row_iterator_new(0, out handle.Iterator), "render iterator");
            nint state = handle.RenderState;
            Check(ghostty_render_state_update(state, vt), "render update");
            var bar = Get<Scrollbar>(Data.Scrollbar);
            int rawOffset = checked((int)bar.Offset);
            int rawHistory = checked((int)(bar.Total - bar.Length));
            ushort height = Get<ushort>(Data.Rows), width = Get<ushort>(Data.Columns);
            bool alternate = Get<int>(Data.Screen) == 1;

            var layout = ScrollbackLayoutLocked();
            bool hasHidden = layout.Hidden.Count > 0;
            bool hadHidden = previous?.RawRows != null && previous.FoldStates != null &&
                HasAnyFold(previous.FoldStates);
            int offset = hasHidden ? layout.Top : rawOffset;
            int history = hasHidden ? layout.Bottom : rawHistory;

            int[] rawRows = new int[height];
            for (int y = 0; y < height; y++)
                rawRows[y] = Math.Clamp(layout.RawRowFor(offset + y), 0, Math.Max(0, layout.Total - 1));

            VtCell[] ReadRow(int rawY)
            {
                var cells = new VtCell[width];
                for (ushort x = 0; x < width; x++)
                    cells[x] = ReadCell(At(x, (uint)rawY, true));
                return cells;
            }

            VtCell[][] rows;
            if (force || hasHidden || hadHidden || previous == null || previous.Columns != width ||
                previous.Rows.Length != height || previous.Offset != offset || previous.History != history ||
                previous.Alternate != alternate)
            {
                rows = new VtCell[height][];
                for (ushort y = 0; y < height; y++) rows[y] = ReadRow(rawRows[y]);
            }
            else
            {
                rows = (VtCell[][])previous.Rows.Clone();
                nint iterator = handle.Iterator;
                Check(ghostty_render_state_get(state, 4, &iterator), "render rows");
                while (ghostty_render_state_row_iterator_next_dirty(iterator, out ushort y) != 0)
                    if (y < height) rows[y] = ReadRow(rawRows[y]);
            }
            int x = Get<ushort>(Data.X);
            int rawCursorY = (alternate ? 0 : rawHistory) + Get<ushort>(Data.Y);
            int cursorY = hasHidden ? layout.VisibleRowFor(rawCursorY) - offset : rawCursorY - offset;
            bool visible = Get<byte>(Data.Visible) != 0 && cursorY >= 0 && cursorY < height;
            var ranges = layout.CommandRanges(rawRows);
            var foldStates = new Dictionary<Guid, TerminalCommandFoldState>(layout.FoldStates);
            var frame = new VtFrame(rows, offset, history, x, cursorY, visible, alternate)
            {
                RawRows = rawRows,
                CommandRanges = ranges,
                FoldStates = foldStates,
                HighlightedCommandId = highlightedCommand
            };
            Check(ghostty_render_state_clean(state), "render clean");
            return previous = frame;
        }
    }

    private static bool HasAnyFold(IReadOnlyDictionary<Guid, TerminalCommandFoldState> states)
    {
        foreach (var state in states.Values) if (state.IsFolded) return true;
        return false;
    }
}
