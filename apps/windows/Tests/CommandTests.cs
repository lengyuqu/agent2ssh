using System.Text;
using Agent2SSHNative;

internal static class CommandTests
{
    private static int assertions;

    private static void Assert(bool condition, string message)
    {
        assertions++;
        if (!condition) throw new InvalidOperationException("Command test failed: " + message);
    }

    private static void Equal<T>(T expected, T actual, string message) =>
        Assert(EqualityComparer<T>.Default.Equals(expected, actual), $"{message} (expected {expected}, got {actual})");

    private static void FeedUtf8(VtSession vt, string text) => vt.Feed(Encoding.UTF8.GetBytes(text));

    private static void Accepted(VtSession vt, string text) => vt.AcceptedUserInput(Encoding.UTF8.GetBytes(text));
    private static void Accepted(VtSession vt, byte[] bytes) => vt.AcceptedUserInput(bytes);

    private const string A = "\u001b]133;A\u0007";
    private const string B = "\u001b]133;B\u0007";
    private const string C = "\u001b]133;C\u0007";
    private const string CCmd = "\u001b]133;C;";
    private const string BEL = "\u0007";

    // Assumes the shell's prompt (A + prompt + B) is already on screen, as in an interactive session.
    private static void OscCommand(VtSession vt, string prompt, string command, string output, int? exitCode, string terminator = "\u0007")
    {
        Accepted(vt, command);
        Accepted(vt, "\r");
        string c = command.Length > 0 ? CCmd + PercentEncode(command) + terminator : C;
        // Real shell echoes the command at the prompt row, then PS0 emits C, then output and D.
        FeedUtf8(vt, command + "\r\n" + c + output);
        FeedUtf8(vt, "\u001b]133;D" + (exitCode.HasValue ? ";" + exitCode.Value : string.Empty) + terminator);
        FeedUtf8(vt, A + prompt + B);
    }

    private static int vtFoldCount(VtSession vt) => vt.Frame(true).FoldStates?.Values.Count(s => s.IsFolded) ?? 0;
    private static bool IsFolded(VtSession vt, Guid id) =>
        vt.Frame(true).FoldStates is { } states && states.TryGetValue(id, out var state) && state.IsFolded;

    private static string PercentEncode(string text)
    {
        var sb = new StringBuilder();
        foreach (byte b in Encoding.UTF8.GetBytes(text))
        {
            if ((b >= (byte)'a' && b <= (byte)'z') || (b >= (byte)'A' && b <= (byte)'Z') ||
                (b >= (byte)'0' && b <= (byte)'9') || b == (byte)' ' || b == (byte)'-')
                sb.Append(b == (byte)' ' ? "+" : ((char)b).ToString());
            else sb.Append('%').Append(b.ToString("X2"));
        }
        return sb.ToString();
    }

    internal static void Verify()
    {
        int start = assertions;
        OscFullSequence();
        OscFragmentationAndGluing();
        PlainBashFallback();
        UnknownExitCodes();
        NonZeroExitCode();
        CjkAndWideCharacters();
        LongOutputAndHistoryLimits();
        IndependentPtys();
        ReconnectIsolationAndDisconnect();
        FoldCoordinatesSelectionAndReflow();
        ShortcutRoutingImeAltScreenAndPassword();
        RedactionFailuresAndLateReplies();
        HistoryInsertionSafety();
        Console.WriteLine($"PASS F20/F21 commands: {assertions - start} assertions across 13 groups (OSC 133, inferred fallback, real VT grid/scrollback/fold, isolation, redaction)");
    }

