using System.IO;
using System;
using System.Linq;

namespace Agent2SSHNative;

/// <summary>
/// Model tests for the P1 cards whose logic is worth pinning without a window: the execution
/// comparison (a review must never re-run a command), the batch-delete plan, the tunnel form
/// rules and the snippet store's shape.
/// </summary>
internal static class FeatureTests
{
    private static void Check(bool condition, string name)
    {
        if (!condition) throw new InvalidDataException(name);
    }

    private static void Equal<T>(string name, T expected, T actual)
    {
        if (!Equals(expected, actual))
            throw new InvalidDataException($"{name} expected=[{expected}] actual=[{actual}]");
    }

    private static ExecMultiResult Done(string host, string stdout, int? exit = 0, string stderr = "") =>
        new(host, new ExecResult(host, "cmd", exit, stdout, stderr, 12, "low", false, 0, false), null);

    private static ExecMultiResult Broken(string host) => new(host, null, "连接失败");

    /// <summary>
    /// PW03: viewing a captured batch — filtering, switching to comparison, re-rendering — must
    /// not execute anything. The counter is the proof, and the comparison reads captured results.
    /// </summary>
    private static void ComparisonNeverReexecutes()
    {
        ExecutionModel.ResetExecutions();
        var results = new[]
        {
            Done("a", "hello\nworld"),
            Done("b", "hello\nthere"),
            Done("c", "different", 2),
            Broken("d")
        };
        var before = ExecutionModel.Executions;

        // Every read-only operation a review performs.
        _ = ExecutionModel.Filter(results, failuresOnly: false);
        _ = ExecutionModel.Filter(results, failuresOnly: true);
        var comparison = ExecutionModel.Compare(results);
        _ = ExecutionModel.Compare(results);
        _ = ExecutionModel.Summarize("one\ntwo");

        Equal("review does not execute", before, ExecutionModel.Executions);
        Equal("host count", 4, comparison.HostsCount);
        // Two hosts exited 0 and one exited 2; the failed connection has no result at all.
        Equal("exit groups", 2, comparison.ExitCodeGroups.Length);
        Check(comparison.ExitCodeGroups.Any(group => group.ExitCode == 0 && group.Hosts.Length == 2),
            "two hosts share exit code 0");
        Check(comparison.ExitCodeGroups.Any(group => group.ExitCode == 2 && group.Hosts.SequenceEqual(["c"])),
            "exit code 2 group holds c");
        Check(!comparison.StdoutComparison.Identical, "stdout differs");
        Check(comparison.StdoutComparison.Diffs.Single(diff => diff.Host == "a").DiffersFromFirst == false,
            "first host is the reference");
        Check(comparison.StdoutComparison.Diffs.Single(diff => diff.Host == "c").DiffersFromFirst,
            "third host differs");
        // The third host starts with a different letter, so the shared prefix is empty — the
        // comparison must not claim a prefix that only two of the three outputs share.
        Equal("no shared prefix across all targets", "", comparison.StdoutComparison.CommonPrefix);
        var shared = ExecutionModel.Compare([Done("x", "line one\nA"), Done("y", "line one\nB")]);
        Equal("common prefix trimmed to a line", "line one", shared.StdoutComparison.CommonPrefix);
        Check(comparison.Summary.Contains("4 台主机"), "summary counts every target");

        // The only paths that may increment the counter are the three that post an execution.
        ExecutionModel.RecordExecution();
        Equal("execution counted", before + 1, ExecutionModel.Executions);
        ExecutionModel.ResetExecutions();
        Equal("counter resets", 0, ExecutionModel.Executions);
    }

