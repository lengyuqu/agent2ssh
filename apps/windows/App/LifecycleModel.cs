using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

/// <summary>
/// WA04 C1 business categories. Derived from business state, never from button captions, control
/// visibility or window titles. ObservationWindow covers replay/observation-only windows.
/// </summary>
internal enum ExitSubject
{
    ActiveSshPty,
    ActiveLocalShell,
    ClosingPane,
    TerminalFileTransfer,
    BatchFileOperation,
    ManagedParallelTransfer,
    BroadcastSend,
    ForegroundSingleExec,
    ForegroundBatchExec,
    BackgroundExecTask,
    SnippetExecution,
    PlaybookExecution,
    PlaybookDraft,
    ApprovalPolicyDraft,
    LocalEnvironmentDraft,
    RemoteEnvironmentDraft,
    TunnelBatchDraft,
    IndependentEditorDraft,
    RegisteredWorkspaceDraft,
    InflightOrUnknownOperation,
    ChildExclusiveOperation,
    ObservationWindow
}

/// <summary>The six impact classes required by WA04 C1.</summary>
internal enum ExitImpact
{
    InterruptsLocal,
    StopsLocalQueue,
    DaemonManagedContinues,
    ResultUnknown,
    UnsavedDraft,
    ObservationOnly
}

internal static class ExitImpactInfo
{
    internal static bool RequiresConfirmation(this ExitImpact impact) => impact is
        ExitImpact.InterruptsLocal or ExitImpact.StopsLocalQueue or
        ExitImpact.ResultUnknown or ExitImpact.UnsavedDraft;

    /// <summary>Used when the same logical entry is reported twice: keep the stronger impact.</summary>
    internal static int Rank(this ExitImpact impact) => impact switch
    {
        ExitImpact.ResultUnknown => 5,
        ExitImpact.UnsavedDraft => 4,
        ExitImpact.InterruptsLocal => 3,
        ExitImpact.StopsLocalQueue => 2,
        ExitImpact.DaemonManagedContinues => 1,
        _ => 0
    };

    internal static string Label(this ExitImpact impact) => impact switch
    {
        ExitImpact.InterruptsLocal => "关闭后中断本地操作",
        ExitImpact.StopsLocalQueue => "退出后停止本地队列派发",
        ExitImpact.DaemonManagedContinues => "daemon 托管，退出后继续",
        ExitImpact.ResultUnknown => "已发送但结果未知",
        ExitImpact.UnsavedDraft => "未保存草稿",
        _ => "已完成或仅观察"
    };

    internal static string Title(this ExitSubject subject) => subject switch
    {
        ExitSubject.ActiveSshPty => "活跃 SSH 终端会话",
        ExitSubject.ActiveLocalShell => "活跃本机 Shell",
        ExitSubject.ClosingPane => "正在关闭的窗格",
        ExitSubject.TerminalFileTransfer => "普通文件传输（窗格批次）",
        ExitSubject.BatchFileOperation => "批量文件操作",
        ExitSubject.ManagedParallelTransfer => "并行托管传输",
        ExitSubject.BroadcastSend => "在途广播",
        ExitSubject.ForegroundSingleExec => "前台单机执行",
        ExitSubject.ForegroundBatchExec => "前台批量执行/探测",
        ExitSubject.BackgroundExecTask => "后台执行任务",
        ExitSubject.SnippetExecution => "命令片段执行",
        ExitSubject.PlaybookExecution => "Playbook 执行",
        ExitSubject.PlaybookDraft => "Playbook 未保存草稿",
        ExitSubject.ApprovalPolicyDraft => "审批策略未保存草稿",
        ExitSubject.LocalEnvironmentDraft => "本机环境未保存草稿",
        ExitSubject.RemoteEnvironmentDraft => "登记服务环境未保存草稿",
        ExitSubject.TunnelBatchDraft => "未提交的隧道规则",
        ExitSubject.IndependentEditorDraft => "独立文件编辑草稿",
        ExitSubject.InflightOrUnknownOperation => "在途提交及结果未知操作",
        ExitSubject.ChildExclusiveOperation => "子窗口独占操作（不可重复执行）",
        _ => "仅观察窗口"
    };
}

internal enum ManagedQueueStage { Queued, Dispatching, Accepted, Unknown, Paused, Failed }