    private static void OscFullSequence()
    {
        using var vt = new VtSession(80, 12);
        FeedUtf8(vt, A + "yuqu@host:~$ " + B);
        Equal(40, System.Runtime.InteropServices.Marshal.SizeOf<Ghostty.WriteStop>(), "WriteStop ABI size");
        Equal(48, System.Runtime.InteropServices.Marshal.SizeOf<Ghostty.SemanticPrompt>(), "SemanticPrompt ABI size");
        Equal(8, System.Runtime.InteropServices.Marshal.SizeOf<Ghostty.PointCoordinate>(), "PointCoordinate ABI size");

        OscCommand(vt, "yuqu@host:~$ ", "echo hello", "hello\r\n", 0);
        OscCommand(vt, "yuqu@host:~$ ", "printf '世界'", "世界", 0);

        var blocks = vt.CommandBlocks;
        Equal(2, blocks.Count, "two OSC blocks");
        Assert(blocks.All(b => b.Origin == TerminalCommandOrigin.Shell), "origin is shell");
        Assert(blocks.All(b => b.ExitCode == 0 && b.State == TerminalCommandState.Finished), "real exit code 0");
        Equal("echo hello", blocks[0].Command, "first command text decoded from OSC C");
        Equal("printf '世界'", blocks[1].Command, "percent-encoded UTF-8 command decoded");
        Assert(blocks[0].CanFold && blocks[0].CanLocate, "completed block can fold and locate");

        string? text0 = vt.CommandBlockText(blocks[0].Id);
        Assert(text0 != null && text0.Contains("hello", StringComparison.Ordinal), "block text includes output");
        Assert(vt.CommandHistory.Count == 2 && vt.CommandHistory[0].Text == "printf '世界'", "history newest first");
        Assert(vt.CanSearchCommandHistory, "armed prompt accepts history search");
    }

    private static void OscFragmentationAndGluing()
    {
        // Byte-by-byte feed including UTF-8 splits and split ST terminators (ESC then backslash).
        using var vt = new VtSession(80, 10);
        string whole =
            "\u001b]133;BEL" == "" ? "" : // keep literal clarity below
            "\u001b]133;A\u001b\\" + "root@srv# " + "\u001b]133;B\u001b\\";
        byte[] bytes = Encoding.UTF8.GetBytes(whole);
        foreach (byte b in bytes) vt.Feed(new[] { b });
        Assert(vt.CanSearchCommandHistory, "fragmented ST prompt armed history");

        Accepted(vt, "echo ");
        byte[] cjk = Encoding.UTF8.GetBytes("中文命令");
        foreach (byte b in cjk) Accepted(vt, new[] { b });
        Accepted(vt, "\r");
        byte[] outputSeq = Encoding.UTF8.GetBytes("\u001b]133;C;echo%20%E4%B8%AD%E6%96%87%E5%91%BD%E4%BB%A4\u001b\\\r\n中文输出🚀\r\n\u001b]133;D;7\u001b\\\u001b]133;A\u001b\\root@srv# \u001b]133;B\u001b\\");
        // Glued chunk with split UTF-8 across every boundary and ST ending.
        for (int i = 0; i < outputSeq.Length; i += 3)
        {
            int take = Math.Min(3, outputSeq.Length - i);
            vt.Feed(outputSeq.AsSpan(i, take));
        }
        var blocks = vt.CommandBlocks;
        Equal(1, blocks.Count, "fragmented/glued sequence yields one block");
        Equal("echo 中文命令", blocks[0].Command, "fragmented UTF-8 command preserved");
        Equal(7, blocks[0].ExitCode, "fragmented exit code 7");
        Assert(blocks[0].CanFold, "fragmented block foldable");
    }

