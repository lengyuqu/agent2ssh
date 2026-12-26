using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using static Agent2SSHNative.Ghostty;

namespace Agent2SSHNative;

internal static unsafe partial class Ghostty
{
    // Verified against ghostty-vt 1.1.0 headers on win-x64:
    // GhosttyTerminalWriteStop is 40 bytes; GhosttyTerminalSemanticPrompt is 48 bytes;
    // GhosttyPointCoordinate is 8 bytes; every GHOSTTY_ENUM_TYPED is a 4-byte int.
    [StructLayout(LayoutKind.Sequential)]
    internal struct WriteStop
    {
        internal nuint Size;
        internal nuint Consumed;
        internal uint Reached;
        internal int Kind;
        internal int Introducer;
        internal int End;
        internal byte Byte;
    }

    [StructLayout(LayoutKind.Explicit, Size = 8)]
    internal struct PointCoordinate
    {
        [FieldOffset(0)] internal ushort X;
        [FieldOffset(4)] internal uint Y;
    }

    [StructLayout(LayoutKind.Explicit, Size = 48)]
    internal struct SemanticPrompt
    {
        [FieldOffset(0)] internal int Kind;
        [FieldOffset(4)] internal int PromptKind;
        [FieldOffset(8)] internal byte HasExitCode;
        [FieldOffset(12)] internal int ExitCode;
        [FieldOffset(16)] internal nint CommandPtr;
        [FieldOffset(24)] internal nuint CommandLen;
        [FieldOffset(32)] internal nint ErrorPtr;
        [FieldOffset(40)] internal nuint ErrorLen;
    }

    [LibraryImport(Library, EntryPoint = "ghostty_terminal_vt_write_until")]
    internal static partial int ghostty_terminal_vt_write_until(nint vt, byte* data, nuint len, uint boundaries, out WriteStop stop);

    [LibraryImport(Library, EntryPoint = "ghostty_terminal_grid_ref_track")]
    internal static partial int ghostty_terminal_grid_ref_track(nint vt, Point point, out nint tracked);

    [LibraryImport(Library, EntryPoint = "ghostty_tracked_grid_ref_point")]
    internal static partial int ghostty_tracked_grid_ref_point(nint tracked, int tag, out PointCoordinate point);

    [LibraryImport(Library, EntryPoint = "ghostty_tracked_grid_ref_free")]
    internal static partial void ghostty_tracked_grid_ref_free(nint tracked);

    [LibraryImport(Library, EntryPoint = "ghostty_tracked_grid_ref_has_value")]
    internal static partial byte ghostty_tracked_grid_ref_has_value(nint tracked);

    [LibraryImport(Library, EntryPoint = "ghostty_formatter_set")]
    internal static partial int ghostty_formatter_set_int(nint formatter, int key, in int value);

    [LibraryImport(Library, EntryPoint = "ghostty_formatter_set")]
    internal static partial int ghostty_formatter_set_byte(nint formatter, int key, in byte value);

    [LibraryImport(Library, EntryPoint = "ghostty_formatter_set")]
    internal static partial int ghostty_formatter_set_uint(nint formatter, int key, in uint value);
}

/// <summary>Command journal integration and fold state for one VtSession (one PTY).</summary>
internal sealed unsafe partial class VtSession
{
    internal const int OscEndBoundary = 64;
    private readonly HashSet<Guid> foldedCommands = new();
    private Guid? highlightedCommand;

    internal TerminalCommandJournal Commands { get; }

    internal List<TerminalCommandBlockInfo> CommandBlocks => Commands.Summaries(this);
    internal IReadOnlyList<TerminalHistoryEntry> CommandHistory => Commands.History;
    internal bool CanSearchCommandHistory => Commands.AcceptsHistory(this);
    internal string? CommandBlockText(Guid id, int limit = 1_048_576) => Commands.Text(id, this, limit);
    internal int? CommandStartRow(Guid id) => Commands.StartRow(id, this);

    internal void SetCommandHighlight(Guid? id) { lock (handle) highlightedCommand = id; }

    internal void AcceptedUserInput(ReadOnlySpan<byte> data) => Commands.AcceptedInput(data, this);
    internal void NotifyConnectionEnded() => Commands.CloseConnection(this);

    internal void LimitScrollbackLines(nuint lines)
    {
        lock (handle)
            Check(ghostty_terminal_set(Terminal, 29, &lines), "scrollback limit");
    }

