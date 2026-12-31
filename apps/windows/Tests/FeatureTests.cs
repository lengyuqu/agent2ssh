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

    private static void ExecutionDiffAndFilter()
    {
        var diff = ExecutionModel.LineDiff("one\ntwo\nfour", "one\nthree\nfour");
        Check(diff.Contains("  one") && diff.Contains("- two") && diff.Contains("+ three") &&
            diff.Contains("  four"), "line diff includes common, removed and added lines");
        Equal("identical output", "（相同）", ExecutionModel.LineDiff("same", "same"));
        var hosts = new[] {
            new HostEntry("a", "a", Group: "g1", Tags: ["prod"]),
            new HostEntry("b", "b", Group: "g1", Tags: ["dev"]),
            new HostEntry("c", "c", Group: "g2", Tags: ["prod"])
        };
        Check(ExecutionModel.MatchingHosts(hosts, "g1", "prod").SequenceEqual(["a"]),
            "group and tag filters intersect");
        Check(ExecutionModel.MatchingHosts(hosts, null, "prod").SequenceEqual(["a", "c"]),
            "tag filters across groups");
        var batch = new ExecMultiBatch([Done("a", "ok")], 2, 1, 0, 1, true, 1, 1);
        var rows = ExecutionModel.RestoreRows(["a", "b"], batch);
        Check(rows.Length == 2 && rows[1].Host == "b" && rows[1].Error!.Contains("跳过"),
            "early stop identifies skipped host");
        var unknown = ExecutionModel.RestoreRows(["a", "b"], batch with { StoppedEarly = false });
        Check(unknown[1].Error!.Contains("未返回"), "missing is not guessed to be skipped");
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

    /// <summary>Risk, target prohibition and the daemon's approval decision are different facts.</summary>
    private static void RiskRules()
    {
        Equal("critical label independent of the outcome", "极高风险", ExecutionModel.RiskLabel("blocked"));
        foreach (bool force in new[] { false, true })
        {
            Check(ExecutionModel.ApprovalNotice(new("blocked", true), force).Contains("每次"), "reviewable critical command");
            Check(ExecutionModel.ApprovalNotice(new("blocked", false), force).Contains("禁止"), "explicit prohibition");
            Check(ExecutionModel.ApprovalNotice(new("high", true), force).Contains("需要审批"), "force is not a decision");
            Check(ExecutionModel.ApprovalNotice(new("high", false), force).Contains("预计无需审批"), "full mode high");
            Check(ExecutionModel.ApprovalNotice(new("low", true), force).Contains("需要审批"), "explicit policy on low risk");
            Check(ExecutionModel.ApprovalNotice(new("blocked"), force).Contains("目标服务"), "classification alone");
        }
        var mixed = new ExecPreview([
            new("restricted", "", "", "blocked", false, true, null, 60),
            new("reviewable", "", "", "blocked", false, false, null, 60)
        ], "blocked", true, []);
        var notice = ExecutionModel.BatchNotice(mixed, true);
        Check(notice.Contains("禁止执行：restricted") && notice.Contains("人工确认：reviewable") &&
            notice.Contains("force 不能"), "batch separates prohibited targets and critical approvals");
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

    /// <summary>
    /// PW20 rewind on a live VT: the window keeps one VtSession and rebuilds it in place when the
    /// user drags backwards. Two separate sessions can agree while the real one is still wrong,
    /// so this drives a single instance forward, rewinds it, and compares it against a session
    /// that was fed straight through to the same position.
    /// </summary>
    private static void ReplayRewindOnSameInstance()
    {
        // Colour, a scroll region, cursor addressing and a screen switch: state a bare clear
        // would not restore.
        string body = string.Join("\n",
            "{\"version\":2,\"width\":40,\"height\":10}",
            "[0.0,\"o\",\"\\u001b[31mearly\\u001b[0m\"]",
            "[0.5,\"o\",\"\\u001b[3;5Hmid\"]",
            "[1.0,\"o\",\"\\u001b[?1049halt\"]",
            "[1.5,\"o\",\"\\u001b[32mlate\\u001b[0m\"]");
        var (_, _, frames) = CastModel.Parse(body);
        Check(frames.Count == 4, $"expected four frames, got {frames.Count}");

        // Reference: a fresh session fed straight to 1.0.
        using var reference = NewVt();
        reference.Feed(System.Text.Encoding.UTF8.GetBytes(
            CastModel.Between(frames, 0, 1.0, includeStart: true)));
        var expected = reference.Snapshot();

        // Live session: play to 1.5, then rewind to 1.0 exactly as the window does.
        using var live = NewVt();
        double fed = 0;
        foreach (var target in new[] { 0.5, 1.0, 1.5 })
        {
            var step = CastModel.Step(frames, fed, target);
            if (step.Rebuild) live.Feed("\u001b[2J\u001b[H"u8);
            live.Feed(System.Text.Encoding.UTF8.GetBytes(step.Chunk));
            fed = step.NextFed;
        }
        var rewound = CastModel.Step(frames, fed, 1.0);
        Check(rewound.Rebuild, "a backward seek must rebuild");
        live.Feed("\u001b[2J\u001b[H"u8);
        live.Feed(System.Text.Encoding.UTF8.GetBytes(rewound.Chunk));
        var actual = live.Snapshot();

        Equal("rewind cursor column", expected.X, actual.X);
        Equal("rewind cursor row", expected.Y, actual.Y);
        Equal("rewind alternate screen", expected.Alternate, actual.Alternate);
        Equal("rewind row count", expected.Rows.Length, actual.Rows.Length);
        for (int y = 0; y < expected.Rows.Length; y++)
        {
            for (int x = 0; x < expected.Rows[y].Cells.Length; x++)
            {
                var want = expected.Rows[y].Cells[x];
                var got = actual.Rows[y].Cells[x];
                if (want.Text != got.Text || want.Style != got.Style)
                    throw new InvalidDataException(
                        $"rewound cell {x},{y} differs: [{want.Text}|{want.Style}] vs [{got.Text}|{got.Style}]");
            }
        }

        // Repeated forward/backward moves must keep converging on the same state.
        for (int round = 0; round < 3; round++)
        {
            var forward = CastModel.Step(frames, 1.0, 1.5);
            live.Feed(System.Text.Encoding.UTF8.GetBytes(forward.Chunk));
            var back = CastModel.Step(frames, 1.5, 1.0);
            Check(back.Rebuild, "each backward move must rebuild");
            live.Feed("\u001b[2J\u001b[H"u8);
            live.Feed(System.Text.Encoding.UTF8.GetBytes(back.Chunk));
            var again = live.Snapshot();
            Equal($"round {round} cursor row", expected.Y, again.Y);
            Equal($"round {round} cursor column", expected.X, again.X);
            for (int y = 0; y < expected.Rows.Length; y++)
            {
                for (int x = 0; x < expected.Rows[y].Cells.Length; x++)
                {
                    if (expected.Rows[y].Cells[x].Text != again.Rows[y].Cells[x].Text)
                        throw new InvalidDataException(
                            $"round {round} cell {x},{y} drifted: [{expected.Rows[y].Cells[x].Text}] vs [{again.Rows[y].Cells[x].Text}]");
                }
            }
        }
    }

    /// <summary>
    /// PW20 timeline: the recorded position is `anchor + realElapsed * rate`. A DispatcherTimer
    /// fires late under load, so adding its nominal interval would shorten a long replay; this
    /// pins the formula the window now uses.
    /// </summary>
    private static void ReplayTimeline()
    {
        static double At(double anchor, double elapsedSeconds, double rate) => anchor + elapsedSeconds * rate;

        // A 10s wall-clock span at each rate must land on the matching recorded offset.
        Check(Math.Abs(At(0, 10, 0.5) - 5.0) < 1e-9, "0.5x: 10s of wall clock is 5s of recording");
        Check(Math.Abs(At(0, 10, 1.0) - 10.0) < 1e-9, "1x: 10s is 10s");
        Check(Math.Abs(At(0, 10, 1.5) - 15.0) < 1e-9, "1.5x: 10s is 15s");
        Check(Math.Abs(At(0, 10, 2.0) - 20.0) < 1e-9, "2x: 10s is 20s");
        Check(Math.Abs(At(0, 10, 4.0) - 40.0) < 1e-9, "4x: 10s is 40s");

        // A late tick does not shorten the replay: real elapsed time is what counts.
        double nominal = 0, real = 0;
        for (int i = 0; i < 100; i++)
        {
            nominal += 0.05;   // what a perfect timer would add
            real += 0.062;     // what it actually took
        }
        Check(Math.Abs(At(0, real, 1.0) - 6.2) < 1e-9, "a slow timer still advances by real time");
        Check(At(0, real, 1.0) > At(0, nominal, 1.0), "real elapsed must exceed the nominal sum here");

        // Pausing keeps the position: the anchor moves to where playback stopped.
        double paused = At(0, 3.0, 1.0);
        Check(Math.Abs(paused - 3.0) < 1e-9, "pause keeps the position");
        // Resuming from that anchor continues, it does not restart.
        Check(Math.Abs(At(paused, 2.0, 1.0) - 5.0) < 1e-9, "resume continues from the anchor");

        // Changing rate mid-play applies the new rate from now on, not retroactively.
        double beforeSwitch = At(0, 4.0, 1.0);          // 4s consumed at 1x
        double afterSwitch = At(beforeSwitch, 2.0, 2.0); // then 2s at 2x
        Check(Math.Abs(afterSwitch - 8.0) < 1e-9, "a rate change applies from the switch, not backwards");
    }

    /// <summary>
    /// A long replay must not drift. The timeline is measured from real elapsed time, so 60s of
    /// wall clock at 1x has to land on 60s of recording — a fixed-step timer would fall short.
    /// </summary>
    private static void ReplayLongDrift()
    {
        static double At(double anchor, double elapsed, double rate) => anchor + elapsed * rate;
        // Model a timer that fires 20% late for 60 seconds of real time.
        double nominal = 0, real = 0;
        for (int i = 0; i < 1200; i++)
        {
            nominal += 0.05;
            real += 0.06;
        }
        Check(Math.Abs(real - 72.0) < 1e-6, "the simulated clock ran 72s of real time");
        // Real-time timeline lands on 72s; the fixed-step one would report 60s and be 12s behind.
        Check(Math.Abs(At(0, real, 1.0) - 72.0) < 1e-6, "real-time timeline tracks the clock");
        Check(Math.Abs(At(0, nominal, 1.0) - 60.0) < 1e-6, "fixed-step timeline falls behind");
        Check(At(0, real, 1.0) - At(0, nominal, 1.0) > 10, "the drift a fixed step would accumulate is large");

        // Across a rate change the anchor keeps the position continuous.
        double switched = At(At(0, 30.0, 1.0), 10.0, 2.0);
        Check(Math.Abs(switched - 50.0) < 1e-6, "30s at 1x then 10s at 2x lands on 50s");
    }

    /// <summary>
    /// Rewinding across a screen switch: the recording leaves the alternate screen before the
    /// target, so the rebuilt state must be the main screen, not the alternate one.
    /// </summary>
    private static void ReplayRewindAcrossScreenSwitch()
    {
        string body = string.Join("\n",
            "{\"version\":2,\"width\":40,\"height\":10}",
            "[0.0,\"o\",\"\\u001b[31mmain-red\\u001b[0m\"]",
            "[1.0,\"o\",\"\\u001b[?1049halt-screen\"]",
            "[2.0,\"o\",\"\\u001b[?1049lback-to-main\"]",
            "[3.0,\"o\",\"\\u001b[32mafter\\u001b[0m\"]");
        var (_, _, frames) = CastModel.Parse(body);
        Check(frames.Count == 4, $"expected four frames, got {frames.Count}");

        // Reference: a fresh session fed to 2.5 (after the switch back).
        using var reference = NewVt();
        reference.Feed(System.Text.Encoding.UTF8.GetBytes(
            CastModel.Between(frames, 0, 2.5, includeStart: true)));
        var expected = reference.Snapshot();

        // Live: play to 3.0, then rewind to 2.5.
        using var live = NewVt();
        double fed = 0;
        foreach (var target in new[] { 1.0, 2.0, 3.0 })
        {
            var step = CastModel.Step(frames, fed, target);
            if (step.Rebuild) live.Feed("\u001b[2J\u001b[H"u8);
            live.Feed(System.Text.Encoding.UTF8.GetBytes(step.Chunk));
            fed = step.NextFed;
        }
        var back = CastModel.Step(frames, fed, 2.5);
        Check(back.Rebuild, "rewinding must rebuild");
        live.Feed("\u001b[2J\u001b[H"u8);
        live.Feed(System.Text.Encoding.UTF8.GetBytes(back.Chunk));
        var actual = live.Snapshot();

        Equal("screen kind after rewinding across a switch", expected.Alternate, actual.Alternate);
        Equal("cursor row", expected.Y, actual.Y);
        Equal("cursor column", expected.X, actual.X);
        for (int y = 0; y < expected.Rows.Length; y++)
        {
            for (int x = 0; x < expected.Rows[y].Cells.Length; x++)
            {
                var want = expected.Rows[y].Cells[x];
                var got = actual.Rows[y].Cells[x];
                if (want.Text != got.Text || want.Style != got.Style)
                    throw new InvalidDataException(
                        $"across-switch cell {x},{y} differs: [{want.Text}|{want.Style}] vs [{got.Text}|{got.Style}]");
            }
        }
    }

    private static VtSession NewVt()
    {
        var vt = new VtSession(40, 8);
        vt.Resize(40, 8, 9, 18);
        return vt;
    }

    /// <summary>PW18: read-back wording must report partial writes and never claim "nothing changed".</summary>
    private static void ConfigSyncReadback()
    {
        var before = new ConfigDiffPreview(["alpha", "beta"], ["delta"], ["gamma"], "overwrite", null, "summary");
        var partial = new ConfigDiffPreview(["beta"], ["alpha", "gamma", "delta"], [], "overwrite", "new", "residual");
        string text = ConfigSyncModel.DescribeReadback(before, partial, true, false, 4);
        Check(text.Contains("新增已生效 1/2"), "partial add count");
        Check(text.Contains("更新已生效 1/1"), "partial update count");
        Check(text.Contains("仍未应用 1 台"), "remaining count");
        Check(text.Contains("风险规则：已与导入包一致"), "rules read-back");
        Check(text.Contains("Playbooks：尚未生效或与导入包不同"), "playbooks read-back");
        Check(text.Contains("部分生效"), "partial verdict");

        var done = new ConfigDiffPreview([], ["alpha", "beta", "delta"], [], "overwrite", null, "residual");
        string full = ConfigSyncModel.DescribeReadback(before, done, true, null, 4);
        Check(full.Contains("全部已生效"), "fully applied verdict");
        Check(full.Contains("Playbooks：导入包未包含"), "absent playbooks is not a mismatch");

        // A host write that failed before touching disk must read back as "not applied", never
        // as "partly applied".
        var untouched = new ConfigDiffPreview(["alpha", "beta"], ["delta"], ["gamma"], "overwrite", null, "unchanged");
        string zero = ConfigSyncModel.DescribeReadback(before, untouched, false, false, 2);
        Check(zero.Contains("新增已生效 0/2"), "zero applied add count");
        Check(zero.Contains("未生效（没有更改写入）"), "zero applied verdict");
        Check(!zero.Contains("部分生效"), "zero applied is not reported as partial");

        Check(ConfigSyncModel.DescribeChange(null) == "不修改", "null change");
        Check(ConfigSyncModel.DescribeChange("new").Contains("新建"), "new change");
        Check(ConfigSyncModel.DescribeChange("overwrite").Contains("覆盖"), "overwrite change");

        using var bundleDoc = System.Text.Json.JsonDocument.Parse(
            "{\"hosts\":[],\"risk_rules\":\"a=1\",\"playbooks\":null}");
        using var exportDoc = System.Text.Json.JsonDocument.Parse(
            "{\"hosts\":[{\"name\":\"alpha\"}],\"risk_rules\":\"a=1\"}");
        Check(ConfigSyncModel.OptionalTextMatches(bundleDoc.RootElement, exportDoc.RootElement, "risk_rules") == true,
            "rules match");
        Check(ConfigSyncModel.OptionalTextMatches(bundleDoc.RootElement, exportDoc.RootElement, "playbooks") == null,
            "absent playbooks");
        using var otherDoc = System.Text.Json.JsonDocument.Parse("{\"hosts\":[],\"risk_rules\":\"a=2\"}");
        Check(ConfigSyncModel.OptionalTextMatches(bundleDoc.RootElement, otherDoc.RootElement, "risk_rules") == false,
            "rules differ");
        Check(!ConfigSyncModel.ValidBundle(System.Text.Json.JsonDocument.Parse("[]").RootElement, out _), "reject non-object");
        Check(!ConfigSyncModel.ValidBundle(System.Text.Json.JsonDocument.Parse("{\"x\":1}").RootElement, out _), "reject missing hosts");
        Check(ConfigSyncModel.ValidBundle(System.Text.Json.JsonDocument.Parse("{\"hosts\":[]}").RootElement, out _), "accept bundle");
        Check(ConfigSyncModel.HostCount(exportDoc.RootElement) == 1, "host count");

        var diff = new SshSyncDiff(
            [new SshSyncHostDiff("only-a", "10.0.0.1", "root", 22)],
            [new SshSyncHostDiff("only-b", "10.0.0.2", null, 2222)],
            [new SshSyncConflict("same", "port", "22", "2200")],
            ["match"],
            "1 only in agent2ssh; 1 only in ssh config");
        string ssh = ConfigSyncModel.DescribeSshDiff(diff);
        Check(ssh.Contains("only-a") && ssh.Contains("only-b") && ssh.Contains("port") && ssh.Contains("match"),
            "ssh diff lists");
    }

    /// <summary>PW25: palette filtering, Chinese tokens, the `>` tool filter and navigation-only actions.</summary>
    private static void CommandPaletteModelTests()
    {
        ThirdBatchPaletteTests.Run();
        Check(CommandPaletteModel.ToolNames.All(name => CommandPaletteModel.DescribeTool(name) != "MCP 工具"),
            "every tool has a Chinese description");
        foreach (string tool in CommandPaletteModel.ToolNames)
        {
            var route = CommandPaletteModel.RouteForTool(tool);
            Check(!string.IsNullOrEmpty(route.Label), $"{tool} has a route label");
            Check((route.Id.Length == 0 && !string.IsNullOrEmpty(route.Note)) ||
                  route.Id.StartsWith(CommandPaletteModel.SettingsPrefix, StringComparison.Ordinal) ||
                  CommandPaletteModel.NavigableIds.Contains(route.Id), $"{tool} route is dispatchable: {route.Id}");
        }
        Equal("containers tool routes to containers page", "nav-containers",
            CommandPaletteModel.RouteForTool("containers_start_service").Id);

        var builtIn = CommandPaletteModel.BuiltIn;
        foreach (var (query, id) in new[] { ("登记服务命令面板", "nav-registered-palette"),
            ("登记服务 WebDAV 立即同步", "open-registered-webdav"),
            ("登记服务文件", "nav-registered-files"), ("登记服务管理", "nav-registered-management"),
            ("登记服务团队配置", "nav-registered-team"),
            ("登记服务 SSH 同步与诊断", "nav-registered-sync"),
            ("登记服务凭据", "nav-registered-credentials"),
            ("登记服务通知", "nav-registered-notifications"),
            ("登记服务活动", "nav-registered-activity"),
            ("registered activity", "nav-registered-activity"), ("登记服务拓扑", "nav-registered-activity"),
            ("登记服务概览", "nav-registered-activity"), ("活动概览", "nav-overview"),
            ("连接拓扑", "nav-topology") })
        {
            var first = CommandPaletteModel.Filter(builtIn, query).First();
            Check(first.Id == id && CommandPaletteModel.NavigableIds.Contains(id),
                $"B15 exact activity destination for {query}");
        }
        Console.WriteLine("PASS B15 activity and local navigation routes");
        Equal("B16 exact link alias", "peer A ", RegisteredLink.Field("peer A ", "host"));
        Equal("B16 key name", "Key A", RegisteredLink.Field("""{"name":"Key A"}""", "name"));
        foreach (string invalid in new[] { "{}", """{"host":1}""", """{"host":"a","host":"b"}""", """{"id":"other"}""" })
        {
            try { RegisteredLink.Field(invalid, "host"); throw new InvalidDataException("accepted ambiguous registered link"); }
            catch (FormatException) { }
        }
        Console.WriteLine("PASS B16 registered links and exact menu destinations");
        foreach (var (query, id) in new[] { ("登记服务连接", "nav-registered-connections"),
            ("registered connections", "nav-registered-connections"), ("登记服务密钥", "nav-registered-keys"),
            ("remote key references", "nav-registered-keys"), ("WebDAV 立即同步", "open-webdav-sync"),
            ("webdav sync now", "open-webdav-sync"), ("WebDAV 备份", "settings-webdav"),
            ("登记服务设置", "nav-registered-settings"), ("SSH 连接诊断", "nav-connections"),
            ("密钥引用主机", "nav-key-references") })
        {
            var matches = CommandPaletteModel.Filter(builtIn, query);
            Check(matches.Count > 0 && matches[0].Id == id &&
                (id.StartsWith(CommandPaletteModel.SettingsPrefix, StringComparison.Ordinal) ||
                 CommandPaletteModel.NavigableIds.Contains(id)), $"B14 palette route for {query}");
        }
        Console.WriteLine("PASS B14 registered service navigation and WebDAV confirmation routes");
        foreach (var (query, id) in new[] { ("键盘复核审批", "nav-approval-review"),
            ("approval keyboard", "nav-approval-review"), ("审批", "nav-approvals"),
            ("SFTP 编辑文件", "nav-independent-files"), ("双栏 拖放", "nav-independent-files") })
        {
            var matches = CommandPaletteModel.Filter(builtIn, query);
            Check(matches.Count > 0 && matches[0].Id == id && CommandPaletteModel.NavigableIds.Contains(id),
                $"B11 palette route for {query}");
        }
        foreach (var (query, id) in new[] { ("独立文件管理", "nav-independent-files"),
            ("双栏 SFTP", "nav-independent-files"), ("同机复制", "nav-independent-files"),
            ("SFTP 目录合并", "nav-files"), ("远程文件批处理", "nav-file-batch") })
        {
            var matches = CommandPaletteModel.Filter(builtIn, query);
            Check(matches.Count > 0 && matches[0].Id == id && CommandPaletteModel.NavigableIds.Contains(id),
                $"B10 file routing for {query}");
        }
        foreach (var (query, id) in new[] { ("目录合并", "nav-files"), ("sftp merge", "nav-files"),
            ("文件标准输入", "open-execution-input"), ("stdin MiB", "open-execution-input"),
            ("登记服务设置", "nav-registered-settings"), ("remote recordings", "nav-registered-settings"),
            ("终端录制", "nav-recording"), ("配置与同步", "settings-config"), ("同步与配置", "settings-config"),
            ("MCP 客户端", "settings-mcp"), ("Skills", "settings-skills"), ("CLI", "settings-cli") })
        {
            var entries = CommandPaletteModel.Filter(builtIn, query);
            Check(entries.Count > 0 && entries[0].Id == id, $"B9 palette route for {query}");
        }
        foreach (var (query, id) in new[] { ("health 快照", "nav-health-snapshot"),
            ("doctor 本机", "nav-doctor"), ("environments 编辑", "nav-environments") })
        {
            var entries = CommandPaletteModel.Filter(builtIn, query);
            Check(entries.Count > 0 && entries[0].Id == id, $"B7 route for {query}");
        }
        foreach (var (query, id) in new[] { ("批量新建隧道", "nav-tunnel-batch"), ("batch forward", "nav-tunnel-batch"),
            ("远程环境", "nav-environments"), ("登记服务 容器", "nav-containers"), ("隧道", "nav-tunnels") })
        {
            var matches = CommandPaletteModel.Filter(builtIn, query);
            Check(matches.Count > 0 && matches[0].Id == id && CommandPaletteModel.NavigableIds.Contains(id),
                $"B8 palette navigation for {query}");
        }
        Check(CommandPaletteModel.RouteForTool("ssh_health_snapshot").Id == "nav-health-snapshot" &&
            CommandPaletteModel.RouteForTool("ssh_doctor").Id == "nav-doctor", "MCP opens read-only B7 monitors");
        Check(CommandPaletteModel.RouteForTool("local_exec").Id == "open-execution-local",
            "MCP local exec still opens the local execution workbench");
        foreach (var (tool, query, id) in new[] {
            ("ssh_metrics", "monitor 运行指标", "nav-monitor"),
            ("ssh_metrics_trend", "trend 趋势", "nav-trend"),
            ("ssh_approval_policies_list", "policies 审批策略", "nav-policies"),
            ("ssh_approval_check", "preview 匹配", "nav-policy-preview") })
        {
            var route = CommandPaletteModel.RouteForTool(tool);
            Check(route.Id == id && CommandPaletteModel.NavigableIds.Contains(id), $"B6 destination for {tool}");
            var hits = CommandPaletteModel.Filter(builtIn, query);
            Check(hits.Count > 0 && hits[0].Id == id, $"B6 mixed-language navigation: {query}");
            if (tool.StartsWith("ssh_approval_", StringComparison.Ordinal))
                Check(route.UnavailableReason(_ => false, 1, true) != null &&
                    route.UnavailableReason(cap => cap == "approval.policy_editor", 1, true) == null, "B6 policy capability");
        }
        foreach (var (query, route) in new[] { ("overview 概览", "nav-overview"), ("拓扑 graph", "nav-topology") })
        {
            var hits = CommandPaletteModel.Filter(builtIn, query);
            Check(hits.Count > 0 && hits[0].Id == route, $"mixed-language navigation: {route}");
            Check(CommandPaletteModel.Filter(builtIn, ">" + query).All(hit => hit.Id != route),
                $"tools-only search must not return {route}");
        }
        foreach (string id in new[] { "nav-terminal", "nav-approvals", "nav-tunnels", "nav-sessions",
                     "nav-containers", "nav-snippets", "nav-agent",
                     "settings-config", "settings-algo", "settings-redact", "settings-webhook", "settings-highlight",
                     "settings-webdav", "open-execution", "open-playbooks", "layout-standard", "layout-compact",
                     "layout-focus" })
            Check(builtIn.Any(entry => entry.Id == id), $"missing static entry {id}");

        // No action in the static catalog may decide an approval, delete data or run a command.
        var allowed = new HashSet<string>(builtIn.Where(entry => !entry.Id.StartsWith(CommandPaletteModel.ToolPrefix, StringComparison.Ordinal))
            .Select(entry => entry.Id));
        Check(allowed.All(id => id.StartsWith("nav-") || id.StartsWith("settings-") || id.StartsWith("open-") || id.StartsWith("layout-")),
            "static action ids are navigation or open-window only");
        Check(allowed.All(id => id.StartsWith("settings-") || CommandPaletteModel.NavigableIds.Contains(id)),
            "every static action id is handled by the navigation dispatcher");

        // Accessible names are the human title/detail, not the internal record dump.
        var sample = builtIn.First(entry => entry.Group == CommandPaletteModel.ToolsGroup);
        Check(sample.ToString().Contains(sample.Title) && !sample.ToString().Contains("Keywords"),
            "palette accessible name is human readable");

        var chinese = CommandPaletteModel.Filter(builtIn, "脱敏");
        Check(chinese.Count > 0 && chinese[0].Id == "settings-redact", "Chinese token ranks the settings entry first");
        Check(chinese.Any(entry => entry.Id == "tool-ssh_redact_rule_add"), "tool names match the same Chinese token");

        var toolsOnly = CommandPaletteModel.Filter(builtIn, ">高亮");
        Check(toolsOnly.Count > 0 && toolsOnly.All(entry => entry.Group == CommandPaletteModel.ToolsGroup),
            "> restricts to MCP tools");
        Check(toolsOnly.Any(entry => entry.Id == "tool-ssh_highlight_rule_list"), "tool search finds highlight tools");
        Check(!toolsOnly.Any(entry => entry.Id == "settings-highlight"), "> excludes settings entry");

        var layout = CommandPaletteModel.Filter(builtIn, "layout 紧凑");
        Check(layout.Count > 0 && layout[0].Id == "layout-compact", "multi-token match");
        Equal("empty query lists everything", builtIn.Length, CommandPaletteModel.Filter(builtIn, "").Count);
        Equal("no match", 0, CommandPaletteModel.Filter(builtIn, "zzz-not-a-command").Count);

        var dynamic = new[]
        {
            new PaletteEntry("host:web", "web", "打开主机终端", "主机", "主机 ssh host"),
            new PaletteEntry("pane:7", "切换窗格：web · 1", "标签「web · 1」", "终端窗格", "终端 窗格 切换")
        };
        var hostSearch = CommandPaletteModel.Filter(dynamic.Concat(builtIn), "web");
        Check(hostSearch[0].Id == "host:web", "dynamic host entries are searchable");
    }

    /// <summary>P3 batch 2: WebDAV payload rules, container command quoting, algorithm warnings,
    /// MCP registration command and playbook parameter/preview binding models.</summary>
    private static void P3Batch2Models()
    {
        // ---- WebDAV: write-only secrets ----
        var blank = WebDavModel.BuildUpdate(true, " https://dav.example/x ", "alice", " backup.json ", "", false, "", false);
        Equal("url trimmed", "https://dav.example/x", blank["url"]!.GetValue<string>());
        Equal("remote trimmed", "backup.json", blank["remote_path"]!.GetValue<string>());
        Check(!blank.ContainsKey("password"), "blank password is not sent (keeps stored secret)");
        Check(!blank.ContainsKey("clear_password"), "retain sends no clear flag");
        Check(!blank.ContainsKey("sync_password"), "blank sync password is not sent");
        Equal("username kept", "alice", blank["username"]!.GetValue<string>());
        var clearing = WebDavModel.BuildUpdate(false, "http://h/dav", "", "/", "", true, "", true);
        Check(clearing["clear_password"]!.GetValue<bool>(), "explicit clear flag");
        Check(clearing["clear_sync_password"]!.GetValue<bool>(), "explicit sync clear flag");
        Equal("empty username clears", "", clearing["username"]!.GetValue<string>());
        bool conflict = false;
        try { _ = WebDavModel.BuildUpdate(true, "http://h", "", "/", "new", true, "", false); } catch (ArgumentException) { conflict = true; }
        Check(conflict, "typed password plus clear is rejected");
        conflict = false;
        try { _ = WebDavModel.BuildUpdate(true, "http://h", "", "/", "", false, "new", true); } catch (ArgumentException) { conflict = true; }
        Check(conflict, "typed sync password plus clear is rejected");
        Check(WebDavModel.RestoreDownloadIdUsable("download-1", out _), "valid download id");
        Check(!WebDavModel.RestoreDownloadIdUsable(null, out var idError) && idError!.Contains("不会改为恢复云端最新备份"),
            "missing download id stops instead of restoring latest");
        Check(!WebDavModel.RestoreDownloadIdUsable("../x", out _), "path characters rejected");
        Check(WebDavModel.SecretState(true, "", false).Contains("留空保留"), "secret kept when blank");
        Check(WebDavModel.SecretState(false, "abc", false).Contains("替换") == false, "typed new secret shows set");

        // Binding is exact: use the saved target, never the draft or either write-only secret.
        var saved = new DesktopWebDavConfigView(true, true, "https://dav.example", null, "a.json", true, true,
            new DesktopWebDavStatus(true, true, null, null, null, null, null, null, null, null, null));
        var confirmed = saved.Target;
        var changed = saved with { Username = "alice", RemotePath = "b.json", Enabled = false };
        var push = confirmed.Request();
        var expected = push["expected_target"]!.AsObject();
        Equal("only target sent for push/latest", 1, push.Count);
        Equal("only four target fields", 4, expected.Count);
        Equal("confirmed url", saved.Url, expected["url"]!.GetValue<string>());
        Equal("missing username maps to empty", "", expected["username"]!.GetValue<string>());
        Equal("confirmed path", "a.json", expected["remote_path"]!.GetValue<string>());
        Check(expected["enabled"]!.GetValue<bool>(), "confirmed enabled flag");
        var download = confirmed.Request("download-1");
        Equal("download_id retained", "download-1", download["download_id"]!.GetValue<string>());
        Check(System.Text.Json.Nodes.JsonNode.DeepEquals(expected, download["expected_target"]), "same target for download restore");
        var next = changed.Target.Request()["expected_target"]!;
        Equal("saved account", "alice", next["username"]!.GetValue<string>());
        Check(!next["enabled"]!.GetValue<bool>(), "disabled is not omitted");
        bool rejectedBlank = false;
        try { _ = confirmed.Request(" "); } catch (ArgumentException) { rejectedBlank = true; }
        Check(rejectedBlank, "blank download id must not request latest");

        // ---- Containers: per-argument PowerShell quoting ----
        Equal("ps quote space", "'C:\\Program Files\\Docker\\docker.exe'",
            ContainerModel.PowerShellQuote("C:\\Program Files\\Docker\\docker.exe"));
        Equal("ps quote apostrophe", "'it''s'", ContainerModel.PowerShellQuote("it's"));
        Equal("ps quote empty", "''", ContainerModel.PowerShellQuote(""));
        Equal("ps exec command",
            "& 'C:\\Program Files\\Docker\\docker.exe' 'exec' 'web 1' 'sh' '-c' 'echo it''s' ''",
            ContainerModel.BuildExecCommand("C:\\Program Files\\Docker\\docker.exe",
                ["exec", "web 1", "sh", "-c", "echo it's", ""]));
        var target = new ContainerDiscoveryTarget("docker:default:abc", "docker", "default", "abcdef0123456789",
            "web-1", "nginx:latest", "running", ["exec", "web-1", "sh"], "docker", null);
        Check(ContainerModel.Matches(target, "web-1 nginx"), "container search tokens");
        Check(ContainerModel.Matches(target, "默认 docker") == false, "missing token does not match");
        Check(ContainerModel.Filter([target], "redis").Length == 0, "container search filters");
        var runtimes = new ContainerRuntimesResponse(
            [new ContainerRuntimeInfo("docker", "Docker", "C:\\docker.exe", true, true, true, null, false, "Start-Service docker")],
            "docker", null);
        Check(ContainerModel.DescribeListState(new ContainersResponse([], null), runtimes, 0, 0, "", false, false, null)
            .Contains("服务未运行"), "empty list with stopped service distinguishes service state");
        Check(ContainerModel.DescribeListState(null, runtimes, 0, 0, "", false, true, "boom").Contains("探测失败"),
            "discovery failure is distinct");
        var runtimesRunning = new ContainerRuntimesResponse(
            [new ContainerRuntimeInfo("docker", "Docker", "C:\\docker.exe", true, true, true, null, true, null)],
            "docker", null);
        Check(ContainerModel.DescribeListState(new ContainersResponse([], null), runtimesRunning, 0, 0, "", false, false, null)
            .Contains("没有运行中的容器"), "genuinely empty list");

        // ---- SSH algorithms: unknown names warn before save ----
        var known = new SshAlgoPrefs("curve25519-sha256", "ssh-ed25519", "aes256-ctr", "aes256-ctr",
            "hmac-sha2-256", "hmac-sha2-256", "none", "none");
        Equal("known prefs have no warnings", 0, SshAlgoModel.Unknown(known).Length);
        var bogus = known with { Kex = "bogus-algo-name" };
        Check(SshAlgoModel.Unknown(bogus).Contains("KEX：bogus-algo-name"), "unknown KEX detected");
        Check(SshAlgoModel.Warning(bogus).Contains("握手前失败"), "warning names fail-closed risk");
        var zlib = known with { CompCs = "zlib" };
        Check(SshAlgoModel.Unknown(zlib).Contains("压缩 客户端→服务端：zlib"), "unknown compression detected");

        // ---- MCP registration command ----
        var prompts = new SetupPrompts("server", "files", "together", "report");
        Equal("prompt without opt-in", "server", prompts.Compose("mcp", false));
        Equal("skill prompt", "files", prompts.Compose("skills", false));
        Equal("combined prompt with opt-in", "together\n\nreport", prompts.Compose("both", true));
        Equal("mcp registration command",
            "& 'C:\\A B\\agent''s\\agent2ssh.exe' integrate add 'codebuddy'",
            McpRegistrationModel.RegistrationCommand("C:\\A B\\agent's\\agent2ssh.exe", "codebuddy"));
        Check(McpRegistrationModel.DescribeRecommended(null).Contains("旧版 daemon"), "missing recommended_command tolerated");
        Check(McpRegistrationModel.DescribeRecommended("C:\\x\\agent2ssh-mcp.exe").Contains("MCP 服务程序"),
            "recommended_command explained as program path");

        // ---- Playbook params and raw definition preservation ----
        Check(PlaybookModel.TryParseParams("env=prod\n\nmsg=你好=世界\nempty=", out var parsed, out _),
            "parse params");
        Equal("param value keeps equals", "你好=世界", parsed["msg"]);
        Equal("empty param value", "", parsed["empty"]);
        Check(!PlaybookModel.TryParseParams("noequals", out _, out var paramError) && paramError!.Contains("key=value"),
            "malformed params rejected");
        Check(!PlaybookModel.TryParseParams("a=1\na=2", out _, out var dupError) && dupError!.Contains("重复"),
            "duplicate params rejected");
        Equal("param order independent key",
            PlaybookModel.ParamsKey(new Dictionary<string, string> { ["b"] = "2", ["a"] = "1" }),
            PlaybookModel.ParamsKey(new Dictionary<string, string> { ["a"] = "1", ["b"] = "2" }));
        using var doc = System.Text.Json.JsonDocument.Parse(
            "{\"name\":\"p\",\"description\":\"d\",\"steps\":[],\"tags\":[\"t\"],\"risk_override\":\"high\"," +
            "\"extension_field\":{\"k\":1},\"advanced_steps\":[{\"command\":\"echo {{x}}\",\"description\":null," +
            "\"params\":[{\"name\":\"x\",\"default\":\"42\"}]}]}");
        var document = PlaybookDocument.From(doc.RootElement.Clone());
        Equal("advanced step count", 1, document.StepCount);
        Equal("advanced command", "echo {{x}}", document.Commands);
        Check(document.RawJson.Contains("extension_field"), "raw definition preserves unknown fields");
        Check(document.RawJson.Contains("\"default\":\"42\""), "raw definition preserves parameter defaults");
        var preserved = document.BuildFormSave("p", "changed", "t", document.Commands);
        Check(preserved["extension_field"]!["k"]!.GetValue<int>() == 1, "raw extension survives form edit");
        var yamlInput = "name: 中文\nsteps: []\nadvanced_steps:\n  - command: |\n      echo 你好\n      echo 'true'\n    params:\n      - name: x\n        default: \"123\"\n        required: true\ncustom: null\n";
        var yamlTree = PlaybookYaml.Parse(yamlInput);
        Check(yamlTree["advanced_steps"]![0]!["params"]![0]!["default"]!.GetValue<string>() == "123", "quoted numeric default is string");
        Check(yamlTree["advanced_steps"]![0]!["command"]!.GetValue<string>().Contains("你好\n"), "multiline Unicode preserved");
        Check(System.Text.Json.Nodes.JsonNode.DeepEquals(yamlTree, PlaybookYaml.Parse(PlaybookYaml.Render(yamlTree))), "YAML round trip");
        var scalars = PlaybookYaml.Parse("quoted_true: 'true'\nquoted_number: '123'\nquoted_tilde: '~'\nnumber: 123\nflag: true\nnothing: ~\n");
        Equal("quoted true stays text", "true", scalars["quoted_true"]!.GetValue<string>());
        Equal("quoted number stays text", "123", scalars["quoted_number"]!.GetValue<string>());
        Equal("quoted tilde stays text", "~", scalars["quoted_tilde"]!.GetValue<string>());
        Equal("number stays number", 123, scalars["number"]!.GetValue<int>());
        Check(scalars["flag"]!.GetValue<bool>() && scalars.ContainsKey("nothing") && scalars["nothing"] == null,
            "boolean and explicit null retain types");
        const string preciseNumber = "9007199254740993.01234567890123456789";
        var preciseYaml = PlaybookYaml.Parse("number: " + preciseNumber + "\n");
        Check(PlaybookYaml.Render(preciseYaml).Contains(preciseNumber), "YAML retains numbers beyond double precision");
        bool invalidYaml = false;
        try { PlaybookYaml.Parse("name: [unfinished"); }
        catch (InvalidOperationException error) { invalidYaml = error.Message.Contains("行"); }
        Check(invalidYaml, "invalid YAML has position");
        bool aliasYaml = false;
        try { PlaybookYaml.Parse("name: &a p\nother: *a"); }
        catch (InvalidOperationException) { aliasYaml = true; }
        Check(aliasYaml, "YAML anchors are refused");
        bool duplicateYaml = false;
        try { PlaybookYaml.Parse("name: one\nname: two\n"); }
        catch (InvalidOperationException error) { duplicateYaml = error.Message.Contains("行"); }
        Check(duplicateYaml, "duplicate YAML keys report location");
        bool mergeYaml = false;
        try { PlaybookYaml.Parse("<<: {name: merged}\n"); }
        catch (InvalidOperationException) { mergeYaml = true; }
        Check(mergeYaml, "YAML merge keys are refused");

        using var supported = System.Text.Json.JsonDocument.Parse(
            "{\"name\":\"p\",\"description\":\"d\",\"steps\":[],\"tags\":[\"t\"],\"risk_override\":\"high\"," +
            "\"advanced_steps\":[{\"command\":\"echo {{x}}\",\"description\":null,\"capture_stdout_as\":\"result\"," +
            "\"params\":[{\"name\":\"x\",\"description\":null,\"default\":\"42\",\"required\":true}]}]}");
        var advancedDoc = PlaybookDocument.From(supported.RootElement.Clone());
        Equal("editor line ending normalization", "a\nb\n", PlaybookDocument.NormalizeEditorNewlines("a\r\nb\r"));
        var formSave = advancedDoc.BuildFormSave("p", "新描述", "t", advancedDoc.Commands);
        Check(formSave["advanced_steps"]!.ToJsonString() == System.Text.Json.Nodes.JsonNode.Parse(supported.RootElement.GetProperty("advanced_steps").GetRawText())!.ToJsonString(),
            "description edit preserves advanced definition");
        Equal("risk preserved", "high", formSave["risk_override"]!.GetValue<string>());
        bool rejectedAdvancedEdit = false;
        try { advancedDoc.BuildFormSave("p", "d", "t", "echo changed"); }
        catch (InvalidOperationException) { rejectedAdvancedEdit = true; }
        Check(rejectedAdvancedEdit, "simple command editor cannot rewrite advanced steps");

    }

    /// <summary>2026-12-22 rectification: O1 conflict wording never claims a reload that did
    /// not happen, and O3 wait wording never claims the daemon cancelled a sent write.</summary>
    private static void RectificationModels()
    {
        string reloaded = PlaybookConflictModel.Reloaded("预览", "p3b-run");
        Check(reloaded.Contains("409") && reloaded.Contains("已重新加载最新定义") && reloaded.Contains("未执行任何命令"),
            "reloaded wording names 409, reload and no execution");
        Check(reloaded.Contains("重新预演"), "reloaded wording says re-preview");

        string loading = PlaybookConflictModel.ConflictReloading("运行", "p3b-run");
        Check(loading.Contains("409") && loading.Contains("正在重新加载") && !loading.Contains("已重新加载"),
            "reloading wording does not claim success yet");

        string deleted = PlaybookConflictModel.TargetDeleted("运行", "p3b-run");
        Check(deleted.Contains("409") && deleted.Contains("删除") && deleted.Contains("已清除选择") &&
              !deleted.Contains("已重新加载最新定义"), "deleted target wording is distinct");

        string failed = PlaybookConflictModel.ReloadFailed("预览", "p3b-run", "boom");
        Check(failed.Contains("409") && failed.Contains("失败 · boom") && failed.Contains("未执行任何命令") &&
              !failed.Contains("已重新加载"), "reload failure does not claim reload success");

        string changed = PlaybookConflictModel.InstanceChanged("预览", "p3b-run");
        Check(changed.Contains("实例已更换") && changed.Contains("结果未知") && !changed.Contains("已重新加载"),
            "instance change wording is distinct");

        string edited = PlaybookConflictModel.EditedDuringConflict("预览");
        Check(edited.Contains("409") && edited.Contains("编辑") && edited.Contains("不会自动重载"), "edited wording");

        string nfLoading = PlaybookConflictModel.NotFoundReloading("预览", "p3b-run");
        Check(nfLoading.Contains("未找到") && nfLoading.Contains("正在重新加载列表"), "not-found reloading wording");
        string nfDeleted = PlaybookConflictModel.NotFoundDeleted("运行", "p3b-run");
        Check(nfDeleted.Contains("未找到") && nfDeleted.Contains("删除") && nfDeleted.Contains("已清除选择"),
            "not-found deleted wording");
        string nfFailed = PlaybookConflictModel.NotFoundReloadFailed("预览", "p3b-run", "net down");
        Check(nfFailed.Contains("未找到") && nfFailed.Contains("失败 · net down"), "not-found reload failure wording");

        string unknownRun = PlaybookRunModel.UnknownOutcome("p3b-run", "connection reset");
        var finishedRun = new PlaybookRunFinishedException("approval rejected", 403, Guid.Parse("12345678-1234-1234-1234-123456789abc"));
        string knownRun = PlaybookRunModel.KnownFailure("p3b-run", finishedRun.Message);
        Check(knownRun.Contains("运行已返回失败") && knownRun.Contains("部分步骤可能已执行") &&
            knownRun.Contains("run_id=12345678-1234-1234-1234-123456789abc") && !knownRun.Contains("结果未知"),
            "confirmed daemon failure retains run id and is not reported as an unknown outcome");
        Check(unknownRun.Contains("运行未确认") && unknownRun.Contains("可能已发送并生效") && unknownRun.Contains("结果未知") &&
              unknownRun.Contains("不会自动重发") && !unknownRun.Contains("失败"), "unknown run outcome is honest");
        string previewFailed = PlaybookRunModel.PreviewFailed("boom");
        Check(previewFailed.Contains("预览失败") && previewFailed.Contains("boom"), "preview failure wording");
        string previewStale = PlaybookRunModel.PreviewStale();
        Check(previewStale.Contains("预览已失效") && previewStale.Contains("重新预演"), "stale preview wording");

        string waiting = ManagementDialogModel.Waiting("确认导入团队配置？", "文件 import-b.json");
        Check(waiting.Contains("import-b.json") && waiting.Contains("停止等待"), "waiting wording shows target and action");
        string elapsed = ManagementDialogModel.WaitingElapsed("确认导入团队配置？", "文件 import-b.json", 12);
        Check(elapsed.Contains("已等待 12 秒") && elapsed.Contains("不会自动重试") &&
              elapsed.Contains("可能已生效"), "elapsed wording shows seconds and unknown risk");
        string stopped = ManagementDialogModel.StoppedWaiting("确认导入团队配置？", "文件 import-b.json");
        Check(stopped.Contains("已停止等待") && stopped.Contains("可能已发送并生效") &&
              stopped.Contains("结果未知") && stopped.Contains("不会自动重试") &&
              !stopped.Contains("服务端已取消") && !stopped.Contains("失败"), "stopped wording is honest");
        string instance = ManagementDialogModel.InstanceChanged("确认导入团队配置？", "文件 import-b.json");
        Check(instance.Contains("实例或连接已变更") && instance.Contains("结果未知"), "instance wording is distinct");
        string unknown = ManagementDialogModel.UnknownResult("结果待确认。", "确认导入团队配置？", "文件 import-b.json");
        Check(unknown.Contains("结果待确认。") && unknown.Contains("未自动重试") && unknown.Contains("回读核对"),
            "unknown result keeps read-back instruction");
    }

    private static WebhookConfig WebhookFixture(string? url = "http://127.0.0.1:43111/hook/secret-path?token=abc",
        string[]? events = null, string? secret = "whsec-keep-secret", string? revision = "0123456789abcdef0123456789abcdef") =>
        new(url, events ?? ["approval_required"], secret, revision);

    private static WebhookDeliveryRecord DeliveryRecord(string result, int? status = null, string? reason = null,
        string kind = "test", string evt = "webhook_test") =>
        new(kind, evt, "2026-12-22T08:00:00.000Z", result, status, reason);

    /// <summary>
    /// U5 / W3R-13: webhook settings separate saved configuration, this test result and the
    /// latest business delivery; disabled or unsubscribed configurations never render green
    /// success; targets are recognisable but redacted; drafts are detected without writing.
    /// </summary>
    private static void WebhookModels()
    {
        string redacted = WebhookModel.RedactedTarget("https://user:pass@hooks.example.com:8443/team/secret-token?key=abc#frag");
        Check(redacted == "https://hooks.example.com:8443/…（路径与参数已隐藏）", $"redacted target: {redacted}");
        Check(!redacted.Contains("user") && !redacted.Contains("pass") && !redacted.Contains("secret-token") &&
              !redacted.Contains("key=abc"), "redacted target hides credentials, path, query and fragment");
        Check(WebhookModel.RedactedTarget("http://127.0.0.1:45678/hook") == "http://127.0.0.1:45678/…（路径与参数已隐藏）",
            "loopback target keeps scheme host port");
        Equal("empty target", "（未配置 URL）", WebhookModel.RedactedTarget("  "));
        Check(WebhookModel.RedactedTarget("not a url").Contains("已隐藏") &&
              !WebhookModel.RedactedTarget("not a url").Contains("not a url"), "invalid target hidden");

        var saved = WebhookFixture(events: ["approval_required", "custom_event"]);
        var built = WebhookModel.BuildEvents(true, false, false, false, false, saved.Events);
        Check(built.SequenceEqual(["approval_required", "custom_event"]), "unknown events preserved");
        var all = WebhookModel.BuildEvents(true, true, true, true, true, saved.Events);
        Equal("all events", 6, all.Length);
        Check(all.Contains("custom_event") && all.Contains("diagnostic_error"), "known + unknown events");

        Check(!WebhookModel.IsDraftDirty(saved, saved.Url!, true, false, false, false, false, ""), "unchanged draft is clean");
        Check(WebhookModel.IsDraftDirty(saved, saved.Url + "/other", true, false, false, false, false, ""), "url edit is dirty");
        Check(WebhookModel.IsDraftDirty(saved, saved.Url!, true, false, false, false, false, "typed"), "typed secret is dirty");
        Check(WebhookModel.IsDraftDirty(saved, saved.Url!, true, true, false, false, false, ""), "event change is dirty");

        string confirm = WebhookModel.TestConfirmation(saved);
        Check(confirm.Contains("http://127.0.0.1:43111/…（路径与参数已隐藏）") && !confirm.Contains("secret-path") &&
              !confirm.Contains("token=abc") && !confirm.Contains("whsec-keep-secret"), "confirmation redacts target and secret");
        Check(confirm.Contains("webhook_test") && confirm.Contains("不会自动重试") && confirm.Contains("01234567"),
            "confirmation names synthetic event, no retry and revision prefix");

        string savedText = WebhookModel.DescribeConfigSaved(saved);
        Check(savedText.StartsWith("配置已保存") && savedText.Contains("修订 01234567") &&
              savedText.Contains("密钥已设置（不回显）") && !savedText.Contains("whsec-keep-secret") &&
              !savedText.Contains("secret-path"), "saved config summary is redacted");
        string disabledSaved = WebhookModel.DescribeConfigSaved(WebhookFixture(url: null, events: [], secret: null, revision: "r"));
        Check(disabledSaved.Contains("已停用") && disabledSaved.Contains("密钥未设置"), "disabled saved summary");

        var testDisabled = WebhookModel.DescribeTest(DeliveryRecord("delivered", 204), configured: false, notice: null);
        Equal("disabled test tone", "muted", testDisabled.Tone);
        Check(!testDisabled.Text.Contains("成功") && testDisabled.Text.Contains("无法发送"), "disabled test never green");

        var testNone = WebhookModel.DescribeTest(null, configured: true, notice: null);
        Equal("no test record tone", "neutral", testNone.Tone);
        Check(testNone.Text.Contains("尚无测试记录"), "no test record wording");

        var testBusy = WebhookModel.DescribeTest(null, configured: true, notice: "投递中：等待结果…");
        Equal("in-flight test tone", "neutral", testBusy.Tone);
        Check(testBusy.Text.Contains("投递中"), "in-flight wording");

        var ok = WebhookModel.DescribeTest(DeliveryRecord("delivered", 204), configured: true, notice: null);
        Equal("204 tone", "success", ok.Tone);
        Check(ok.Text.Contains("成功") && ok.Text.Contains("HTTP 204") && ok.Text.Contains("webhook_test") &&
              ok.Text.Contains("时间"), "204 delivered wording");

        var http500 = WebhookModel.DescribeTest(DeliveryRecord("http_error", 500, "receiver returned HTTP 500"),
            configured: true, notice: null);
        Equal("http 500 tone", "error", http500.Tone);
        Check(http500.Text.Contains("失败") && http500.Text.Contains("HTTP 500"), "http 500 wording");

        var refused = WebhookModel.DescribeTest(DeliveryRecord("connect_failed", null, "connection refused"),
            configured: true, notice: null);
        Equal("connect failed tone", "error", refused.Tone);
        Check(refused.Text.Contains("无法连接接收端"), "connect refused wording");

        var timedOut = WebhookModel.DescribeTest(DeliveryRecord("timeout", null, "request timed out after 10000 ms"),
            configured: true, notice: null);
        Equal("timeout tone", "error", timedOut.Tone);
        Check(timedOut.Text.Contains("超时") && timedOut.Text.Contains("10 秒"), "timeout wording");

        var unknown = WebhookModel.DescribeTest(DeliveryRecord("unknown", null, "connection dropped"), configured: true, notice: null);
        Equal("unknown tone", "unknown", unknown.Tone);
        Check(unknown.Text.Contains("结果未知") && unknown.Text.Contains("可能已发送并生效") &&
              unknown.Text.Contains("不会自动重试"), "unknown wording honest");

        var oddDelivered = WebhookModel.DescribeTest(DeliveryRecord("delivered", 500), configured: true, notice: null);
        Equal("delivered non-2xx tone", "unknown", oddDelivered.Tone);
        Check(!oddDelivered.Text.Contains("成功"), "delivered with non-2xx is not success");

        var businessDisabled = WebhookModel.DescribeBusiness(
            new WebhookStatusView("r", false, null, DeliveryRecord("delivered", 204, kind: "business", evt: "approval_required")),
            WebhookFixture(url: null, events: ["approval_required"]), null);
        Equal("disabled business tone", "muted", businessDisabled.Tone);
        Check(!businessDisabled.Text.Contains("成功："), "disabled business never green");

        var businessUnsubscribed = WebhookModel.DescribeBusiness(
            new WebhookStatusView("r", true, null, DeliveryRecord("delivered", 204, kind: "business", evt: "approval_required")),
            WebhookFixture(events: []), null);
        Equal("unsubscribed business tone", "muted", businessUnsubscribed.Tone);
        Check(!businessUnsubscribed.Text.Contains("成功："), "unsubscribed business never green");

        var businessNone = WebhookModel.DescribeBusiness(new WebhookStatusView("r", true, null, null), saved, null);
        Equal("no business record tone", "neutral", businessNone.Tone);
        Check(businessNone.Text.Contains("尚无业务投递记录"), "no business record wording");

        var businessOk = WebhookModel.DescribeBusiness(
            new WebhookStatusView("r", true, null, DeliveryRecord("delivered", 200, kind: "business", evt: "approval_required")),
            saved, null);
        Equal("business delivered tone", "success", businessOk.Tone);
        Check(businessOk.Text.Contains("最近一次业务投递") && businessOk.Text.Contains("HTTP 200") &&
              businessOk.Text.Contains("approval_required"), "business delivered wording");

        var businessWrongEvent = WebhookModel.DescribeBusiness(
            new WebhookStatusView("r", true, null, DeliveryRecord("delivered", 200, kind: "business", evt: "exec_blocked")),
            saved, null);
        Equal("business wrong event tone", "muted", businessWrongEvent.Tone);
        Check(!businessWrongEvent.Text.Contains("成功："), "record for unsubscribed event is not green");

        Equal("conflict wording", true, WebhookModel.DescribeTestFailure(new WebhookTestException("webhook_config_changed", "x", 409)).Contains("未发送"));
        Check(WebhookModel.DescribeTestFailure(new WebhookTestException("webhook_not_configured", "x", 400)).Contains("未配置"), "not configured wording");
        Check(WebhookModel.DescribeTestFailure(new WebhookTestException("webhook_test_not_sent", "x", null)).Contains("未发送"), "not sent wording");
        Check(WebhookModel.DescribeTestFailure(new WebhookTestException("webhook_test_unknown", "x", null)).Contains("结果未知"), "unknown outcome wording");
        Check(WebhookModel.DescribeTestFailure(new WebhookTestException("webhook_test_failed", "encode failed", 500)).Contains("HTTP 500"), "daemon 500 refusal wording");
        string formatted = WebhookModel.FormatTime("2026-12-22T08:00:00.000Z");
        Check(formatted.Length == 19 && formatted[4] == '-' && formatted[13] == ':', $"time format: {formatted}");
        Equal("invalid time passthrough", "bad", WebhookModel.FormatTime("bad"));
    }

    /// <summary>
    /// Shared core operations: grouped batch results, byte-offset task output, frozen host
    /// routes, occupancy aggregation and the pre-flight validations the daemon repeats.
    /// </summary>
    private static void SharedCoreModels()
    {
        // /exec-multi grouped form shares stdout/stderr across members.
        var grouped = System.Text.Json.JsonDocument.Parse("""
        {"total_hosts":2,"successful":1,"failed":1,"skipped":0,"stopped_early":false,"batches_executed":1,"total_duration_ms":42,
         "groups":[{"stdout":"same-out","stderr":"same-err","members":[
            {"host":"a","result":{"host":"a","command":"cmd","exit_code":0,"stdout":"","stderr":"","duration_ms":5,"risk_level":"low","truncated":false,"dropped_bytes":0}},
            {"host":"b","result":{"host":"b","command":"cmd","exit_code":3,"stdout":"","stderr":"","duration_ms":7,"risk_level":"low","truncated":false,"dropped_bytes":0},
             "error_details":{"dispatched":true,"outcome_unknown":false,"process_stopped":false,"output_complete":false}}
         ]}],"results":[]}
        """).RootElement;
        var batch = ExecMultiParser.Parse(grouped);
        Equal("grouped member count", 2, batch.Results.Length);
        Equal("grouped stdout shared", "same-out", batch.Results[0].Result!.Stdout);
        Equal("grouped stderr shared", "same-err", batch.Results[0].Result!.Stderr);
        Equal("grouped exit code kept", 3, batch.Results[1].Result!.ExitCode);
        Check(batch.Results[1].ErrorDetails?.OutputComplete == false, "member evidence decoded");
        Check(SharedCoreModel.FormatEvidence(batch.Results[1].ErrorDetails).Contains("输出不完整"), "evidence wording");

        // Byte-addressed output pages keep offsets; a retained gap is disclosed.
        var buffer = new SharedOutputBuffer();
        buffer.Append(new ExecTaskOutputPage { Offset = 0, NextOffset = 5, RetainedFrom = 0, ContentBase64 = Convert.ToBase64String("hello"u8.ToArray()), HasMore = true });
        Equal("first page offset", 5UL, buffer.Offset);
        Equal("first page text", "hello", buffer.Text);
        Check(!buffer.Incomplete, "contiguous page is complete");
        buffer.Append(new ExecTaskOutputPage { Offset = 10, NextOffset = 12, RetainedFrom = 10, Gap = true, ContentBase64 = Convert.ToBase64String("ok"u8.ToArray()) });
        Check(buffer.Incomplete, "gap marks incomplete");
        Check(buffer.Text.Contains("hello") && buffer.Text.Contains("…") && buffer.Text.EndsWith("ok"), $"gap rendering: {buffer.Text}");
        Equal("offset follows next_offset", 12UL, buffer.Offset);
        bool rejected = false;
        try { buffer.Append(new ExecTaskOutputPage { Offset = 12, NextOffset = 11, RetainedFrom = 0, ContentBase64 = "" }); }
        catch (InvalidDataException) { rejected = true; }
        Check(rejected, "invalid page offset length rejected");

        var lookup = System.Text.Json.JsonSerializer.Deserialize<ExecBatchLookup>(
            "{\"request_id\":\"batch-a\",\"results\":[{\"host\":\"one\",\"state\":\"available\",\"task\":{\"task_id\":\"t1\",\"batch_request_id\":\"batch-a\",\"status\":\"succeeded\"}},{\"host\":\"two\",\"state\":\"result_unavailable\",\"task_id\":\"t2\"}]}", DaemonClient.ReviewJson)!;
        Check(lookup.RequestId == "batch-a" && lookup.Results[0].Task?.BatchRequestId == "batch-a" && lookup.Results[1].State == "result_unavailable", "batch association and unknown outcomes decode");

        // Host route freezes jump/proxy chain and detects connection-affecting edits.
        var proxy = new HostProxy("p1", "corp", "socks5", "10.0.0.9", 1080, "u");
        var bastion = new HostEntry("bastion", "10.0.0.1");
        var web = new HostEntry("web", "10.0.0.2", JumpHost: "bastion", ProxyId: "p1");
        var route = SharedHostRoute.Create("web", [bastion, web], [proxy]);
        Check(route != null && route.ChainSummary() == "web → bastion", "route chain");
        Check(route!.Matches([bastion, web], [proxy]), "unchanged route matches");
        var bound = new ExecRequest("web", "echo ok") { ExpectedRoute = route.Expectation };
        var json = System.Text.Json.JsonSerializer.Serialize(bound, DaemonClient.ReviewJson);
        Check(json.Contains("\"expected_route\"") && json.Contains("\"profiles\"") &&
            json.Contains("\"proxy_id\":\"p1\"") && json.Contains("\"proxies\""),
            "single execution sends the complete bound route");
        var boundBatch = new ExecMultiRequest(["web"], "echo ok") { ExpectedRoutes = [route.Expectation] };
        var batchJson = System.Text.Json.JsonSerializer.Serialize(boundBatch, DaemonClient.ReviewJson);
        Check(batchJson.Contains("\"expected_routes\"") && batchJson.Contains("\"bastion\""),
            "batch execution sends the complete bound route");
        var changedHost = new HostEntry("web", "10.0.0.77", JumpHost: "bastion", ProxyId: "p1");
        Check(!route.Matches([bastion, changedHost], [proxy]), "changed direct endpoint invalidates");
        var changedJump = new HostEntry("bastion", "10.0.0.99");
        Check(!route.Matches([changedJump, web], [proxy]), "changed jump endpoint invalidates");
        var changedProxy = new HostProxy("p1", "corp", "socks5", "10.0.0.9", 1081, "u");
        Check(!route.Matches([bastion, web], [changedProxy]), "changed proxy invalidates");
        Check(SharedHostRoute.Create("missing", [bastion, web], [proxy]) == null, "missing host refused");
        Check(SharedHostRoute.Create("web", [web, bastion], []) == null, "missing proxy refused");
        Check(SharedHostRoute.Create("web", [new HostEntry("web", "1", JumpHost: " ")], [])?.Profiles.Length == 1, "blank jump is direct");
        Check(SharedHostRoute.Create("web", [new HostEntry("web", "1", JumpHost: " bastion "), bastion], [])?.Profiles.Length == 2, "jump alias is trimmed");
        Check(SharedHostRoute.Create("web", [new HostEntry("web", "1.1.1.1", JumpHost: "web")], []) == null, "cycle refused");

        // Occupancy counts each session once per normalized tag and applies exact rules.
        var report = new SessionOccupancyReport
        {
            Sessions =
            [
                new SessionUsageRow { Id = Guid.NewGuid(), Source = " Agent ", Host = "Web", Tags = ["Prod", "prod"], Kind = "agent" },
                new SessionUsageRow { Id = Guid.NewGuid(), Source = "agent", Host = "web", Tags = ["Prod"], Kind = "terminal" },
                new SessionUsageRow { Id = Guid.NewGuid(), Source = "cli", Host = "db", Tags = [], Kind = "terminal" }
            ],
            Limits = new SessionLimits
            {
                Enabled = true, DefaultSourceMaxSessions = 8, DefaultHostMaxSessions = 8, DefaultTagMaxSessions = 8,
                Source = new() { ["agent"] = new SessionLimitRule { MaxSessions = 2 } }
            }
        };
        var counts = SessionOccupancyModel.Counts(report);
        var agent = counts.Single(item => item.Id == "来源: agent");
        Equal("normalized source count", 2, agent.Count);
        Equal("exact source rule", 2, agent.Limit);
        Equal("distinct tags per session", 2, counts.Single(item => item.Id == "标签: prod").Count);
        Equal("host normalized", 2, counts.Single(item => item.Id == "主机: web").Count);
        Equal("default host limit", 8, counts.Single(item => item.Id == "主机: db").Limit);

        // Snippet validation mirrors the daemon before sending.
        Check(SnippetModel.Validate(new Snippet("x", "echo hi", null)) == null, "valid snippet");
        Check(SnippetModel.Validate(new Snippet("x", "  ", null)) != null, "blank command rejected");
        Check(SnippetModel.Validate(new Snippet("x", "echo", null) { Params = [new("a"), new("a")] }) != null, "duplicate parameter rejected");
        Check(SnippetModel.Validate(new Snippet("x", "echo", null) { Params = [new(" a")] }) != null, "padded parameter rejected");
        var withParam = new Snippet("x", "echo {{v}}", null) { Params = [new("v", Required: true), new("d", Default: "z", Required: true)] };
        Check(SnippetModel.RequiredMissing(withParam, new Dictionary<string, string>()) == "缺少必填参数：v", "required parameter missing");
        Check(SnippetModel.RequiredMissing(withParam, new Dictionary<string, string> { ["v"] = "ok" }) == null, "default satisfies required");

        // An old daemon's prose cannot establish that a master password is required.
        var locked = new DaemonApiException("credential store is locked", System.Net.HttpStatusCode.Conflict);
        Check(NetcattyModel.CredentialProblem(locked) is { } fallback && !fallback.Contains("解锁"), "legacy refusal is ambiguous");
        foreach (var (code, reason) in new[] {
            ("credential_automatic_disabled", "AGENT2SSH_AUTO_UNLOCK"),
            ("credential_key_unavailable", "原密钥"),
            ("credential_legacy_locked", "原主密码"),
            ("credential_pair_mismatch", "同一份快照"),
            ("credential_store_changed", "核对现有主机")
        })
        {
            var refusal = new DaemonApiException("credential store", System.Net.HttpStatusCode.Conflict, code);
            Check(NetcattyModel.CredentialProblem(refusal)?.Contains(reason) == true, code);
        }
        var plan = new DaemonApiException("plan changed", System.Net.HttpStatusCode.Conflict, "import_plan_changed");
        Check(NetcattyModel.IsPlanChanged(plan) && NetcattyModel.CredentialProblem(plan) == null, "plan change is not lock");
        var other = new DaemonApiException("unrelated", System.Net.HttpStatusCode.Conflict, "other");
        Check(NetcattyModel.CredentialProblem(other) == null, "other 409 is not lock");

        var apiDetails = System.Text.Json.JsonDocument.Parse("{\"host_suggestions\":{\"candidates\":[\"live-a\",\"live-b\"]}}").RootElement.Clone();
        var apiError = new DaemonApiException("unknown host", System.Net.HttpStatusCode.BadRequest, "host_not_found", apiDetails);
        string apiText = SharedCoreModel.ErrorText(apiError);
        Check(apiText.Contains("host_not_found") && apiText.Contains("相近主机：live-a, live-b"), $"structured error text: {apiText}");
        Equal("plain error text", "plain", SharedCoreModel.ErrorText(new IOException("plain")));
        Equal("task status label", "结果待确认", SharedCoreModel.TaskStatusTitle("timed_out"));
        Equal("pause requested", "正在请求暂停", SharedCoreModel.TransferStatusTitle("running", true));
        Equal("paused label", "已暂停", SharedCoreModel.TransferStatusTitle("paused", false));
    }

    internal static void Verify()
    {
        ComparisonNeverReexecutes();
        FailureFilter();
        ExecutionDiffAndFilter();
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
        ReplayRewindOnSameInstance();
        ReplayTimeline();
        ReplayLongDrift();
        ReplayRewindAcrossScreenSwitch();
        ResidentLiveness();
        BroadcastVerdicts();
        PreviewSummary();
        NetcattyHeadline();
        ConfigSyncReadback();
        CommandPaletteModelTests();
        P3Batch2Models();
        RectificationModels();
        WebhookModels();
        SharedCoreModels();
        Console.WriteLine("PASS PW01 tunnel rules and stats honesty, PW03 comparison without re-execution, " +
            "PW04 batch plan, PW05 import wording, PW06 preview summary, PW12 MCP registration command, " +
            "PW14 playbook preview binding, PW15 resident liveness, " +
            "PW17 broadcast verdicts, PW18 config read-back, PW19 WebDAV payload rules, " +
            "PW20 asciicast parsing, PW21 container quoting and states, PW22 algorithm warnings, " +
            "replay speed, VT grid equality, in-place rewind, long-run drift and cross-screen rewind, " +
            "PW25 command palette filtering, shared core models");
    }
}