    private static void PlainBashFallback()
    {
        using var vt = new VtSession(80, 10);
        FeedUtf8(vt, "user@ubuntu:~/repo$ ");
        Assert(vt.CanSearchCommandHistory, "plain bash prompt recognized");

        Accepted(vt, "git status");
        Accepted(vt, "\r");
        // Command echo arrives in two chunks, then output without OSC.
        FeedUtf8(vt, "git status\r\nOn branch main\r\nnothing to commit\r\n");
        Assert(!vt.CanSearchCommandHistory, "not at prompt while output running");
        FeedUtf8(vt, "user@ubuntu:~/repo$ ");
        var blocks = vt.CommandBlocks;
        Equal(1, blocks.Count, "inferred bash block created");
        Equal(TerminalCommandOrigin.Inferred, blocks[0].Origin, "source labeled inferred");
        Equal("git status", blocks[0].Command, "command from input estimate");
        Equal(null, blocks[0].ExitCode, "inferred prompt never invents exit code");
        Equal(TerminalCommandState.PromptReturned, blocks[0].State, "prompt return state distinct from finished");

        // Generic prompt split across messages ("poc" then "> ") advances input anchor.
        using var vt2 = new VtSession(80, 10);
        FeedUtf8(vt2, "poc");
        FeedUtf8(vt2, "> ");
        Accepted(vt2, "build");
        Accepted(vt2, "\r");
        FeedUtf8(vt2, "build\r\nok\r\npoc> ");
        var b2 = vt2.CommandBlocks;
        Equal(1, b2.Count, "split generic prompt tracked");
        Equal("build", b2[0].Command, "split prompt input text");

        // No-trailing-newline command output followed by prompt on same line.
        using var vt3 = new VtSession(80, 10);
        FeedUtf8(vt3, "me@box$ ");
        Accepted(vt3, "printf hi");
        Accepted(vt3, "\r");
        FeedUtf8(vt3, "printf hi\r\nhime@box$ ");
        var b3 = vt3.CommandBlocks;
        Equal(1, b3.Count, "no-trailing-newline block closed by prompt on same row");
        Equal("printf hi", b3[0].Command, "no-trailing-newline command retained");
        Assert(b3[0].ExitCode == null, "no-trailing-newline exit code unknown");
    }

    private static void UnknownExitCodes()
    {
        using var vt = new VtSession(80, 10);
        OscCommand(vt, "$ ", "echo a", "a\r\n", null);
        Equal(1, vt.CommandBlocks.Count, "OSC without D exit code still closes block");
        Equal(null, vt.CommandBlocks[0].ExitCode, "OSC D without exit code keeps null");

        using var plain = new VtSession(80, 10);
        FeedUtf8(plain, "$ ");
        Accepted(plain, "false");
        Accepted(plain, "\r");
        FeedUtf8(plain, "false\r\n$ ");
        Equal(null, plain.CommandBlocks[0].ExitCode, "prompt return is not exit code 0");
    }

    private static void NonZeroExitCode()
    {
        using var vt = new VtSession(80, 10);
        FeedUtf8(vt, A + "bash$ " + B);
        foreach (int code in new[] { 1, 2, 42, 127, 255 })
            OscCommand(vt, "bash$ ", $"exit {code}", string.Empty, code);
        var blocks = vt.CommandBlocks;
        Equal(5, blocks.Count, "five non-zero blocks");
        for (int i = 0; i < 5; i++) Equal(i == 0 ? 1 : new[] { 1, 2, 42, 127, 255 }[i], blocks[i].ExitCode, "exact non-zero exit code");
    }

    private static void CjkAndWideCharacters()
    {
        using var vt = new VtSession(24, 8);
        FeedUtf8(vt, A + "端$ " + B);
        OscCommand(vt, "端$ ", "echo 中文宽字符🚀测试", "第一行中文🚀\r\n第二行宽字符输出\r\n第三行\r\n", 0);
        OscCommand(vt, "端$ ", "echo 第二", "短\r\n", 0);
        var blocks = vt.CommandBlocks;
        Equal(2, blocks.Count, "CJK blocks");
        Equal("echo 中文宽字符🚀测试", blocks[0].Command, "CJK command preserved");
        Assert(vt.ToggleCommandFold(blocks[0].Id), "CJK fold toggled");
        var frame = vt.Frame(true);
        // Folded body lines must not appear in any displayed row.
        string visible = string.Join("\n", frame.Rows.Select(r => string.Concat(r.Where(c => c.Width != CellWidth.Tail).Select(c => c.Text))));
        Assert(!visible.Contains("第二行宽字符输出"), "folded CJK body removed from real grid display");
        Assert(visible.Contains("端$ "), "prompt row preserved");
        Assert(vt.ToggleCommandFold(blocks[0].Id), "CJK unfold toggled");
        frame = vt.Frame(true);
        visible = string.Join("\n", frame.Rows.Select(r => string.Concat(r.Where(c => c.Width != CellWidth.Tail).Select(c => c.Text))));
        Assert(visible.Contains("第二行宽字符输出"), "unfold restores CJK body");
    }

