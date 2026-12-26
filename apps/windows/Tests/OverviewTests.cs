using Agent2SSHNative;

internal static class OverviewTests
{
    internal static void Verify()
    {
        var now = DateTimeOffset.Parse("2026-12-26T12:34:56.1234567Z");
        var window = OverviewAuditWindow.EndingAt(now);
        Check(window.Until.Millisecond == 123 && window.Until.Ticks % TimeSpan.TicksPerMillisecond == 0 &&
            window.Until - window.Since == TimeSpan.FromHours(24), "Millisecond-precise inclusive window");
        Check(window.Query.Limit == 5000 && window.Query.Since == window.Since && window.Query.Until == window.Until &&
            window.Query.Host == "" && window.Query.Agent == "" && window.Query.Decision == "" && window.Query.Search == "",
            "Independent overview query with no audit filters");

        var exec = new AuditEntry(window.Since, "fixture", "printf ok", "low", "daemon", "exec", "success", null,
            null, 0, 1, null, null, null, false);
        var audit = OverviewAuditSample.From([
            exec, exec with { Ts = window.Until, Outcome = "error", Action = null },
            exec with { Outcome = "blocked" }, exec with { Action = "terminal_send" },
            exec with { Action = null, Command = "terminal command pwd", DurationMs = 0 },
            exec with { Action = "sftp_upload" }, exec with { Ts = window.Since.AddTicks(-1) },
            exec with { Ts = window.Until.AddTicks(1) }
        ], window);
        Check(audit is { Count: 6, Succeeded: 1, Failed: 1, OtherExecutions: 1, ReachedLimit: false },
            "Bounds, older execution format, and PTY/non-exec separation");
        var legacy = exec with { Action = null, Outcome = null };
        var decisions = OverviewAuditSample.From([
            exec with { Outcome = "error", Decision = "rejected", ExitCode = null },
            exec with { Outcome = "error", Decision = "timed_out" },
            exec with { Decision = "blocked" }, legacy, legacy with { ExitCode = 7 },
            legacy with { ExitCode = null }
        ], window);
        Check(decisions is { Count: 6, Succeeded: 1, Failed: 1, OtherExecutions: 4 },
            "Unexecuted decisions never count as successes or failures; legacy exits remain classified");
        var capped = OverviewAuditSample.From(Enumerable.Repeat(exec, 5001).ToArray(), window);
        Check(capped is { Count: 5000, ReachedLimit: true } && capped.Scope.Contains("已达到上限"), "Bounded and marked sample");

        var approval = new Approval(Guid.NewGuid(), "fixture", "wait", "medium", now, 60, "pending", null);
        var input = new OverviewInput(now, 27, "1.0.0", Online: true, EventStreamOnline: true,
            LastOnlineAt: now, Inventory: new([new("fixture", "localhost")], false, [new("fixture", false, false)]),
            Review: new([approval, approval with { RequestedAt = now.AddMinutes(-5) }], new("running", null, null, now)),
            Forwards: [], Audit: audit, CredentialsSupported: true, Credential: new(false, false, "never expose this"));
        var cards = OverviewModel.Build(input);
        Check(cards.Length == 6 && cards.Select(card => card.Kind).Distinct().Count() == 6, "All six cards");
        Check(cards[(int)OverviewKind.Anomalies].Value == "1 项" &&
            cards[(int)OverviewKind.Anomalies].Detail.Contains("连接异常 0 条"), "An idle host is not counted as a failure");
        Check(cards[(int)OverviewKind.Approvals].Value == "1 条待审批", "Expired pending request excluded");
        Check(!string.Join(" ", cards.Select(card => card.ToString())).Contains("never expose this"), "Credential metadata limited to status");
        var problems = OverviewModel.Build(input with
        {
            Connections = [new Retained("fixture", true, false) { Reconnecting = true, LastError = "a" }],
            Forwards = [new(Guid.NewGuid(), "fixture", "stopping_error", false, false, 0, 0, 0, null)],
            Review = input.Review! with { Gate = new("paused", null, null, now) }
        });
        Check(problems[(int)OverviewKind.Anomalies].Value == "4 项", "Audit, connection, forward, and gate abnormalities");
        var offline = OverviewModel.Build(input with { Online = false });
        Check(offline.All(card => card.State == OverviewState.Offline) &&
            offline[(int)OverviewKind.Executions].Detail == cards[(int)OverviewKind.Executions].Detail &&
            offline[(int)OverviewKind.Daemon].Detail.Contains(OverviewModel.Time(now)), "Offline retains the last count and timestamp");
        var empty = OverviewModel.Build(input with { Audit = OverviewAuditSample.From([], window) });
        Check(empty[(int)OverviewKind.Executions].State == OverviewState.Empty, "Verified empty audit");
        var failure = OverviewModel.Build(input with { AuditError = "read failed", AuditWindow = window });
        Check(failure[(int)OverviewKind.Executions] is { State: OverviewState.Failed, Detail: "read failed" } &&
            failure[(int)OverviewKind.Anomalies].State == OverviewState.Unknown, "Partial anomaly checks after audit failure");
        Check(OverviewModel.Build(new(now)).All(card => card.State == OverviewState.Unknown), "Offline without snapshot stays unknown");
        Check(OverviewModel.Build(new(now, Online: true, Loading: true, CredentialsSupported: true))
            .All(card => card.State == OverviewState.Loading), "First read loading");

        var refresh = new OverviewRefreshGate();
        var firstInstance = new object();
        refresh.SetScope(firstInstance);
        using var first = refresh.Begin(now, false) ?? throw new InvalidOperationException("Expected first refresh");
        Check(refresh.Begin(now, true) == null, "Manual refresh coalesces with current request");
        refresh.SetScope(null);
        Check(first.IsCancellationRequested && !refresh.IsCurrent(first) && refresh.Begin(now, true) == null,
            "Leaving cancels and discards a late reply");
        refresh.SetScope(firstInstance);
        using var visibleAgain = refresh.Begin(now, false) ?? throw new InvalidOperationException("Expected refresh on return");
        refresh.SetScope(new object());
        using var replacement = refresh.Begin(now, false) ?? throw new InvalidOperationException("Expected refresh for replacement daemon");
        refresh.Complete(visibleAgain, now);
        Check(visibleAgain.IsCancellationRequested && !refresh.IsCurrent(visibleAgain) && refresh.IsCurrent(replacement),
            "Late completion cannot change a replacement request");
        refresh.Complete(replacement, now);
        Check(refresh.Begin(now.AddSeconds(59), false) == null, "Wait sixty seconds while visible");
        using var next = refresh.Begin(now.AddSeconds(60), false) ?? throw new InvalidOperationException("Expected scheduled refresh");
        refresh.Complete(next, now);
        using var manual = refresh.Begin(now, true) ?? throw new InvalidOperationException("Expected manual refresh");
        refresh.Complete(manual, now);
        Console.WriteLine("Activity overview: six cards, audit outcomes and 24h cap, offline states, refresh lifecycle passed");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