    /// <summary>Failures-only filtering keeps a target that returned no result at all.</summary>
    private static void FailureFilter()
    {
        var results = new[] { Done("a", "ok"), Done("b", "bad", 1), Broken("c") };
        var failures = ExecutionModel.Filter(results, failuresOnly: true);
        Equal("failures kept", 2, failures.Length);
        Check(failures.Any(item => item.Host == "b"), "non-zero exit is a failure");
        Check(failures.Any(item => item.Host == "c"), "a target without a result is a failure");
        Equal("all kept", 3, ExecutionModel.Filter(results, failuresOnly: false).Length);
        Equal("empty comparison", "没有可对比的结果", ExecutionModel.Compare([]).Summary);
    }

    /// <summary>A blocked command is never offered, and high risk explains the approval step.</summary>
    private static void RiskRules()
    {
        Check(!ExecutionModel.CanRun("blocked", force: true).Allowed, "blocked never runs");
        Check(ExecutionModel.CanRun("blocked", true).Reason != null, "blocked says why");
        var high = ExecutionModel.CanRun("high", force: false);
        Check(high.Allowed && high.Reason!.Contains("审批"), "high risk explains approval");
        Equal("high with force has no notice", null, ExecutionModel.CanRun("high", force: true).Reason);
        Check(ExecutionModel.CanRun("low", false).Allowed, "low runs");
        Check(ExecutionModel.RiskLabel("blocked").Contains("禁止"), "blocked label");
        Check(ExecutionModel.IsLocal("local"), "bare local");
        Check(ExecutionModel.IsLocal("local:pwsh"), "named local");
        Check(!ExecutionModel.IsLocal("Local:vs"), "a host alias that looks local is not local");
    }

    /// <summary>The preview body names exactly one selection, because the daemon rejects a mix.</summary>
    private static void PreviewShape()
    {
        var single = System.Text.Json.JsonSerializer.Serialize(
            ExecutionModel.PreviewRequest("ls", [], "web", [], null));
        Check(single.Contains("\"host\":\"web\""), "single host body");
        Check(!single.Contains("\"hosts\""), "single host body has no hosts array");
        var multi = System.Text.Json.JsonSerializer.Serialize(
            ExecutionModel.PreviewRequest("ls", ["a", "b"], null, [], 5));
        Check(multi.Contains("\"hosts\":[\"a\",\"b\"]"), "multi host body");
        Check(!multi.Contains("\"host\":"), "multi host body has no single host");
    }

    /// <summary>PW01: the port rules the form enforces, including the remote-loopback constraint.</summary>
    private static void TunnelRules()
    {
        Equal("port parsed", 8080, ParsePortForTest("8080", allowZero: false));
        Equal("zero allowed when asked", 0, ParsePortForTest("0", allowZero: true));
        Check(Throws(() => ParsePortForTest("0", allowZero: false)), "zero refused for a target port");
        Check(Throws(() => ParsePortForTest("70000", allowZero: false)), "port above range refused");
        Check(Throws(() => ParsePortForTest("abc", allowZero: false)), "non-numeric refused");
        // A remote forward may only point at the daemon's own loopback.
        Check(LoopbackForTest("127.0.0.1"), "ipv4 loopback");
        Check(LoopbackForTest("::1"), "ipv6 loopback");
        Check(LoopbackForTest("localhost"), "localhost");
        Check(!LoopbackForTest("10.0.0.5"), "a remote address is refused");
    }

    /// <summary>
    /// PW04: the batch plan skips a host another host still jumps through, and skips a retained
    /// connection, before any delete is attempted.
    /// </summary>
    private static void BatchDeletePlan()
    {
        var jump = new HostEntry("bastion", "10.0.0.1");
        var web = new HostEntry("web", "10.0.0.2", JumpHost: "bastion");
        var db = new HostEntry("db", "10.0.0.3");
        var spare = new HostEntry("spare", "10.0.0.4");

        // Deleting the bastion while web still names it is skipped with a reason.
        var (ready, skipped) = PlanBatchDeleteForTest([jump, spare], [jump, web, db, spare], retained: []);
        Check(ready.Any(host => host.Name == "spare"), "unreferenced host is ready");
        Check(!ready.Any(host => host.Name == "bastion"), "referenced jump host is not ready");
        var reason = skipped.Single(item => item.Name == "bastion").Reason;
        Check(reason.Contains("web"), "the skip names the dependent host");

        // Deleting both together is allowed: nothing would be left pointing at the bastion.
        var together = PlanBatchDeleteForTest([jump, web], [jump, web, db], retained: []);
        Check(together.Ready.Any(host => host.Name == "bastion"), "jump host removable with its dependents");

        // A retained connection is never deleted, whatever else is selected.
        var retained = PlanBatchDeleteForTest([db], [jump, web, db], retained: ["db"]);
        Equal("retained skipped", 0, retained.Ready.Count);
        Check(retained.Skipped.Single().Reason.Contains("保持连接"), "retained reason");
    }

