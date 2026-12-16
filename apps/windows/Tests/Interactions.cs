using System.Text;

namespace Agent2SSHNative;

internal static class Interactions
{
    private static void Bytes(string operation, string expected, byte[]? actual)
    {
        if (actual == null) throw new InvalidDataException($"{operation} rejected");
        if (Replay.ByteDiff(Encoding.UTF8.GetBytes(expected), actual) is string diff)
            throw new InvalidDataException($"{operation} {diff}");
    }

    private static void Equal<T>(string operation, T expected, T actual)
    {
        if (!Equals(expected, actual))
            throw new InvalidDataException($"{operation} expected=[{expected}] actual=[{actual}]");
    }

    private static void Modes()
    {
        using var vt = new VtSession(20, 5);
        Bytes("up", "\u001b[A", vt.Key(VtKey.Up));
        Bytes("interrupt", "\u0003", vt.Key(VtKey.C, ctrl: true));
        Bytes("enter", "\r", vt.Key(VtKey.Enter));
        Bytes("tab", "\t", vt.Key(VtKey.Tab));
        Bytes("backspace", "\u007f", vt.Key(VtKey.Backspace));
        Bytes("escape", "\u001b", vt.Key(VtKey.Escape));
        Bytes("focus disabled", "", vt.Focus(true));
        Bytes("mouse disabled", "", vt.LeftButton(true, 25, 30, 10, 20));
        Bytes("enable", "", vt.Feed("\u001b[?1h\u001b[?1004h\u001b[?1000h\u001b[?1006h"u8));
        Bytes("application up", "\u001bOA", vt.Key(VtKey.Up));
        Bytes("focus in", "\u001b[I", vt.Focus(true));
        Bytes("focus out", "\u001b[O", vt.Focus(false));
        Bytes("left down", "\u001b[<0;3;2M", vt.LeftButton(true, 25, 30, 10, 20));
        Bytes("left up", "\u001b[<0;3;2m", vt.LeftButton(false, 25, 30, 10, 20));
        Bytes("disable", "", vt.Feed("\u001b[?1l\u001b[?1004l\u001b[?1000l\u001b[?1006l"u8));
        Bytes("normal up", "\u001b[A", vt.Key(VtKey.Up));
        Bytes("focus disabled", "", vt.Focus(false));
        Bytes("mouse disabled", "", vt.LeftButton(false, 25, 30, 10, 20));
    }

    private static void SelectionAndPaste()
    {
        using var vt = new VtSession(12, 3);
        Bytes("write", "", vt.Feed("a中e\u0301z\r\n12345"u8));
        Equal("wide selection", "中e\u0301", vt.Select(1, 0, 3, 0));
        Equal("linear selection", "z\n123", vt.Select(4, 0, 2, 1));
        Equal("rectangle", "中\n23", vt.Select(1, 0, 2, 1, rectangle: true));
        Bytes("plain", "粘贴", vt.Paste("粘贴"u8));
        Bytes("empty", "", vt.Paste([]));
        Equal("unconfirmed multiline", true, vt.Paste("a\nb"u8) == null);
        Bytes("query before paste", "\u001b[2;6R", vt.Feed("\u001b[6n\u001b[?2004h"u8));
        Bytes("bracketed", "\u001b[200~中\n文\u001b[201~", vt.Paste("中\n文"u8));
        Bytes("query after paste", "\u001b[2;6R", vt.Feed("\u001b[?2004l\u001b[6n"u8));
        Bytes("plain again", "a", vt.Paste("a"u8));
        Bytes("resize", "", vt.Resize(18, 5, 10, 20));
        var grid = vt.Snapshot();
        Equal("new grid", (18, 5), (grid.Rows[0].Cells.Length, grid.Rows.Length));
        Equal("fresh selection", "中e\u0301", vt.Select(1, 0, 3, 0));
    }

    private static void Disposed(Action operation)
    {
        try { operation(); }
        catch (ObjectDisposedException) { return; }
        throw new InvalidOperationException("Disposed session accepted an operation");
    }

    private static void Lifetime()
    {
        using var first = new VtSession(8, 3);
        byte[] saved = first.Feed("A\u001b[6n"u8);
        var screen = first.Snapshot();
        for (int i = 0; i < 100; i++)
        {
            using var other = new VtSession(8, 3);
            Bytes("partial", "", other.Feed("中\u001b["u8));
            if (i % 10 == 0)
            {
                GC.Collect();
                GC.WaitForPendingFinalizers();
            }
            Bytes("interleaved", "\u001b[1;2R", first.Feed("\u001b[6n"u8));
            Bytes("resumed", "\u001b[1;3R", other.Feed("6n"u8));
            Bytes("paste", "好", other.Paste("好"u8));
            other.Dispose();
            Disposed(() => other.Feed("\u001b[6n"u8));
            Disposed(() => other.Paste("x"u8));
            Disposed(() => other.Snapshot());
            Disposed(() => other.Key(VtKey.Enter));
        }
        Bytes("mutate", "\u001b[2;1R", first.Feed("\u001b[2J\u001b[2;1H\u001b[6n"u8));
        Bytes("owned reply", "\u001b[1;2R", saved);
        Equal("owned snapshot", "A", screen.Rows[0].Cells[0].Text);
    }

    private static void Viewport()
    {
        using var vt = new VtSession(8, 3);
        vt.Feed("a\r\nb\r\nc"u8);
        var initial = vt.Frame();
        var clean = vt.Frame();
        Equal("reuse clean rows", true, ReferenceEquals(clean.Rows[1], initial.Rows[1]));
        vt.Feed("d"u8);
        var skipped = vt.Frame();
        vt.Feed("\u001b[1;1HX"u8);
        var latest = vt.Frame();
        Equal("retained change", "d", latest.Rows[2][1].Text);
        Equal("last change", "X", latest.Rows[0][0].Text);
        Equal("old frame intact", "a", skipped.Rows[0][0].Text);
        vt.Feed("\u001b[3;1H\r\n中\r\nend"u8);
        var bottom = vt.Frame();
        Equal("bottom", (2, 2, 2), (bottom.Offset, bottom.History, bottom.Y));
        vt.ScrollTo(0);
        var top = vt.Frame();
        Equal("historical viewport", ("X", false), (top.Rows[0][0].Text, top.Visible));
        Equal("history selection", "X\nb", vt.SelectScreen(0, 0, 0, 1));
        vt.ScrollTo(bottom.History);
        Equal("wide selection", "中", vt.SelectScreen(0, 3, 1, 3));
        vt.Feed("\u001b[?1049h\u001b[Halt"u8);
        Equal("alternate frame", true, vt.Frame().Alternate);
        vt.Feed("\u001b[?1049l"u8);
        Equal("restored", "e", vt.Frame().Rows[2][0].Text);
        vt.Resize(12, 5, 12, 24);
        var resized = vt.Frame(true);
        Equal("resized frame", (12, 5), (resized.Columns, resized.Rows.Length));
        Console.WriteLine("PASS dirty frames, history, selection, alternate screen and resize");
    }

    internal static void Verify()
    {
        Viewport();
        Modes();
        Console.WriteLine("PASS keys, mouse and focus mode transitions");
        SelectionAndPaste();
        Console.WriteLine("PASS selection, paste, replies and resize");
        Lifetime();
        Console.WriteLine("PASS 100 session lifetimes, disposal, forced GC and isolation");
    }
}
