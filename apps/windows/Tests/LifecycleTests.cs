using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// WA04 pure model tests: C1 14-category / 6-impact classification and dedup, C2 confirmation and
/// re-verification rules, C4 Gate confirmation state machine + write outcome honesty, and C5
/// SemVer compatibility / start-vs-rediscover policy. No window is created.
/// </summary>
internal static class LifecycleTests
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

    internal static void Verify()
    {
        SubjectsAndImpacts();
        SnapshotSummaryAndDedup();
        ReconfirmPolicy();
        ManagedQueueBridge();
        GateControlStateMachine();
        GateFailureHonesty().GetAwaiter().GetResult();
        VersionAndDiscoveryPolicy();
        Console.WriteLine("PASS WA04 lifecycle, exit re-confirmation, Gate state machine and daemon policy models");
    }

    private static void SubjectsAndImpacts()
    {
        // All six impact classes exist and only the four blocking ones require confirmation.
        var impacts = (ExitImpact[])Enum.GetValues(typeof(ExitImpact));
        Equal("six impact classes", 6, impacts.Length);
        Equal("four blocking impacts", 4, impacts.Count(i => i.RequiresConfirmation()));
        Check(!ExitImpact.DaemonManagedContinues.RequiresConfirmation(), "daemon continues is informational");
        Check(!ExitImpact.ObservationOnly.RequiresConfirmation(), "observation only is informational");
        Check(ExitImpact.ResultUnknown.RequiresConfirmation() && ExitImpact.UnsavedDraft.RequiresConfirmation(), "unknown and draft block");

        // Every business category, including observation windows, has a unique value and a title.
        var required = new[]
        {
            ExitSubject.ActiveSshPty, ExitSubject.ActiveLocalShell, ExitSubject.ClosingPane, ExitSubject.TerminalFileTransfer,
            ExitSubject.BatchFileOperation, ExitSubject.ManagedParallelTransfer, ExitSubject.BroadcastSend,
            ExitSubject.ForegroundSingleExec, ExitSubject.ForegroundBatchExec, ExitSubject.BackgroundExecTask,
            ExitSubject.SnippetExecution, ExitSubject.PlaybookExecution, ExitSubject.PlaybookDraft,
            ExitSubject.ApprovalPolicyDraft, ExitSubject.LocalEnvironmentDraft, ExitSubject.InflightOrUnknownOperation,
            ExitSubject.ChildExclusiveOperation, ExitSubject.ObservationWindow,
            ExitSubject.RemoteEnvironmentDraft, ExitSubject.TunnelBatchDraft, ExitSubject.IndependentEditorDraft, ExitSubject.RegisteredWorkspaceDraft
        };
        foreach (var subject in required)
            Check(!string.IsNullOrWhiteSpace(subject.Title()), $"subject title {subject}");
        Equal("distinct subject enum values", required.Length, Enum.GetValues(typeof(ExitSubject)).Length);

        // Explanations never promise remote command termination and pause text states exemptions.
        string pause = GateControlModel.BuildPauseExplanation();
        Check(pause.Contains("423") && pause.Contains("desktop") && pause.Contains("不会被中止"), "pause explanation scope");
        var pausedGate = new GateStatus("paused", "维护窗口", "native", DateTimeOffset.Parse("2026-12-22T01:02:03Z"));
        string resume = GateControlModel.BuildResumeExplanation(pausedGate);
        Check(resume.Contains("维护窗口") && resume.Contains("blocked") && resume.Contains("风险策略"), "resume explanation policy");
    }

    private static void SnapshotSummaryAndDedup()
    {
        var empty = LifecycleCollector.Build([], "inst-1");
        Check(!empty.RequiresConfirmation, "idle snapshot needs no confirmation");
        Check(empty.FormatSummary().Contains("共享 daemon 将继续运行"), "idle summary states daemon keeps running");
        var editor = LifecycleCollector.Build([
            new ExitStateItem(ExitSubject.IndependentEditorDraft, "file-draft:peer", "peer · draft.txt", 1,
                ExitImpact.UnsavedDraft, "退出将放弃草稿"),
            new ExitStateItem(ExitSubject.InflightOrUnknownOperation, "file-write:peer", "peer · draft.txt", 1,
                ExitImpact.ResultUnknown, "请核对回执")], "inst-1");
        Check(editor.RequiresConfirmation && editor.FormatSummary().Contains("独立文件编辑草稿") &&
            editor.FormatSummary().Contains("peer · draft.txt") && editor.FormatSummary().Contains("请核对回执"),
            "file editor distinguishes a dirty draft from an unknown save");

        var pending = LifecycleCollector.Build([
            new ExitStateItem(ExitSubject.RemoteEnvironmentDraft, "peer", "登记服务「peer」执行环境", 1,
                ExitImpact.UnsavedDraft, "关闭会放弃草稿"),
            new ExitStateItem(ExitSubject.TunnelBatchDraft, "tunnel-draft", "批量新建隧道", 1,
                ExitImpact.UnsavedDraft, "尚未提交")], "inst-1");
        string pendingText = pending.FormatSummary();
        Check(pending.RequiresConfirmation && pendingText.Contains("登记服务「peer」") &&
            !pendingText.Contains("本机环境") && pendingText.Contains("未提交的隧道规则"), "B8 draft origins on exit");

        // Observation-only child windows and daemon-managed tasks alone do NOT block idle exit.
        var infoOnly = LifecycleCollector.Build([
            new ExitStateItem(ExitSubject.ObservationWindow, "replay-1", "回放窗", 1, ExitImpact.ObservationOnly, "回放已完成"),
            new ExitStateItem(ExitSubject.BackgroundExecTask, "task-1", "后台任务", 2, ExitImpact.DaemonManagedContinues, "daemon 托管"),
            new ExitStateItem(ExitSubject.ManagedParallelTransfer, "mt-1", "托管传输", 1, ExitImpact.DaemonManagedContinues, "daemon 托管")
        ], "inst-1");
        Check(!infoOnly.RequiresConfirmation, "only daemon-managed and observation items exit directly");
        Equal("informational counts tracked", 2, infoOnly.DaemonManagedCount - 1); // 2 tasks + 1 transfer = 3
        Equal("daemon managed total", 3, infoOnly.DaemonManagedCount);

        // Duplicate emissions for the same business entry merge by strongest impact and max count.
        var noisy = LifecycleCollector.Build([
            new ExitStateItem(ExitSubject.ActiveSshPty, "pty-a", "终端 a", 1, ExitImpact.ObservationOnly, "重复低级别观察"),
            new ExitStateItem(ExitSubject.ActiveSshPty, "pty-a", "终端 a", 1, ExitImpact.InterruptsLocal, "关闭本地连接", "inst-2"),
            new ExitStateItem(ExitSubject.ActiveSshPty, "pty-a", "终端 a", 2, ExitImpact.DaemonManagedContinues, "别的实例", "inst-2")
        ]);
        // Items 2 and 3 carry an explicit daemon instance and form a different key from item 1.
        Equal("distinct instance keys separated", 2, noisy.Items.Count);
        var merged = LifecycleCollector.Build([
            new ExitStateItem(ExitSubject.ActiveSshPty, "pty-a", "终端 a", 1, ExitImpact.ObservationOnly, "观察"),
            new ExitStateItem(ExitSubject.ActiveSshPty, "pty-a", "终端 a", 3, ExitImpact.InterruptsLocal, "本地终端"),
            new ExitStateItem(ExitSubject.ActiveSshPty, "pty-a", "终端 a", 2, ExitImpact.DaemonManagedContinues, "托管")
        ]);
        Equal("same identity deduplicated", 1, merged.Items.Count);
        Equal("strongest impact wins", ExitImpact.InterruptsLocal, merged.Items[0].Impact);
        Equal("count never below max duplicate", 3, merged.Items[0].Count);

        // Summary shows subject type, count, impact and the honest remote-command / daemon wording.
        var busy = LifecycleCollector.Build([
            new ExitStateItem(ExitSubject.ActiveSshPty, "p1", "w3-one · 1", 2, ExitImpact.InterruptsLocal, "2 个本地 PTY"),
            new ExitStateItem(ExitSubject.PlaybookDraft, "pb", "部署脚本草稿", 1, ExitImpact.UnsavedDraft, "未保存"),
            new ExitStateItem(ExitSubject.BackgroundExecTask, "tasks", "后台任务", 3, ExitImpact.DaemonManagedContinues, "daemon 执行"),
            new ExitStateItem(ExitSubject.ObservationWindow, "obs", "回放", 1, ExitImpact.ObservationOnly, "观察")
        ]);
        Check(busy.RequiresConfirmation && busy.HasUnsavedDraft && busy.BlockingCount == 3, "blocking counts exclude daemon tasks");
        string text = busy.FormatSummary();
        Check(text.Contains("活跃 SSH 终端会话 × 2") && text.Contains("Playbook 未保存草稿 × 1"), "summary has types and counts");
        Check(text.Contains("未保存草稿") && text.Contains("关闭后中断本地操作") && text.Contains("daemon 托管"), "summary has impact labels");
        Check(text.Contains("共享 daemon 将继续运行") && text.Contains("不会必然终止"), "summary avoids remote termination promise");
    }

    private static void ReconfirmPolicy()
    {
        var pty1 = new ExitStateItem(ExitSubject.ActiveSshPty, "p1", "t", 1, ExitImpact.InterruptsLocal, "连接");
        var baseSnap = LifecycleCollector.Build([pty1, new ExitStateItem(ExitSubject.PlaybookDraft, "d", "草稿", 1, ExitImpact.UnsavedDraft, "草稿")]);
        // Items finished while confirming: proceed to exit directly, no extra prompt.
        Check(!ExitConfirmationPolicy.NeedsReconfirm(baseSnap, LifecycleCollector.Build([pty1])), "fewer items do not re-prompt");
        Check(!ExitConfirmationPolicy.NeedsReconfirm(baseSnap, ExitStateSnapshot.Empty()), "idle after confirm exits directly");
        // Informational daemon task appeared: no re-prompt.
        Check(!ExitConfirmationPolicy.NeedsReconfirm(baseSnap,
            LifecycleCollector.Build([pty1, new ExitStateItem(ExitSubject.PlaybookDraft, "d", "草稿", 1, ExitImpact.UnsavedDraft, "草稿"),
                new ExitStateItem(ExitSubject.BackgroundExecTask, "t1", "后台", 1, ExitImpact.DaemonManagedContinues, "托管")])), "informational change ignored");
        // New blocking item appeared: must re-verify.
        Check(ExitConfirmationPolicy.NeedsReconfirm(baseSnap,
            LifecycleCollector.Build([pty1, new ExitStateItem(ExitSubject.PlaybookDraft, "d", "草稿", 1, ExitImpact.UnsavedDraft, "草稿"),
                new ExitStateItem(ExitSubject.BroadcastSend, "b", "广播", 1, ExitImpact.ResultUnknown, "在途")])), "new blocking item re-prompts");
        // Same identity upgraded impact: re-prompts.
        Check(ExitConfirmationPolicy.NeedsReconfirm(LifecycleCollector.Build([pty1]),
            LifecycleCollector.Build([pty1 with { Impact = ExitImpact.ResultUnknown, Detail = "已发送未回复" }])), "impact upgrade re-prompts");
        Equal("bounded re-confirm rounds", 2, ExitConfirmationPolicy.MaxConfirmations);
        ExitStateSnapshot Count(int n) => LifecycleCollector.Build([pty1 with { Count = n }]);
        Equal("first change prompts again", ExitConfirmationPolicy.Action.AskAgain,
            ExitConfirmationPolicy.AfterConfirmation(Count(1), Count(2), 1));
        Equal("more work at the cap preserves the window", ExitConfirmationPolicy.Action.CancelExit,
            ExitConfirmationPolicy.AfterConfirmation(Count(2), Count(3), 2));
        Equal("stable final round can exit", ExitConfirmationPolicy.Action.Release,
            ExitConfirmationPolicy.AfterConfirmation(Count(2), Count(2), 2));
        foreach (var stage in new[] { ManagedQueueStage.Paused, ManagedQueueStage.Failed })
        {
            var entry = new ManagedQueueExitEntry("item", "transfer", stage).ToExitItem("test");
            Equal("inactive transfer is not running", ExitImpact.ObservationOnly, entry.Impact);
        }
    }

    private static void ManagedQueueBridge()
    {
        ManagedBatchExitBridge.Provider = () =>
        [
            new ManagedQueueExitEntry("q-1", "上传批次 A", ManagedQueueStage.Queued, 4),
            new ManagedQueueExitEntry("q-2", "派发批次 B", ManagedQueueStage.Dispatching, 1),
            new ManagedQueueExitEntry("q-3", "已接收批次 C", ManagedQueueStage.Accepted, 2),
            new ManagedQueueExitEntry("q-4", "未知批次 D", ManagedQueueStage.Unknown, 1)
        ];
        try
        {
            var items = ManagedBatchExitBridge.Provider!().Select(e => e.ToExitItem("inst-1")).ToArray();
            Equal("queued stage", ExitImpact.StopsLocalQueue, items[0].Impact);
            Equal("dispatching stage", ExitImpact.InterruptsLocal, items[1].Impact);
            Equal("accepted stage", ExitImpact.DaemonManagedContinues, items[2].Impact);
            Equal("unknown stage", ExitImpact.ResultUnknown, items[3].Impact);
            var snapshot = LifecycleCollector.Build(items);
            Check(snapshot.RequiresConfirmation, "managed queue with queued items blocks exit");
            Check(snapshot.Items.All(i => i.DaemonInstance == "inst-1"), "daemon instance bound on bridge items");
        }
        finally { ManagedBatchExitBridge.Provider = null; }
    }

    private static void GateControlStateMachine()
    {
        var model = new GateControlModel();
        var active = new GateStatus("active", null, null, null);
        Check(!model.TryOpenPrompt(" ", active, out _), "empty instance refused");
        Check(!model.TryOpenPrompt("inst-A", null, out _), "unknown gate refused");
        Check(model.TryOpenPrompt("inst-A", active, out var prompt), "first prompt opens");
        Equal("active gate proposes pause", true, prompt.Pause);
        Equal("prompt state", GateControlState.PromptOpen, model.State);

        // Double click on GateAction while prompt open cannot open a second prompt or reset session.
        Check(!model.TryOpenPrompt("inst-A", active, out var second), "second prompt blocked while open");
        Equal("session unchanged after blocked re-entry", prompt.Sequence, second == null ? prompt.Sequence : second.Sequence);

        // Cancel does zero writes and returns to Idle, allowing a fresh prompt afterwards.
        Check(model.CancelPrompt(prompt), "cancel open prompt succeeds");
        Equal("cancel sends zero writes", 0L, model.WriteCount);
        Equal("idle after cancel", GateControlState.Idle, model.State);
        Check(!model.CancelPrompt(prompt), "cancel twice refused");

        // New prompt then double-click on confirm: exactly one submit transition.
        Check(model.TryOpenPrompt("inst-A", active, out var confirmPrompt), "prompt opens after cancel");
        Check(model.TryBeginSubmit(confirmPrompt, "维护"), "first confirm starts submit");
        Check(!model.TryBeginSubmit(confirmPrompt, "维护"), "double click confirm refused");
        Equal("only one write attempt counted", 1L, model.WriteCount);
        Equal("submitting state", GateControlState.Submitting, model.State);
        Check(!model.CancelPrompt(confirmPrompt), "cannot cancel a submitting prompt as if zero-write");
        Check(model.IsCurrent(confirmPrompt, "inst-A"), "session current on same instance");
        Check(!model.IsCurrent(confirmPrompt, "inst-B"), "session not current on different instance");
        Check(model.CompleteSubmit(confirmPrompt), "complete submit returns to idle");
        Check(!model.CompleteSubmit(confirmPrompt), "second completion ignored");
        Equal("state after complete", GateControlState.Idle, model.State);

        // Instance change / rediscovery invalidates any in-flight session and bumps epoch.
        Check(model.TryOpenPrompt("inst-A", active, out var stalePrompt), "prompt before instance switch");
        Check(model.TryBeginSubmit(stalePrompt, null), "submit before instance switch");
        model.ResetForInstanceChange();
        Equal("idle after instance reset", GateControlState.Idle, model.State);
        Check(!model.IsCurrent(stalePrompt, "inst-A"), "old session not current even for old key after epoch bump");
        Check(!model.CompleteSubmit(stalePrompt), "late completion from old instance cannot overwrite state");
        // A new prompt on instance B is unaffected by late stale completion.
        Check(model.TryOpenPrompt("inst-B", new GateStatus("paused", "m", "mcp", null), out var newPrompt), "new instance prompt opens");
        Equal("paused gate proposes resume", false, newPrompt.Pause);
        Check(!model.CompleteSubmit(stalePrompt), "stale completion still ignored");
        Equal("new prompt still open", GateControlState.PromptOpen, model.State);
        Check(model.CancelPrompt(newPrompt), "cancel new prompt");
        Equal("cancelling new prompt still zero extra writes", 2L, model.WriteCount);
    }

    private static async Task GateFailureHonesty()
    {
        using var cts = new CancellationTokenSource();
        Equal("explicit HTTP 403 rejected", GateWriteOutcomeKind.Rejected,
            GateFailureClassifier.Classify(new HttpRequestException("forbidden", null, HttpStatusCode.Forbidden), cts.Token));
        Equal("conflict rejected", GateWriteOutcomeKind.Rejected,
            GateFailureClassifier.Classify(new DaemonApiException("conflict", HttpStatusCode.Conflict), cts.Token));
        Equal("EOF transport drop unknown", GateWriteOutcomeKind.ResultUnknown,
            GateFailureClassifier.Classify(new HttpRequestException("eof", null, null), cts.Token));
        Equal("5xx wrapped unknown", GateWriteOutcomeKind.ResultUnknown,
            GateFailureClassifier.Classify(new ManagementResultUnknownException(new HttpRequestException("500", null, HttpStatusCode.InternalServerError)), cts.Token));
        Equal("http client timeout unknown", GateWriteOutcomeKind.ResultUnknown,
            GateFailureClassifier.Classify(new TaskCanceledException("HttpClient timeout"), CancellationToken.None));
        using var userCts = new CancellationTokenSource();
        userCts.Cancel();
        Equal("cancelled with caller token", GateWriteOutcomeKind.Cancelled,
            GateFailureClassifier.Classify(new OperationCanceledException(userCts.Token), userCts.Token));
        Equal("truncated body unknown", GateWriteOutcomeKind.ResultUnknown,
            GateFailureClassifier.Classify(new JsonException("truncated"), CancellationToken.None));

        var pausedGate = new GateStatus("paused", "m", "native", null);
        var activeGate = new GateStatus("active", null, null, null);
        // Dropped pause reply that actually took effect on daemon: reports read-back truth + 已重新读取, never fake write ack.
        string unknownApplied = GateFailureClassifier.BuildNotice(true, GateWriteOutcomeKind.ResultUnknown, "eof", pausedGate, rereadCompleted: true);
        Check(unknownApplied.Contains("结果未确认") && unknownApplied.Contains("已重新读取") && unknownApplied.Contains("当前为已暂停") && unknownApplied.Contains("不会自动重发"), "unknown applied honest text");
        // Dropped resume reply that did NOT take effect: must not claim resumed.
        string unknownNotApplied = GateFailureClassifier.BuildNotice(false, GateWriteOutcomeKind.ResultUnknown, "timeout", pausedGate, rereadCompleted: true);
        Check(unknownNotApplied.Contains("当前为已暂停") && !unknownNotApplied.Contains("已恢复执行（"), "unknown not applied never claims resume success");
        // Explicit refusal: never claims paused and shows refusal + actual state.
        string rejected = GateFailureClassifier.BuildNotice(true, GateWriteOutcomeKind.Rejected, "HTTP 403", activeGate, rereadCompleted: true);
        Check(rejected.Contains("拒绝") && rejected.Contains("当前为允许执行") && rejected.Contains("未显示为暂停成功"), "rejected honest text");
        // Reread failed after unknown write: explicitly unknown, not fake success.
        string noRead = GateFailureClassifier.BuildNotice(true, GateWriteOutcomeKind.ResultUnknown, "drop", null, rereadCompleted: false);
        Check(noRead.Contains("未能重新读取") && !noRead.Contains("已暂停执行（"), "unread state never fake success");
        // Acknowledged but mode mismatched: reported honestly.
        string mismatch = GateFailureClassifier.BuildNotice(true, GateWriteOutcomeKind.Acknowledged, null, activeGate, rereadCompleted: true);
        Check(mismatch.Contains("不一致") && !mismatch.Contains("已暂停执行（"), "mismatch honest text");
        // Happy path confirmed by daemon re-read.
        string ok = GateFailureClassifier.BuildNotice(false, GateWriteOutcomeKind.Acknowledged, null, activeGate, rereadCompleted: true);
        Check(ok.Contains("已恢复执行") && ok.Contains("已重新读取"), "acknowledged + verified text");

        await Task.CompletedTask;
    }

    private static void VersionAndDiscoveryPolicy()
    {
        foreach (var valid in new[] { "0.6.0", "0.6.1", "0.7.0", "0.6.0-rc1", "0.6.0+build5", " 0.9.12 " })
            Check(DaemonVersionPolicy.IsCompatibleVersion(valid), $"compatible version {valid}");
        foreach (var invalid in new[] { "0.5.9", "0.5.0", "1.0.0", "2.0.0", "0.6", "0.6.0.1", "", "v0.6.0", "abc", "0.6.x", "0.06.0x" })
            Check(!DaemonVersionPolicy.IsCompatibleVersion(invalid), $"incompatible version '{invalid}'");
        Check(!DaemonVersionPolicy.IsCompatibleVersion(null) && !DaemonVersionPolicy.IsCompatibleVersion("0.6.١"), "unicode digits rejected");

        // Stale-record recovery runs once only when the PID is definitely absent, free and port idle.
        Check(DaemonDiscoveryPolicy.ShouldClearStaleDaemon("stale", "free", "absent", "inactive", false, true, false), "stale absent record cleared when allowed");
        Check(!DaemonDiscoveryPolicy.ShouldClearStaleDaemon("stale", "free", "absent", "inactive", false, false, false), "rediscovery never clears stale record");
        Check(!DaemonDiscoveryPolicy.ShouldClearStaleDaemon("stale", "free", "absent", "inactive", true, true, false), "never clear stale twice in one discovery");
        Check(!DaemonDiscoveryPolicy.ShouldClearStaleDaemon("stale", "free", "absent", "inactive", false, true, true), "listening endpoint never triggers stale cleanup");
        Check(!DaemonDiscoveryPolicy.ShouldClearStaleDaemon("stale", "locked", "absent", "inactive", false, true, false), "locked pid never cleared");
        Check(!DaemonDiscoveryPolicy.ShouldClearStaleDaemon("stale", "free", "live", "inactive", false, true, false), "live pid never cleared");
        foreach (var otherVerdict in new[] { "damaged", "not-running", "healthy" })
            Check(!DaemonDiscoveryPolicy.ShouldClearStaleDaemon(otherVerdict, "free", "absent", "inactive", false, true, false), $"verdict {otherVerdict} not cleared");

        // Only explicit allowStart may start a daemon, and only when genuinely not running and free.
        Check(DaemonDiscoveryPolicy.ShouldStartDaemon("not-running", "free", "inactive", false, true, false), "cold start allowed when allowed");
        Check(!DaemonDiscoveryPolicy.ShouldStartDaemon("not-running", "free", "inactive", false, false, false), "rediscovery never starts daemon");
        Check(!DaemonDiscoveryPolicy.ShouldStartDaemon("healthy", "locked", "running", false, true, true), "healthy existing daemon reused, never second instance");
        Check(!DaemonDiscoveryPolicy.ShouldStartDaemon("not-running", "locked", "inactive", false, true, false), "locked pid never started");
        Check(!DaemonDiscoveryPolicy.ShouldStartDaemon("not-running", "free", "inactive", true, true, false), "never start twice in one discovery");
        Check(!DaemonDiscoveryPolicy.ShouldStartDaemon("not-running", "free", "inactive", false, true, true), "listening endpoint never blind-start");

        Equal("backoff step 1", 5, DaemonDiscoveryPolicy.BackoffSeconds(1));
        Equal("backoff step 2", 10, DaemonDiscoveryPolicy.BackoffSeconds(2));
        Equal("backoff step 3", 20, DaemonDiscoveryPolicy.BackoffSeconds(3));
        Equal("backoff capped", 60, DaemonDiscoveryPolicy.BackoffSeconds(10));

        var now = DateTimeOffset.UtcNow;
        Check(DaemonDiscoveryPolicy.ShouldAutoRediscover(false, true, false, false, now, now.AddSeconds(-1)), "auto rediscover after backoff");
        Check(!DaemonDiscoveryPolicy.ShouldAutoRediscover(true, true, false, false, now, now.AddSeconds(-1)), "no auto rediscover when closed");
        Check(!DaemonDiscoveryPolicy.ShouldAutoRediscover(false, true, false, true, now, now.AddSeconds(-1)), "no auto rediscover while finding");
        Check(!DaemonDiscoveryPolicy.ShouldAutoRediscover(false, true, true, false, now, now.AddSeconds(-1)), "no auto rediscover when client connected");
        Check(!DaemonDiscoveryPolicy.ShouldAutoRediscover(false, false, false, false, now, now.AddSeconds(-1)), "no auto rediscover before first connect");
    }
}