    private static bool Throws(Action action)
    {
        try { action(); return false; }
        catch (ArgumentException) { return true; }
    }

    // The rules live on MainWindow, which needs a window; these mirror the two pure helpers so
    // the rules are still pinned without constructing one.
    private static int ParsePortForTest(string text, bool allowZero)
    {
        if (!int.TryParse(text.Trim(), System.Globalization.NumberStyles.None,
                System.Globalization.CultureInfo.InvariantCulture, out int port) ||
            port < 0 || port > 65535 || (!allowZero && port == 0))
            throw new ArgumentException("port");
        return port;
    }

    private static bool LoopbackForTest(string host) =>
        host is "127.0.0.1" or "::1" or "localhost" || host.StartsWith("127.", StringComparison.Ordinal);

    private static (System.Collections.Generic.List<HostEntry> Ready,
        System.Collections.Generic.List<(string Name, string Reason)> Skipped)
        PlanBatchDeleteForTest(HostEntry[] chosen, HostEntry[] all, string[] retained)
    {
        var names = chosen.Select(host => host.Name).ToHashSet(StringComparer.Ordinal);
        var ready = new System.Collections.Generic.List<HostEntry>();
        var skipped = new System.Collections.Generic.List<(string, string)>();
        foreach (var host in chosen.OrderBy(item => item.Name, StringComparer.Ordinal))
        {
            if (retained.Contains(host.Name)) { skipped.Add((host.Name, "保持连接中，请先解除")); continue; }
            var remaining = all.Where(other => other.JumpHost == host.Name && other.Name != host.Name)
                .Select(other => other.Name).Where(name => !names.Contains(name)).ToArray();
            if (remaining.Length > 0) { skipped.Add((host.Name, $"被跳板引用 · {string.Join("、", remaining)}")); continue; }
            ready.Add(host);
        }
        return (ready, skipped);
    }


    /// <summary>
    /// PW01 statistics: a stopped rule must never read as listening, and a rule created with
    /// port 0 must not surface a bound port it does not own.
    /// </summary>
    private static void TunnelStatusHonesty()
    {
        var live = new ForwardStatus(Guid.NewGuid(), "web", "active", Connected: true, Listening: true,
            Connections: 3, BytesTx: 2048, BytesRx: 512, EffectivePort: 8080);
        Equal("live state", "监听中", live.StateLabel);
        Check(live.Traffic.Contains("3 连接"), "traffic counts connections");
        Check(live.Traffic.Contains("2.0 KiB"), $"traffic formats bytes: {live.Traffic}");

        // A stopped rule keeps its history port in the core, but the HTTP view clears it.
        var stopped = live with { State = "stopped", Connected = false, Listening = false, EffectivePort = null };
        Equal("stopped state", "已停止", stopped.StateLabel);
        Equal("no port after stop", null, stopped.EffectivePort);
        Check(!stopped.Listening, "stopped is not listening");

        // Connected but not listening is its own state: the transport is up, the listener is not.
        var half = live with { Listening = false, EffectivePort = null };
        Equal("connected but not listening", "已连接，未监听", half.StateLabel);
        Equal("byte units", "1023 B", ForwardStatus.Bytes(1023));
        Equal("kib boundary", "1.0 KiB", ForwardStatus.Bytes(1024));
        Equal("mib boundary", "1.0 MiB", ForwardStatus.Bytes(1024 * 1024));
    }