    private static void LongOutputAndHistoryLimits()
    {
        using var vt = new VtSession(40, 8);
        vt.LimitScrollbackLines(40);
        FeedUtf8(vt, A + "$ " + B);
        OscCommand(vt, "$ ", "seq 1 20", string.Join("\r\n", Enumerable.Range(1, 20)) + "\r\n", 0);
        var firstId = vt.CommandBlocks[0].Id;
        Assert(vt.ToggleCommandFold(firstId), "block folded before eviction");

        // Push far beyond page-list granularity so the oldest tracked grid anchors are evicted.
        for (int i = 0; i < 30; i++)
            OscCommand(vt, "$ ", $"fill {i}", string.Join("\r\n", Enumerable.Range(0, 60).Select(n => $"line {i}-{n}")) + "\r\n", 0);

        var blocks = vt.CommandBlocks;
        Assert(blocks.All(b => b.Command != null), "remaining blocks valid");
        Assert(!blocks.Any(b => b.Id == firstId), "evicted anchor removed oldest block");
        Assert(vt.CommandHistory.Count <= 200, "history within limit after eviction");
        var frame = vt.Frame(true);
        Assert(frame.Rows.Length == 8, "grid intact after anchor eviction");

        // Block and history caps (200) and dedup on an independent session.
        using var many = new VtSession(80, 8);
        FeedUtf8(many, "$ ");
        for (int i = 0; i < 215; i++)
        {
            string cmd = i == 214 ? "cmd_10" : $"cmd_{i}";
            Accepted(many, cmd);
            Accepted(many, "\r");
            FeedUtf8(many, cmd + "\r\nok\r\n$ ");
        }
        var infos = many.CommandBlocks;
        Assert(infos.Count <= 200, "block list capped at 200");
        var hist = many.CommandHistory;
        Equal(200, hist.Count, "history capped at 200");
        Equal(200, hist.Select(h => h.Text).Distinct().Count(), "history deduplicated");
        Equal("cmd_10", hist[0].Text, "most recent duplicate moved to front");
    }

    private static void IndependentPtys()
    {
        using var a = new VtSession(80, 10);
        using var b = new VtSession(80, 10);
        FeedUtf8(a, A + "a$ " + B);
        FeedUtf8(b, A + "b$ " + B);
        OscCommand(a, "a$ ", "alpha", "alpha out\r\n", 11);
        OscCommand(b, "b$ ", "beta", "beta out\r\n", 22);
        Assert(a.Commands.OwnerId != b.Commands.OwnerId, "distinct session owner ids");
        Assert(a.CommandBlocks.All(x => x.OwnerId == a.Commands.OwnerId), "block owner matches session A");
        Assert(a.CommandHistory.Single().Text == "alpha" && b.CommandHistory.Single().Text == "beta", "histories do not cross");
        Equal(11, a.CommandBlocks[0].ExitCode, "A exit code");
        Equal(22, b.CommandBlocks[0].ExitCode, "B exit code");
        Assert(a.ToggleCommandFold(a.CommandBlocks[0].Id), "fold in A");
        Assert(!b.CommandBlocks[0].Id.Equals(a.CommandBlocks[0].Id), "block ids unique across sessions");
        Assert(b.CommandBlocks[0].Id != a.CommandBlocks[0].Id, "B block id distinct from A");
        Assert(vtHasExpandedOutput(b, "beta out"), "B still displays its output row");
    }

    private static bool vtHasExpandedOutput(VtSession vt, string needle)
    {
        string all = string.Join("\n", vt.Frame(true).Rows.Select(r => string.Concat(r.Select(c => c.Text))));
        return all.Contains(needle, StringComparison.Ordinal);
    }