/// <summary>
/// Pure bridge shape for Agent A's parallel managed transfer queue. WA04's own branch compiles
/// without A's types; at three-way integration the adapter reads GetManagedBatchExitState() into
/// these records and assigns it to <see cref="ManagedBatchExitBridge.Provider"/>.
/// </summary>
internal sealed record ManagedQueueExitEntry(string Id, string Label, ManagedQueueStage Stage, int Count = 1,
    string? Instance = null)
{
    internal ExitStateItem ToExitItem(string daemonInstance)
    {
        int count = Math.Max(1, Count);
        string label = string.IsNullOrWhiteSpace(Label) ? Id : Label;
        string itemInstance = Instance ?? daemonInstance;
        return Stage switch
        {
            ManagedQueueStage.Queued => new ExitStateItem(ExitSubject.ManagedParallelTransfer, Id, label, count,
                ExitImpact.StopsLocalQueue, "本地队列等待派发；退出后不再向 daemon 派发剩余队列项。", itemInstance),
            ManagedQueueStage.Dispatching => new ExitStateItem(ExitSubject.ManagedParallelTransfer, Id, label, count,
                ExitImpact.InterruptsLocal, "正在派发中；退出会中断本地派发循环，已发出的部分不会自动重发。", itemInstance),
            ManagedQueueStage.Accepted => new ExitStateItem(ExitSubject.ManagedParallelTransfer, Id, label, count,
                ExitImpact.DaemonManagedContinues, "已被 daemon 接收的托管传输继续运行，重开客户端后可按任务 ID 查询。", itemInstance),
            ManagedQueueStage.Paused => new ExitStateItem(ExitSubject.ManagedParallelTransfer, Id, label, count,
                ExitImpact.ObservationOnly, "已暂停，退出后不会自动继续。", itemInstance),
            ManagedQueueStage.Failed => new ExitStateItem(ExitSubject.ManagedParallelTransfer, Id, label, count,
                ExitImpact.ObservationOnly, "传输失败，退出后不会自动重试。", itemInstance),
            _ when Id.Contains(":dir:", StringComparison.Ordinal) =>
                new ExitStateItem(ExitSubject.ManagedParallelTransfer, Id, label, count,
                    ExitImpact.ResultUnknown, "目录可能已经创建，请在退出前核对目标路径。不会自动重建。", itemInstance),
            _ => new ExitStateItem(ExitSubject.ManagedParallelTransfer, Id, label, count,
                ExitImpact.ResultUnknown, "提交结果未知；不会自动重发，请在重开后按任务/批次 ID 只读核对。", itemInstance)
        };
    }
}

internal static class ManagedBatchExitBridge
{
    internal static Func<IEnumerable<ManagedQueueExitEntry>>? Provider { get; set; }
}

internal sealed record ExitStateItem(ExitSubject Subject, string StableId, string Label, int Count,
    ExitImpact Impact, string Detail, string DaemonInstance = "")
{
    internal int EffectiveCount => Math.Max(1, Count);
    internal string Key => $"{(int)Subject}\u001e{StableId}\u001e{DaemonInstance}";
}

internal sealed record ExitStateSnapshot(IReadOnlyList<ExitStateItem> Items, DateTimeOffset CapturedAt)
{
    internal static ExitStateSnapshot Empty(DateTimeOffset? at = null) => new([], at ?? DateTimeOffset.UtcNow);

    internal bool RequiresConfirmation => Items.Any(item => item.Impact.RequiresConfirmation());
    internal IEnumerable<ExitStateItem> BlockingItems => Items.Where(item => item.Impact.RequiresConfirmation());
    internal int BlockingCount => BlockingItems.Sum(item => item.EffectiveCount);
    internal int DaemonManagedCount => Items.Where(item => item.Impact == ExitImpact.DaemonManagedContinues).Sum(item => item.EffectiveCount);
    internal bool HasUnsavedDraft => Items.Any(item => item.Impact == ExitImpact.UnsavedDraft);

    /// <summary>Summary text shown in the unified main-window exit dialog. States both type/count
    /// and impact, separates daemon-continues items, and never claims remote commands necessarily stop.</summary>
    internal string FormatSummary()
    {
        if (Items.Count == 0)
            return "当前没有需要确认的在途工作或草稿。\n共享 daemon 将继续运行。";

        var lines = new List<string>();
        var blocking = Items.Where(item => item.Impact.RequiresConfirmation()).ToArray();
        if (blocking.Length > 0)
        {
            lines.Add($"以下在途或未保存事项需要确认（共 {blocking.Sum(item => item.EffectiveCount)} 项）：");
            AppendGrouped(lines, blocking);
        }

        var daemonManaged = Items.Where(item => item.Impact == ExitImpact.DaemonManagedContinues).ToArray();
        if (daemonManaged.Length > 0)
        {
            if (lines.Count > 0) lines.Add("");
            lines.Add($"daemon 已接收、退出后继续运行的托管事项（{daemonManaged.Sum(item => item.EffectiveCount)} 项）：");
            AppendGrouped(lines, daemonManaged);
        }

        var informational = Items.Where(item => item.Impact == ExitImpact.ObservationOnly).ToArray();
        if (informational.Length > 0 && lines.Count > 0)
        {
            lines.Add("");
            AppendGrouped(lines, informational);
        }

        lines.Add("");
        lines.Add("共享 daemon 将继续运行；关闭客户端不会停止 daemon，也不会必然终止已发送或已下发到远端的命令。" +
            (DaemonManagedCount > 0 ? "daemon 托管的任务退出后仍可在重开客户端后查询。" : ""));
        return string.Join("\n", lines);
    }