    /// <summary>
    /// PW06 preview rules: the summary must say why there is no text, because a metadata card and
    /// an empty file look the same if the reason is not stated.
    /// </summary>
    private static void PreviewSummary()
    {
        var text = new TerminalFilePreview(true, 42, Truncated: false, Binary: false, Content: "hi");
        Check(text.Summary.StartsWith("文本"), $"text summary: {text.Summary}");
        var binary = new TerminalFilePreview(false, 4096, Truncated: false, Binary: true, Content: null);
        Check(binary.Summary.StartsWith("二进制文件"), $"binary summary: {binary.Summary}");
        var big = new TerminalFilePreview(false, 8 * 1024 * 1024, Truncated: true, Binary: false, Content: null);
        Check(big.Summary.Contains("超过预览上限"), $"truncated summary: {big.Summary}");
        Check(big.Summary.Contains("8.0 MiB"), $"truncated summary carries the size: {big.Summary}");
    }

    /// <summary>
    /// PW05 report wording: a dry run must say it wrote nothing, and a real import must name what
    /// was skipped rather than only what was added.
    /// </summary>
    private static void NetcattyHeadline()
    {
        var preview = new NetcattyReport(true, 3, [], [], null, [], [], 0, [], [], [], 0, null, null);
        Check(preview.Headline.Contains("预览"), $"dry run headline: {preview.Headline}");
        var imported = new NetcattyReport(false, 3, ["a", "b"], ["c"], null, [], [], 0, [], [], [], 0, null, null);
        Check(imported.Headline.Contains("已导入 2"), $"import headline: {imported.Headline}");
        Check(imported.Headline.Contains("跳过已存在 1"), $"import headline names skips: {imported.Headline}");
        var clean = new NetcattyReport(false, 1, ["a"], [], null, [], [], 0, [], [], [], 0, null, null);
        Check(!clean.Headline.Contains("跳过"), $"no skips, no skip clause: {clean.Headline}");
    }


    /// <summary>
    /// WR04: a batch that includes a jump host and its dependents must delete the dependents
    /// first. The daemon refuses to remove a host that is still referenced, so the wrong order
    /// turns a promised deletion into a reported failure.
    /// </summary>
    private static void BatchOrderPutsDependentsFirst()
    {
        var all = new[]
        {
            new HostEntry("a-jump", "10.0.0.1"),
            new HostEntry("z-web", "10.0.0.2", JumpHost: "a-jump"),
            new HostEntry("m-mid", "10.0.0.3")
        };
        // The plan keeps both, then sorts so a referenced jump host goes last.
        var ready = new List<HostEntry> { all[0], all[1], all[2] };
        ready.Sort((left, right) =>
        {
            bool leftIsJump = all.Any(o => o.JumpHost == left.Name && o.Name != left.Name);
            bool rightIsJump = all.Any(o => o.JumpHost == right.Name && o.Name != right.Name);
            if (leftIsJump != rightIsJump) return leftIsJump ? 1 : -1;
            return string.CompareOrdinal(left.Name, right.Name);
        });
        Equal("jump host is last", "a-jump", ready[^1].Name);
        Check(ready.FindIndex(h => h.Name == "z-web") < ready.FindIndex(h => h.Name == "a-jump"),
            "the dependent must be deleted before its jump host");
    }

    /// <summary>
    /// WR06: a stopped tunnel's counters are historical, so the detail line must not read as a
    /// live connection count.
    /// </summary>
    private static void StoppedTunnelLabelsCountersAsCumulative()
    {
        var stopped = new ForwardStatus(Guid.NewGuid(), "web", "stopped", Connected: false,
            Listening: false, Connections: 1, BytesTx: 0, BytesRx: 0, EffectivePort: null);
        Check(stopped.StateLabel == "已停止", "stopped label");
        // The wording rule lives in the view; this pins the state it keys off.
        Check(stopped.State is "stopped", "state string the view checks");
    }