    internal bool ToggleCommandFold(Guid id)
    {
        lock (handle)
        {
            var before = ScrollbackLayoutLocked();
            if (!before.FoldStates.TryGetValue(id, out var state))
            {
                if (foldedCommands.Remove(id)) { previous = null; return true; }
                return false;
            }
            int anchorRaw = before.RawRowFor(before.Top);
            var span = FindSpan(before, id);
            bool expanding = state.IsFolded;
            if (expanding) foldedCommands.Remove(id);
            else
            {
                if (!Commands.CanFold(id, this)) return false;
                foldedCommands.Add(id);
            }
            previous = null;
            if (!expanding && before.IsAtBottom)
            {
                ScrollRawLocked(Math.Max(0, before.Total - before.Height));
                return true;
            }
            var after = ScrollbackLayoutLocked();
            int targetRaw = expanding ? anchorRaw : span != null ? Math.Min(anchorRaw, span.FirstRow) : anchorRaw;
            int targetVisible = after.VisibleRowFor(Math.Clamp(targetRaw, 0, Math.Max(0, after.Total - 1)));
            ScrollVisibleRaw(after, targetVisible);
            return true;
        }
    }

    private void ScrollVisibleRaw(TerminalScrollbackLayout layout, int targetVisible)
    {
        if (targetVisible >= layout.Bottom)
            ScrollRawLocked(Math.Max(0, layout.Total - layout.Height));
        else
            ScrollRawLocked(layout.RawRowFor(Math.Clamp(targetVisible, 0, Math.Max(0, layout.Bottom))));
    }

    internal void ExpandAllFolds()
    {
        lock (handle)
        {
            if (foldedCommands.Count == 0) return;
            foldedCommands.Clear();
            previous = null;
            RefreshLayoutOnly();
        }
    }

    internal bool LocateCommandBlock(Guid id)
    {
        lock (handle)
        {
            var row = Commands.StartRow(id, this);
            if (row is not int start) return false;
            var layout = ScrollbackLayoutLocked();
            int visible = layout.VisibleRowFor(start);
            ScrollVisibleRaw(layout, Math.Clamp(visible, 0, layout.Bottom));
            previous = null;
            return true;
        }
    }

    internal bool FoldAllCompleted()
    {
        lock (handle)
        {
            bool any = false;
            foreach (var span in Commands.ScreenSpans(this))
            {
                if (span.LastFoldableRow == null || foldedCommands.Contains(span.Id)) continue;
                if (Commands.CanFold(span.Id, this)) { foldedCommands.Add(span.Id); any = true; }
            }
            if (any)
            {
                previous = null;
                var layout = ScrollbackLayoutLocked();
                ScrollRawLocked(Math.Max(0, layout.Total - layout.Height));
            }
            return any;
        }
    }

    private static TerminalCommandSpan? FindSpan(TerminalScrollbackLayout layout, Guid id)
    {
        foreach (var span in layout.Spans) if (span.Id == id) return span;
        return null;
    }

    internal TerminalScrollbackLayout ScrollbackLayout()
    {
        lock (handle) return ScrollbackLayoutLocked();
    }

    private TerminalScrollbackLayout ScrollbackLayoutLocked()
    {
        var bar = Get<Scrollbar>(Data.Scrollbar);
        int total = checked((int)Math.Max(bar.Total, bar.Length));
        int height = Math.Max(1, (int)bar.Length);
        bool primary = Get<int>(Data.Screen) == 0;
        bool mouseTracking = Get<byte>(Data.MouseTracking) != 0;
        int rawTop = checked((int)bar.Offset);
        int cursorRow = Math.Max(0, total - height) + Get<ushort>(Data.Y);
        var spans = primary ? Commands.ScreenSpans(this) : (List<TerminalCommandSpan>)new List<TerminalCommandSpan>();
        var folded = primary && !mouseTracking ? foldedCommands : (ISet<Guid>)new HashSet<Guid>();
        // cursorRow = 0 while mouse tracking or on the alternate screen keeps every
        // candidate fold paused without losing the user's fold selection.
        return new TerminalScrollbackLayout(total, height, rawTop, spans, folded,
            mouseTracking || !primary ? 0 : cursorRow);
    }

    private void RefreshLayoutOnly() => previous = null;

    private void RemoveInvalidatedFolds(bool all)
    {
        if (foldedCommands.Count == 0) return;
        foreach (Guid id in Commands.InvalidatedFolds(all ? null : foldedCommands, this))
            foldedCommands.Remove(id);
        var alive = new HashSet<Guid>();
        foreach (var block in Commands.Summaries(this)) alive.Add(block.Id);
        foldedCommands.RemoveWhere(id => !alive.Contains(id));
        previous = null;
    }

    private CommandGridAnchor? Track(Point point)
    {
        Check(ghostty_terminal_grid_ref_track(Terminal, point, out nint tracked), "track anchor");
        return tracked == 0 ? null : new CommandGridAnchor(tracked);
    }

    internal object SyncRoot => handle;

    internal T GetData<T>(int key, T value = default) where T : unmanaged
    {
        lock (handle)
        {
            Check(ghostty_terminal_get(Terminal, key, &value), $"terminal data {key}");
            return value;
        }
    }

    internal bool CursorAtPrompt() => GetData<byte>(39) != 0;