    private static void ReconnectIsolationAndDisconnect()
    {
        var oldSession = new VtSession(80, 10);
        OscCommand(oldSession, "remote$ ", "sleep 100", "", null); // OSC D missing: active running
        // Start a running command without D:
        using var running = new VtSession(80, 10);
        FeedUtf8(running, A + "remote$ " + B);
        Accepted(running, "sleep 100");
        Accepted(running, "\r");
        FeedUtf8(running, C + "\r\npartial output\r\n");
        Assert(!running.CanSearchCommandHistory, "running command not at prompt");
        running.NotifyConnectionEnded();
        var b = running.CommandBlocks.Single();
        Equal(TerminalCommandState.ConnectionEnded, b.State, "disconnect marks block connection-ended");
        Assert(running.CommandHistory.Count == 1, "disconnect preserves in-session history");
        Assert(!running.CanSearchCommandHistory, "disconnect disallows history insertion");
        running.Dispose();
        oldSession.Dispose();

        // A reconnect creates a brand-new VtSession with its own journal and OwnerId.
        using var reconnected = new VtSession(80, 10);
        FeedUtf8(reconnected, "remote$ ");
        Assert(reconnected.CommandBlocks.Count == 0 && reconnected.CommandHistory.Count == 0, "reconnected session starts empty");
        Assert(reconnected.Commands.OwnerId != Guid.Empty, "reconnected owner id assigned");
    }