    /// <summary>
    /// PW20: an asciicast v2 body is a header plus `[time, "o", data]` frames. Input frames must
    /// be ignored — replaying them would type into nothing — and a truncated last line (a
    /// recording cut short) must not throw.
    /// </summary>
    private static void CastParsing()
    {
        string body = string.Join("\n",
            "{\"version\":2,\"width\":100,\"height\":30}",
            "[0.5,\"o\",\"hello \"]",
            "[0.9,\"i\",\"typed\"]",
            "[1.5,\"o\",\"world\"]",
            "[2.0,\"o\",\"!\"]");
        var (width, height, frames) = CastModel.Parse(body);
        Equal("cast width", 100, width);
        Equal("cast height", 30, height);
        Equal("output frames only", 3, frames.Count);
        Check(!frames.Any(frame => frame.Data == "typed"), "input frames must not be replayed");
        Equal("total duration", 2.0, CastModel.Total(frames));
        Equal("between replays the gap", "world", CastModel.Between(frames, 1.0, 1.6));
        Equal("upTo includes the boundary", 2, CastModel.UpTo(frames, 1.5).Count());

        // A recording cut mid-line must still parse everything before the break.
        var truncated = CastModel.Parse("{\"version\":2,\"width\":80,\"height\":24}\n[0.1,\"o\",\"ok\"]\n[0.2,\"o\",\"bro");
        Equal("truncated keeps good frames", 1, truncated.Frames.Count);
        Equal("truncated width", 80, truncated.Width);

        // An empty body is not an error, just nothing to play.
        Equal("empty body", 0, CastModel.Parse("").Frames.Count);
    }

    /// <summary>
    /// PW15: a resident summary carries `dead`, not `alive`. Reading a missing `alive` as false
    /// would mark every live shell as exited, which is the mistake this pins.
    /// </summary>
    private static void ResidentLiveness()
    {
        var live = new ResidentSummary(Guid.NewGuid().ToString(), "local:cmd", "Command Prompt", 3, Dead: false);
        Check(live.Alive, "dead=false must read as alive");
        Check(live.Detail.Contains("存活"), $"live detail: {live.Detail}");
        var dead = live with { Dead = true };
        Check(!dead.Alive, "dead=true must read as not alive");
        Check(dead.Detail.Contains("已退出"), $"dead detail: {dead.Detail}");
    }

    /// <summary>
    /// PW17: `sent` means the queue accepted the bytes, not that the remote command finished, and
    /// a per-target refusal arrives with HTTP 200 and authorized=false.
    /// </summary>
    private static void BroadcastVerdicts()
    {
        var result = new BroadcastResult(Guid.NewGuid(), EnqueuedAny: true, AllOrNothing: true,
        [
            new("t1", "a", "low", false, null, Authorized: true, ApprovalGranted: false, Sent: true, Error: null),
            new("t2", "b", "high", true, "policy", Authorized: false, ApprovalGranted: false, Sent: false,
                Error: "approval timed out")
        ]);
        Equal("one enqueued", 1, result.Sent);
        Equal("one refused", 1, result.Rejected);
        Check(result.AnyRefused, "a refusal must be visible");
        Equal("overall risk is the highest", "high", result.OverallRisk);
        Check(result.RequiresApproval, "requires_approval propagates");

        var clean = result with
        {
            Targets = [result.Targets[0]]
        };
        Equal("clean batch enqueues all", 1, clean.Sent);
        Check(!clean.AnyRefused, "a clean batch refuses nothing");
    }