    internal CommandGridAnchor? CursorAnchor()
    {
        lock (handle)
        {
            ushort x = Get<ushort>(Data.X);
            uint y = Get<ushort>(Data.Y);
            return Track(new Point { Tag = 0, X = x, Y = y });
        }
    }

    internal CommandGridAnchor? AnchorAt(ushort x, uint y)
    {
        lock (handle) return Track(new Point { Tag = 2, X = x, Y = y });
    }

    internal CommandGridAnchor? RowStartAnchor()
    {
        lock (handle)
        {
            using var cursor = CursorAnchor();
            var point = cursor?.Point();
            return point == null ? null : AnchorAt(0, point.Value.Y);
        }
    }

    internal CommandGridAnchor? CloneAnchor(CommandGridAnchor source)
    {
        ArgumentNullException.ThrowIfNull(source);
        lock (handle)
        {
            var point = source.Point();
            return point == null ? null : AnchorAt(point.Value.X, point.Value.Y);
        }
    }

    internal Ghostty.PointCoordinate? CursorScreenPoint()
    {
        using var cursor = CursorAnchor();
        return cursor?.Point();
    }

    internal bool RowFlagAt(uint rawY, int key)
    {
        lock (handle)
        {
            if (ghostty_terminal_grid_ref(Terminal, new Point { Tag = 2, X = 0, Y = rawY }, out GridRef location) != 0)
                return false;
            if (ghostty_grid_ref_row(location, out ulong row) != 0) return false;
            return ghostty_row_get(row, key, out byte flag) == 0 && flag != 0;
        }
    }

    internal string? FormatScreenRange(Ghostty.PointCoordinate first, Ghostty.PointCoordinate last, int limit, bool unwrap, bool trim)
    {
        byte[]? bytes = FormatScreenBytes(first, last, limit, unwrap, trim, vtEmit: false);
        return bytes == null ? null : Encoding.UTF8.GetString(bytes);
    }

    internal byte[]? FormatScreenBytes(Ghostty.PointCoordinate first, Ghostty.PointCoordinate last,
        int limit, bool unwrap, bool trim, bool vtEmit)
    {
        lock (handle)
        {
            if (limit < 0) return null;
            var a = At(first.X, first.Y, true);
            var b = At(last.X, last.Y, true);
            var selection = new Selection { Start = a, End = b };
            Check(CreateFormatter(0, out nint formatter, Terminal), "formatter");
            try
            {
                int emit = vtEmit ? 1 : 0;
                uint extras = 0;
                byte u = (byte)(unwrap ? 1 : 0), t = (byte)(trim ? 1 : 0);
                if (ghostty_formatter_set_int(formatter, 1, emit) != 0 ||
                    ghostty_formatter_set_uint(formatter, 5, extras) != 0 ||
                    ghostty_formatter_set_byte(formatter, 2, u) != 0 ||
                    ghostty_formatter_set_byte(formatter, 3, t) != 0)
                    return null;
                Check(ghostty_formatter_set(formatter, 4, selection), "formatter selection");
                int status = Format(formatter, null, 0, out nuint needed);
                if (status == 0 && needed == 0) return Array.Empty<byte>();
                if (status != OutOfSpace || needed > (nuint)limit) return null;
                byte[] buffer = new byte[checked((int)needed)];
                nuint written;
                fixed (byte* ptr = buffer)
                    status = Format(formatter, ptr, needed, out written);
                if (status != 0 || written > (nuint)buffer.Length) return null;
                return written == (nuint)buffer.Length ? buffer : buffer.AsSpan(0, (int)written).ToArray();
            }
            finally
            {
                FreeFormatter(formatter);
            }
        }
    }

    /// <summary>Formats a SCREEN-coordinate cell selection while skipping folded body rows.</summary>
    internal string FormatScreenSelectionSkippingFolds(ushort x1, uint y1, ushort x2, uint y2)
    {
        lock (handle)
        {
            var layout = ScrollbackLayoutLocked();
            int firstY = (int)Math.Min(y1, y2), lastY = (int)Math.Max(y1, y2);
            var segments = layout.VisibleSegments(firstY, lastY);
            if (segments.Count == 0) return string.Empty;
            ushort cols = Get<ushort>(Data.Columns, 1);
            var parts = new List<string>();
            foreach (var (startY, endY) in segments)
            {
                ushort sx = startY == firstY ? x1 : (ushort)0;
                ushort ex = endY == lastY ? x2 : (ushort)(cols - 1);
                string? text = FormatScreenRange(new Ghostty.PointCoordinate { X = sx, Y = (uint)startY },
                    new Ghostty.PointCoordinate { X = ex, Y = (uint)endY }, 1_048_576, unwrap: false, trim: true);
                if (!string.IsNullOrEmpty(text)) parts.Add(text);
            }
            return string.Join("\n", parts);
        }
    }
}