    private static void FoldCoordinatesSelectionAndReflow()
    {
        using var vt = new VtSession(50, 8);
        FeedUtf8(vt, A + "sh$ " + B);
        for (int i = 1; i <= 4; i++)
            OscCommand(vt, "sh$ ", $"cmd-{i}", $"body-{i}-a\r\nbody-{i}-b\r\nbody-{i}-c\r\n", i == 2 ? 3 : 0);

        var blocks = vt.CommandBlocks;
        Equal(4, blocks.Count, "4 blocks for multi-fold");
        Assert(vt.ToggleCommandFold(blocks[0].Id), "fold block 0");
        Assert(vt.ToggleCommandFold(blocks[2].Id), "fold block 2");

        var frame = vt.Frame(true);
        string screenText = string.Join("\n", frame.Rows.Select(r => string.Concat(r.Select(c => c.Text))));
        Assert(screenText.Contains("body-2-c"), "unfolded block 1 body visible in bottom viewport");

        // Locate folded block 0's header on screen: header row stays visible, its body stays hidden.
        Assert(vt.LocateCommandBlock(blocks[0].Id), "locate folded block 0");
        frame = vt.Frame(true);
        screenText = string.Join("\n", frame.Rows.Select(r => string.Concat(r.Select(c => c.Text))));
        Assert(screenText.Contains("cmd-1"), "command line 1 retained as header");
        Assert(!screenText.Contains("body-1-a") && !screenText.Contains("body-1-b"), "fold 1 body hidden in real grid frame");
        Assert(vt.LocateCommandBlock(blocks[2].Id), "locate folded block 2");
        screenText = string.Join("\n", vt.Frame(true).Rows.Select(r => string.Concat(r.Select(c => c.Text))));
        Assert(screenText.Contains("cmd-3"), "command line 3 retained as header");
        Assert(!screenText.Contains("body-3-b"), "fold 3 body hidden");
        vt.ScrollToVisible(1000); // back to live bottom
        frame = vt.Frame(true);
        Assert(frame.Offset == frame.History, "at-bottom stays at visible bottom after folding");
        Assert(frame.FoldStates != null && frame.FoldStates[blocks[0].Id].IsFolded && !frame.FoldStates[blocks[1].Id].IsFolded, "independent fold states");

        // Locate block 3 (folded header) -> header row visible on screen, click/expand mapping works.
        Assert(vt.LocateCommandBlock(blocks[2].Id), "locate folded block");
        Assert(vt.CommandStartRow(blocks[2].Id) is int rawRow && rawRow > 0, "raw start row valid");
        Assert(vt.ToggleCommandFold(blocks[2].Id), "expand block 3");
        Assert(vtHasExpandedOutput(vt, "body-3-b"), "body 3 restored after expand");

        // Selection across hidden rows skips folded body and never includes hidden lines (block 0 stays folded).
        Assert(vt.Frame(true).FoldStates![blocks[0].Id].IsFolded, "block 0 still folded before selection test");
        int totalRows = checked((int)vt.GetData<nuint>(15)) + (int)vt.GetData<ushort>(2);
        string selected = vt.SelectScreen(0, 0, 49, (uint)Math.Max(0, totalRows - 1));
        Assert(!selected.Contains("body-1-a"), "selection copy skips folded body lines");
        Assert(selected.Contains("body-2-a"), "selection copy keeps visible lines");

        // Resize / reflow keeps tracked anchors attached to their commands.
        vt.ExpandAllFolds();
        vt.Resize(36, 10, 10, 20);
        var reflowed = vt.CommandBlocks;
        Equal(4, reflowed.Count, "blocks survive resize reflow");
        Assert(reflowed.All(b => b.CanLocate), "anchors still locate after reflow");
        Assert(vt.ToggleCommandFold(reflowed[0].Id), "fold after resize");

        // Overwrite watched active-screen rows: fingerprint mismatch must auto-expand.
        using var repaint = new VtSession(60, 8);
        FeedUtf8(repaint, A + "$ " + B);
        OscCommand(repaint, "$ ", "watch", "line1\r\nline2\r\nline3\r\n", 0);
        var target = repaint.CommandBlocks.Single();
        Assert(repaint.ToggleCommandFold(target.Id), "watch block folded");
        // Repaint the rows that were folded via cursor movement + erase + rewrite.
        FeedUtf8(repaint, "\u001b[2A\u001b[G\u001b[KREPAINTED-1\r\n\u001b[KREPAINTED-2\r\n\u001b[KREPAINTED-3");
        Assert(!IsFolded(repaint, target.Id), "overwritten fold auto-expanded, never folding wrong command");

        // Alternate screen and mouse tracking pause folds without losing underlying VT state.
        using var alt = new VtSession(50, 8);
        FeedUtf8(alt, A + "$ " + B);
        OscCommand(alt, "$ ", "keep", "keep-body-1\r\nkeep-body-2\r\n", 0);
        var keepId = alt.CommandBlocks.Single().Id;
        Assert(alt.ToggleCommandFold(keepId), "fold before alt screen");
        FeedUtf8(alt, "\u001b[?1049h\u001b[Halternate app\r\n");
        Assert(vtFoldCount(alt) == 0, "folds paused on alternate screen");
        FeedUtf8(alt, "\u001b[?1049l");
        Assert(IsFolded(alt, keepId), "folds restored on return to primary screen");
        FeedUtf8(alt, "\u001b[?1000h");
        Assert(!IsFolded(alt, keepId), "folds paused during mouse tracking");
        FeedUtf8(alt, "\u001b[?1000l");
        Assert(IsFolded(alt, keepId), "folds restored after mouse tracking off");

        // RIS full reset clears anchors cleanly.
        FeedUtf8(alt, "\u001bc");
        Equal(0, alt.CommandBlocks.Count, "RIS reset clears command blocks");
        Equal(0, alt.CommandHistory.Count, "RIS reset clears journal history");
    }