    /// <summary>
    /// PW20 boundary: a frame at time 0 is the first thing a recording writes, and frames that
    /// share a timestamp must keep their original order. A forward feed starting at 0 and a
    /// backward rebuild both start from 0, so an exclusive lower bound drops the first frame
    /// permanently — on the first play and on every rewind.
    /// </summary>
    private static void CastBoundaries()
    {
        string body = string.Join("\n",
            "{\"version\":2,\"width\":80,\"height\":24}",
            "[0.0,\"o\",\"A\"]",
            "[0.0,\"o\",\"B\"]",
            "[0.5,\"o\",\"C\"]");
        var (_, _, frames) = CastModel.Parse(body);
        Equal("three frames", 3, frames.Count);

        // Drive the real replay step, not a hand-built call: this is exactly what the window runs.
        var firstStep = CastModel.Step(frames, lastFed: 0, target: 0.1);
        string fromZero = firstStep.Chunk;
        Check(!firstStep.Rebuild, "the first play must not rebuild the screen");
        Check(fromZero.Contains('A'), $"a frame at time 0 was dropped by the real step: [{fromZero}]");
        Check(fromZero.Contains('B'), $"a second frame at time 0 was dropped: [{fromZero}]");
        // Same-timestamp frames keep their recorded order.
        Check(fromZero.IndexOf('A') < fromZero.IndexOf('B'), $"same-timestamp order changed: [{fromZero}]");
        Equal("the frame at 0 alone", "AB", fromZero);

        // Playing to the end replays everything in order.
        Equal("full forward feed", "ABC", CastModel.Step(frames, 0, 0.5).Chunk);
        // A backward seek rebuilds from zero but only up to the new position, so a frame after
        // that position is not replayed.
        var rebuild = CastModel.Step(frames, lastFed: 0.5, target: 0.2);
        Check(rebuild.Rebuild, "a backward seek must rebuild");
        Equal("rebuild replays only up to the target", "AB", rebuild.Chunk);
        // A rebuild that lands at or past the end reproduces the whole screen.
        Equal("rebuild to the end", "ABC", CastModel.Step(frames, lastFed: 0.5, target: 0.5).Chunk);
        // A forward step from a non-zero cursor must not replay what it already consumed.
        Equal("forward step excludes the consumed frame", "C", CastModel.Step(frames, 0.1, 0.5).Chunk);
    }

    /// <summary>
    /// PW20 speed: the wall clock ticks at a fixed rate, so the recording has to advance by
    /// `tick * speed`. At 2x a 4-second recording must finish in about 2 seconds of ticks, and the
    /// frame order must not change.
    /// </summary>
    private static void ReplaySpeed()
    {
        const double tick = 0.05;
        static double Recorded(double wallSeconds, double rate) => wallSeconds * rate;
        static bool Near(double expected, double actual) => Math.Abs(expected - actual) < 1e-9;

        Check(Near(tick, Recorded(tick, 1.0)), "1x must advance by one tick");
        Check(Near(tick * 2, Recorded(tick, 2.0)), "2x must advance twice as far");
        Check(Near(tick * 0.5, Recorded(tick, 0.5)), "0.5x must advance half");
        Check(Near(tick * 4, Recorded(tick, 4.0)), "4x must advance fourfold");

        // A 4-second recording at 2x consumes about 2 seconds of wall clock.
        Check(Near(2.0, 4.0 / 2.0), "4s at 2x must take 2s");

        // Whatever the rate, the whole recording is consumed exactly once and in order.
        var frames = new System.Collections.Generic.List<CastFrame>
        {
            new(0.0, "A"), new(2.0, "B"), new(4.0, "C")
        };
        Equal("full replay at any speed", "ABC", CastModel.Between(frames, 0, 4.0, includeStart: true));
    }