    private static void AppendGrouped(List<string> lines, IEnumerable<ExitStateItem> source)
    {
        foreach (var group in source.GroupBy(item => item.Subject).OrderBy(group => (int)group.Key))
        {
            int count = group.Sum(item => item.EffectiveCount);
            lines.Add($"· {group.Key.Title()} × {count}");
            foreach (var impactGroup in group.GroupBy(item => item.Impact).OrderByDescending(g => g.Key.Rank()))
            {
                string details = string.Join("；", impactGroup.Select(item =>
                    string.IsNullOrWhiteSpace(item.Label) ? item.Detail : $"{item.Label}（{item.Detail}）")
                    .Distinct(StringComparer.Ordinal).Take(3));
                lines.Add($"    影响：{impactGroup.Key.Label()} — {details}");
            }
        }
    }
}

internal static class LifecycleCollector
{
    /// <summary>Deduplicates by (Subject, StableId, DaemonInstance) keeping the strongest impact and
    /// largest count, so repeated model emissions cannot inflate the user-facing counts.</summary>
    internal static ExitStateSnapshot Build(IEnumerable<ExitStateItem> source, string daemonInstance = "",
        DateTimeOffset? capturedAt = null)
    {
        var merged = new Dictionary<string, ExitStateItem>(StringComparer.Ordinal);
        foreach (var raw in source)
        {
            if (raw == null) continue;
            var item = raw with
            {
                DaemonInstance = string.IsNullOrEmpty(raw.DaemonInstance) ? daemonInstance : raw.DaemonInstance,
                Label = raw.Label ?? "",
                Detail = raw.Detail ?? ""
            };
            if (merged.TryGetValue(item.Key, out var existing))
            {
                var winner = item.Impact.Rank() >= existing.Impact.Rank() ? item : existing;
                merged[item.Key] = winner with { Count = Math.Max(item.EffectiveCount, existing.EffectiveCount) };
            }
            else merged[item.Key] = item;
        }
        var ordered = merged.Values
            .OrderByDescending(item => item.Impact.Rank())
            .ThenBy(item => item.Subject)
            .ThenBy(item => item.StableId, StringComparer.Ordinal)
            .ToArray();
        return new ExitStateSnapshot(ordered, capturedAt ?? DateTimeOffset.UtcNow);
    }
}

/// <summary>
/// WA04 C2 re-verification after confirmation. Re-prompts only when blocking work newly appeared or
/// an existing item became more severe / grew in count. Items merely finishing or daemon-managed
/// informational changes do not re-prompt; capped by MaxConfirmations so flapping state cannot trap
/// the user in an infinite dialog loop.
/// </summary>
internal static class ExitConfirmationPolicy
{
    internal enum Action { Release, AskAgain, CancelExit }

    internal static Action AfterConfirmation(ExitStateSnapshot confirmed, ExitStateSnapshot current, int round)
    {
        if (!NeedsReconfirm(confirmed, current)) return Action.Release;
        return round < MaxConfirmations ? Action.AskAgain : Action.CancelExit;
    }

    internal const int MaxConfirmations = 2;

    internal static bool NeedsReconfirm(ExitStateSnapshot confirmed, ExitStateSnapshot current)
    {
        if (!current.RequiresConfirmation) return false;
        if (!confirmed.RequiresConfirmation) return true;
        var before = confirmed.BlockingItems.ToDictionary(item => item.Key, StringComparer.Ordinal);
        foreach (var item in current.BlockingItems)
        {
            if (!before.TryGetValue(item.Key, out var prior)) return true;
            if (item.Impact.Rank() > prior.Impact.Rank() || item.EffectiveCount > prior.EffectiveCount) return true;
        }
        return false;
    }
}

// Small read-only child-window snapshots used by the collector and by automation tests.
internal sealed record ExecutionWindowLifecycle(bool Running, string? Kind, string? ActiveRequestId,
    string? UnconfirmedRequestId, string? LastRequestId);

internal sealed record SnippetRunLifecycle(bool Executing, bool Unconfirmed, bool Previewing,
    string SnippetName, Guid? LastRunId, string? LastTargetHost);

internal sealed record SharedFileBatchLifecycle(bool Busy, bool SubmittingWrite, Guid? BatchId,
    bool BatchFinished, bool Unconfirmed);