    private static void ShortcutRoutingImeAltScreenAndPassword()
    {
        foreach (var route in new[]
        {
            CommandShortcutPolicy.RouteCtrlR(composing: true, isPrimaryScreen: true, historyReady: true, mouseTracking: false, focused: true, active: true, acceptInput: true),
            CommandShortcutPolicy.RouteCtrlR(composing: false, isPrimaryScreen: false, historyReady: false, mouseTracking: false, focused: true, active: true, acceptInput: true),
            CommandShortcutPolicy.RouteCtrlR(composing: false, isPrimaryScreen: true, historyReady: false, mouseTracking: false, focused: true, active: true, acceptInput: true),
            CommandShortcutPolicy.RouteCtrlR(composing: false, isPrimaryScreen: true, historyReady: true, mouseTracking: true, focused: true, active: true, acceptInput: true),
            CommandShortcutPolicy.RouteCtrlR(composing: false, isPrimaryScreen: true, historyReady: true, mouseTracking: false, focused: false, active: true, acceptInput: true)
        })
        {
            Equal(CommandKeyRoute.PassToTerminal, route, "IME / alternate screen / unknown state keeps Ctrl+R in terminal");
        }
        Equal(CommandKeyRoute.OpenHistory,
            CommandShortcutPolicy.RouteCtrlR(false, true, true, false, true, true, true), "shell prompt Ctrl+R opens history");

        using var vt = new VtSession(80, 8);
        byte[] ctrlR = vt.Key(VtKey.A + 17, ctrl: true);
        Assert(ctrlR.SequenceEqual(new byte[] { 0x12 }), "Ghostty encodes Ctrl+R as byte 0x12 for vim/readline");

        // Alternate screen: even prompt-like text inside vim must never record history.
        FeedUtf8(vt, "\u001b[?1049h\u001b[2J\u001b[H$ ");
        Accepted(vt, "vim_secret_typed_key");
        Assert(!vt.CommandHistory.Any(h => h.Text.Contains("vim_secret", StringComparison.Ordinal)), "alternate-screen keystrokes never enter history");
        FeedUtf8(vt, "\u001b[?1049l");

        // Password-style prompt is not a recognized shell prompt: must not be recorded.
        using var pw = new VtSession(80, 8);
        FeedUtf8(pw, "Password: ");
        Accepted(pw, "super-secret-password");
        Accepted(pw, "\r");
        FeedUtf8(pw, "\r\n$ ");
        Assert(!pw.CommandHistory.Any(h => h.Text.Contains("super-secret-password", StringComparison.Ordinal)), "password input never recorded");

        // CSI-u plain Enter submits; Shift+Enter does not.
        using var kitt = new VtSession(80, 8);
        FeedUtf8(kitt, "$ ");
        Accepted(kitt, "hello");
        Accepted(kitt, "\u001b[13;2u"); // Shift+Enter: editing input, not submission
        FeedUtf8(kitt, "hello\r\n$ ");
        Equal(0, kitt.CommandBlocks.Count, "Shift+Enter CSI-u does not submit");
        Accepted(kitt, "\u001b[13u");
        FeedUtf8(kitt, "ok\r\n$ ");
        Equal(1, kitt.CommandBlocks.Count, "plain CSI-u Enter submits once");
    }

    private static void RedactionFailuresAndLateReplies()
    {
        RedactionAsync().GetAwaiter().GetResult();
    }

