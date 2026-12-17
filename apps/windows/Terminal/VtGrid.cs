using System;
using System.Runtime.InteropServices;
using System.Text;
using static Agent2SSHNative.Ghostty;

namespace Agent2SSHNative;

internal enum CellWidth { Narrow, Wide, Tail, Head }
internal readonly record struct VtStyle(string? Foreground = null, string? Background = null,
    string? Underline = null, ushort Flags = 0);
internal readonly record struct VtCell(string Text, CellWidth Width = CellWidth.Narrow, VtStyle Style = default);
internal sealed record VtRow(VtCell[] Cells, bool Wrap, bool Continuation);
internal sealed record VtScreen(int X, int Y, bool PendingWrap, bool Visible, bool Alternate,
    string Title, int History, VtRow[] Rows);

internal static unsafe partial class Ghostty
{
    // win-x64 layout from vt/{point,grid_ref,selection,style,types}.h.
    [StructLayout(LayoutKind.Explicit, Size = 24)]
    internal struct Point
    {
        [FieldOffset(0)] internal int Tag;
        [FieldOffset(8)] internal ushort X;
        [FieldOffset(12)] internal uint Y;
    }
    internal struct GridRef { internal nint Node; internal ushort X, Y; }
    internal struct Selection { internal GridRef Start, End; internal byte Rectangle; }
    internal struct Utf8 { internal byte* Ptr; internal nuint Length; }
    internal struct Color
    {
        internal byte Tag, R, G, B;
        internal readonly string? Decode() => Tag switch
        {
            0 => null,
            1 => $"index:{R}",
            2 => $"#{R:X2}{G:X2}{B:X2}",
            _ => throw new InvalidOperationException($"Ghostty color tag {Tag}")
        };
    }
    internal struct Style { internal Color Fg, Bg, Underline; internal ushort Flags, Reserved; }

    [LibraryImport(Library)] internal static partial int ghostty_terminal_grid_ref(nint vt, Point point, out GridRef location);
    [LibraryImport(Library)] internal static partial int ghostty_grid_ref_cell(in GridRef location, out ulong cell);
    [LibraryImport(Library)] internal static partial int ghostty_grid_ref_row(in GridRef location, out ulong row);
    [LibraryImport(Library)] internal static partial int ghostty_row_get(ulong row, int key, out byte value);
    [LibraryImport(Library)] internal static partial int ghostty_cell_get(ulong cell, int key, out CellWidth width);
    [LibraryImport(Library)] internal static partial int ghostty_grid_ref_style(in GridRef location, out Style style);
    [LibraryImport(Library)] internal static partial int ghostty_grid_ref_graphemes(in GridRef location, uint* buf, nuint capacity, out nuint count);
    [LibraryImport(Library)] internal static partial int ghostty_formatter_set(nint formatter, int key, in Selection selection);
}

internal sealed unsafe partial class VtSession
{
    private enum Data
    {
        Columns = 1, Rows, X, Y, PendingWrap, Screen, Visible,
        Scrollbar = 9, MouseTracking = 11, Title = 12, WorkingDirectory = 13, History = 15, ProcessingError = 33, Mode = 37
    }

    private T Get<T>(Data key, T value = default) where T : unmanaged
    {
        Check(ghostty_terminal_get(Terminal, (int)key, &value), key.ToString());
        return value;
    }

    internal bool MouseTracking { get { lock (handle) return Get<byte>(Data.MouseTracking) != 0; } }

    internal string? WorkingDirectory()
    {
        lock (handle)
        {
            var path = Get<Utf8>(Data.WorkingDirectory);
            return path.Length is > 0 and <= 8192 ? Encoding.UTF8.GetString(path.Ptr, (int)path.Length) : null;
        }
    }

    private GridRef At(ushort x, uint y, bool includeHistory = false)
    {
        var point = new Point { Tag = includeHistory ? 2 : 0, X = x, Y = y };
        Check(ghostty_terminal_grid_ref(Terminal, point, out GridRef location), "grid_ref");
        return location;
    }

    private static VtCell ReadCell(GridRef location)
    {
        Check(ghostty_grid_ref_cell(location, out ulong cell), "cell");
        Check(ghostty_cell_get(cell, 3, out CellWidth width), "width");
        Check(ghostty_grid_ref_style(location, out Style style), "style");
        Span<uint> points = stackalloc uint[8];
        int status;
        nuint count;
        fixed (uint* p = points)
            status = ghostty_grid_ref_graphemes(location, p, (nuint)points.Length, out count);
        if (status == OutOfSpace)
        {
            points = new uint[checked((int)count)];
            fixed (uint* p = points)
                status = ghostty_grid_ref_graphemes(location, p, (nuint)points.Length, out count);
        }
        Check(status, "graphemes");
        var text = new StringBuilder();
        foreach (uint codepoint in points[..(int)count])
            text.Append(char.ConvertFromUtf32((int)codepoint));
        return new(text.ToString(), width, new(style.Fg.Decode(), style.Bg.Decode(), style.Underline.Decode(), style.Flags));
    }

    // Full history + active grid for offline verification. Never retain page
    // pointers or expose the borrowed OSC title beyond this critical section.
    internal VtScreen Snapshot()
    {
        lock (handle)
        {
            if (Get<byte>(Data.ProcessingError) != 0)
                throw new InvalidOperationException("Ghostty reported a VT processing error");
            ushort cols = Get<ushort>(Data.Columns);
            int history = checked((int)Get<nuint>(Data.History));
            var rows = new VtRow[checked(history + Get<ushort>(Data.Rows))];
            for (uint y = 0; y < rows.Length; y++)
            {
                Check(ghostty_grid_ref_row(At(0, y, true), out ulong row), "row");
                Check(ghostty_row_get(row, 1, out byte wrap), "wrap");
                Check(ghostty_row_get(row, 2, out byte continuation), "continuation");
                var cells = new VtCell[cols];
                for (ushort x = 0; x < cols; x++)
                    cells[x] = ReadCell(At(x, y, true));
                rows[y] = new(cells, wrap != 0, continuation != 0);
            }
            Utf8 title = Get<Utf8>(Data.Title);
            string name = Encoding.UTF8.GetString(title.Ptr, checked((int)title.Length));
            return new(Get<ushort>(Data.X), Get<ushort>(Data.Y), Get<byte>(Data.PendingWrap) != 0,
                Get<byte>(Data.Visible) != 0, Get<int>(Data.Screen) == 1, name, history, rows);
        }
    }

    internal string Text() { lock (handle) return FormatText(null); }

    internal string Select(ushort x1, ushort y1, ushort x2, ushort y2, bool rectangle = false)
    {
        lock (handle)
            return FormatText(new Selection { Start = At(x1, y1), End = At(x2, y2), Rectangle = (byte)(rectangle ? 1 : 0) });
    }

    private string FormatText(Selection? range)
    {
        Check(CreateFormatter(0, out nint formatter, Terminal), "创建屏幕读取器");
        try
        {
            if (range is Selection selection)
                Check(ghostty_formatter_set(formatter, 4, selection), "selection");
            int status = Format(formatter, null, 0, out nuint needed);
            if (status != OutOfSpace) Check(status, "查询屏幕大小");
            if (needed == 0) return string.Empty;
            byte[] buffer = new byte[checked((int)needed)];
            nuint written;
            fixed (byte* bytes = buffer)
                Check(Format(formatter, bytes, needed, out written), "读取屏幕");
            return Encoding.UTF8.GetString(buffer.AsSpan(0, checked((int)written)));
        }
        finally
        {
            FreeFormatter(formatter);
        }
    }
}