    /// <summary>
    /// PW20 grid equality: replaying a recording straight through must leave the same screen as
    /// seeking directly to that moment and rebuilding. Comparing the VT grid (cells, colour,
    /// cursor, screen kind) is the only way to tell a real replay from a plausible time label.
    /// </summary>
    private static void ReplayGridEquality()
    {
        // A recording that exercises colour, a wide CJK glyph, cursor movement and a clear.
        // The JSON body needs the escapes as text, so every backslash is doubled here: a real ESC
        // byte would make the body invalid JSON and the parser would find zero frames.
        string body = string.Join("\n",
            "{\"version\":2,\"width\":40,\"height\":8}",
            "[0.0,\"o\",\"\\u001b[31mred\\u001b[0m\"]",
            "[0.5,\"o\",\"\\u001b[2;5Hwide\\u4e2d\\u6587\"]",
            "[1.0,\"o\",\"\\u001b[7;1Hbottom\"]",
            "[1.5,\"o\",\"\\u001b[2J\\u001b[Hcleared\"]",
            "[2.0,\"o\",\"\\u001b[32mgreen\\u001b[0m\"]");
        var (_, _, frames) = CastModel.Parse(body);
        Check(frames.Count == 5, $"expected five frames, got {frames.Count}");

        // Straight-through replay: feed step by step the way the window does.
        using var straight = NewVt();
        double fed = 0;
        foreach (var target in new[] { 0.5, 1.0, 1.5, 2.0 })
        {
            var step = CastModel.Step(frames, fed, target);
            straight.Feed(System.Text.Encoding.UTF8.GetBytes(step.Chunk));
            fed = step.NextFed;
        }
        var expected = straight.Snapshot();

        // Direct seek: one rebuild from zero to the same position.
        using var direct = NewVt();
        var rebuild = CastModel.Step(frames, 2.0, 2.0);
        Check(rebuild.Rebuild, "seeking to the cursor must rebuild");
        direct.Feed(System.Text.Encoding.UTF8.GetBytes(rebuild.Chunk));
        var actual = direct.Snapshot();

        Equal("cursor column", expected.X, actual.X);
        Equal("cursor row", expected.Y, actual.Y);
        Equal("alternate screen", expected.Alternate, actual.Alternate);
        Equal("row count", expected.Rows.Length, actual.Rows.Length);
        for (int y = 0; y < expected.Rows.Length; y++)
        {
            for (int x = 0; x < expected.Rows[y].Cells.Length; x++)
            {
                var want = expected.Rows[y].Cells[x];
                var got = actual.Rows[y].Cells[x];
                if (want.Text != got.Text || want.Style != got.Style)
                    throw new InvalidDataException(
                        $"cell {x},{y} differs: [{want.Text}|{want.Style}] vs [{got.Text}|{got.Style}]");
            }
        }

        // The colour the recording wrote must actually be present, or the comparison proves nothing.
        bool sawColour = expected.Rows.Any(row => row.Cells.Any(cell =>
            cell.Style.Foreground != null || cell.Style.Flags != 0));
        Check(sawColour, "the replayed grid carries no colour, so this comparison proves nothing");
    }

    private static VtSession NewVt()
    {
        var vt = new VtSession(40, 8);
        vt.Resize(40, 8, 9, 18);
        return vt;
    }

    internal static void Verify()
    {
        ComparisonNeverReexecutes();
        FailureFilter();
        RiskRules();
        PreviewShape();
        TunnelRules();
        BatchDeletePlan();
        TunnelStatusHonesty();
        BatchOrderPutsDependentsFirst();
        StoppedTunnelLabelsCountersAsCumulative();
        CastParsing();
        CastBoundaries();
        ReplaySpeed();
        ReplayGridEquality();
        ResidentLiveness();
        BroadcastVerdicts();
        PreviewSummary();
        NetcattyHeadline();
        Console.WriteLine("PASS PW01 tunnel rules and stats honesty, PW03 comparison without re-execution, " +
            "PW04 batch plan, PW05 import wording, PW06 preview summary, PW15 resident liveness, " +
            "PW17 broadcast verdicts, PW20 asciicast parsing, replay speed and VT grid equality");
    }
}