    private static async Task RedactionAsync()
    {
        var center = new ClipboardCopyCoordinator();
        var written = new List<string>();
        Guid pane = Guid.NewGuid();

        var ok = await center.CopyAsync("token=secret", pane,
            (_, _) => Task.FromResult("token=[REDACTED]"), written.Add);
        Equal(ClipboardCopyStatus.Copied, ok.Status, "redaction success status");
        Equal("token=[REDACTED]", written.Single(), "clipboard only receives redacted text");

        written.Clear();
        var fail = await center.CopyAsync("raw-secret-marker-123", pane,
            (_, _) => throw new System.Net.Http.HttpRequestException("500 redaction rules broken"), written.Add);
        Equal(ClipboardCopyStatus.Failed, fail.Status, "failure status");
        Equal(0, written.Count, "failure never writes to clipboard");
        Assert(!fail.Message.Contains("raw-secret-marker-123"), "error message never leaks raw secret");

        // DaemonApiException derives from HttpRequestException; its server message has neither "500" nor
        // "redact_rules". It must still classify as rule/service failure, never as connection failure.
        var ruleApiFail = await center.CopyAsync("raw-secret-marker-123", pane,
            (_, _) => throw new DaemonApiException("copy redaction rules are unavailable; abort the clipboard copy",
                System.Net.HttpStatusCode.InternalServerError, "redact_rules_unavailable"), written.Add);
        Equal(ClipboardCopyStatus.Failed, ruleApiFail.Status, "structured rule failure status");
        Assert(ruleApiFail.Message.Contains("复制脱敏规则"), "redact_rules_unavailable maps to rule message rather than connection message");
        Equal(0, written.Count, "structured rule failure never writes to clipboard");

        // Old request arriving late must not overwrite newer result.
        var slowSource = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var slowRedact = (string s, CancellationToken ct) => slowSource.Task;
        var first = center.CopyAsync("first-raw", pane, slowRedact, written.Add);
        await Task.Delay(20);
        var second = await center.CopyAsync("second-raw", pane,
            (_, _) => Task.FromResult("second-redacted"), written.Add);
        Equal(ClipboardCopyStatus.Copied, second.Status, "newer copy completes");
        slowSource.SetResult("first-redacted-late");
        var firstResult = await first;
        Equal(ClipboardCopyStatus.Superseded, firstResult.Status, "late older reply superseded");
        Assert(written.SequenceEqual(new[] { "second-redacted" }), "late reply never overwrote newer clipboard result");

        // Pane close cancels in-flight request.
        written.Clear();
        var pendingSource = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var pending = center.CopyAsync("pending-secret", pane, (_, _) => pendingSource.Task, written.Add);
        await Task.Delay(10);
        center.Cancel(pane);
        pendingSource.SetResult("pending-redacted");
        var cancelledResult = await pending;
        Equal(ClipboardCopyStatus.Superseded, cancelledResult.Status, "pane close cancels in-flight copy");
        Equal(0, written.Count, "closed pane copy never lands on clipboard");

        // Content size limits (1 MiB both directions) fail closed.
        string huge = new('a', 1_048_577);
        var tooBig = await center.CopyAsync(huge, pane, (_, _) => Task.FromResult("small"), written.Add);
        Equal(ClipboardCopyStatus.Failed, tooBig.Status, "oversized raw rejected");
        var bigResult = await center.CopyAsync("ok", pane, (_, _) => Task.FromResult(huge), written.Add);
        Equal(ClipboardCopyStatus.Failed, bigResult.Status, "oversized redacted result rejected");
        Equal(0, written.Count, "oversized paths never touch clipboard");
    }

    private static void HistoryInsertionSafety()
    {
        Equal("ls -la", CommandShortcutPolicy.PrepareHistoryInsertion("ls -la\r\n"), "trailing CRLF stripped");
        Equal(null, CommandShortcutPolicy.PrepareHistoryInsertion("\r\n\n"), "newline-only rejected");
        Equal("echo one\necho two", CommandShortcutPolicy.PrepareHistoryInsertion("echo one\necho two\n"), "trailing LF stripped, interior kept");

        using var vt = new VtSession(80, 8);
        // Without bracketed paste, Ghostty refuses a multi-line paste instead of sending a newline.
        var rejected = vt.Paste(Encoding.UTF8.GetBytes("echo one\necho two"));
        Assert(rejected == null || rejected.Length == 0, "multi-line paste refused when bracketed paste off");

        // With bracketed paste enabled, insertion is wrapped and has no trailing submit newline.
        FeedUtf8(vt, "\u001b[?2004h");
        string prepared = CommandShortcutPolicy.PrepareHistoryInsertion("echo 中文\nls\r\n")!;
        byte[]? encoded = vt.Paste(Encoding.UTF8.GetBytes(prepared));
        Assert(encoded != null && encoded.Length > 0, "bracketed paste accepted");
        string sent = Encoding.UTF8.GetString(encoded!);
        Assert(sent.StartsWith("\u001b[200~", StringComparison.Ordinal) && sent.EndsWith("\u001b[201~", StringComparison.Ordinal),
            "insertion goes through Ghostty bracketed paste framing");
        Assert(!sent.EndsWith("\r", StringComparison.Ordinal) && !sent.EndsWith("\n", StringComparison.Ordinal), "no trailing Enter appended");
    }

}
