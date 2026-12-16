using System;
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
}

internal sealed unsafe partial class VtSession
{
    private VtFrame? previous;

    internal void ScrollTo(int row)
    {
        lock (handle)
        {
            Check(ghostty_terminal_scroll_viewport(Terminal, new Scroll { Tag = 3, Value = Math.Max(row, 0) }), "scroll");
        }
    }

    internal string SelectScreen(ushort x1, uint y1, ushort x2, uint y2)
    {
        lock (handle)
            return FormatText(new Selection { Start = At(x1, y1, true), End = At(x2, y2, true) });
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
            int offset = checked((int)bar.Offset);
            int history = checked((int)(bar.Total - bar.Length));
            ushort height = Get<ushort>(Data.Rows), width = Get<ushort>(Data.Columns);
            bool alternate = Get<int>(Data.Screen) == 1;
            VtCell[] ReadRow(ushort y)
            {
                var cells = new VtCell[width];
                for (ushort x = 0; x < width; x++)
                    cells[x] = ReadCell(At(x, (uint)(offset + y), true));
                return cells;
            }

            VtCell[][] rows;
            if (force || previous == null || previous.Columns != width || previous.Rows.Length != height ||
                previous.Offset != offset || previous.Alternate != alternate)
            {
                rows = new VtCell[height][];
                for (ushort y = 0; y < height; y++) rows[y] = ReadRow(y);
            }
            else
            {
                rows = (VtCell[][])previous.Rows.Clone();
                nint iterator = handle.Iterator;
                Check(ghostty_render_state_get(state, 4, &iterator), "render rows");
                while (ghostty_render_state_row_iterator_next_dirty(iterator, out ushort y) != 0)
                    rows[y] = ReadRow(y);
            }
            int x = Get<ushort>(Data.X);
            int cursorY = history + Get<ushort>(Data.Y) - offset;
            bool visible = Get<byte>(Data.Visible) != 0 && cursorY >= 0 && cursorY < height;
            var frame = new VtFrame(rows, offset, history, x, cursorY, visible, alternate);
            Check(ghostty_render_state_clean(state), "render clean");
            return previous = frame;
        }
    }
}
