using System;

namespace Agent2SSHNative;

internal enum GateControlState { Idle, PromptOpen, Submitting }

internal sealed record GatePromptSession(long Sequence, int Epoch, string InstanceKey, bool Pause,
    string? PriorReason, string? PriorUpdatedBy, DateTimeOffset? PriorUpdatedAt);

/// <summary>
/// WA04 C4 pure state machine for the pause/resume confirmation. All entry points share this one
/// model: opening a prompt twice is refused, cancelling writes nothing, only a matching open session
/// can begin one submit, and stale replies from an old instance/epoch are rejected.
/// </summary>
internal sealed class GateControlModel
{
    private long sequence;
    private int epoch;

    internal GateControlState State { get; private set; }
    internal GatePromptSession? CurrentSession { get; private set; }
    internal string? SubmittedReason { get; private set; }
    internal long WriteCount { get; private set; }
    internal int Epoch => epoch;

    internal bool TryOpenPrompt(string instanceKey, GateStatus? gate, out GatePromptSession session)
    {
        session = null!;
        if (State != GateControlState.Idle || gate == null || string.IsNullOrWhiteSpace(instanceKey)) return false;
        session = new GatePromptSession(++sequence, epoch, instanceKey, !gate.Paused, gate.Reason, gate.UpdatedBy, gate.UpdatedAt);
        CurrentSession = session;
        SubmittedReason = null;
        State = GateControlState.PromptOpen;
        return true;
    }

    internal bool CancelPrompt(GatePromptSession session)
    {
        if (State != GateControlState.PromptOpen || !Equals(CurrentSession, session)) return false;
        CurrentSession = null;
        State = GateControlState.Idle;
        return true;
    }

    internal bool TryBeginSubmit(GatePromptSession session, string? reason)
    {
        if (State != GateControlState.PromptOpen || !Equals(CurrentSession, session)) return false;
        State = GateControlState.Submitting;
        SubmittedReason = string.IsNullOrWhiteSpace(reason) ? null : reason.Trim();
        WriteCount++;
        return true;
    }

    internal bool IsCurrent(GatePromptSession session, string instanceKey) =>
        session.Epoch == epoch && string.Equals(session.InstanceKey, instanceKey, StringComparison.Ordinal) &&
        Equals(CurrentSession, session);

    internal bool CompleteSubmit(GatePromptSession session)
    {
        if (State != GateControlState.Submitting || !Equals(CurrentSession, session)) return false;
        State = GateControlState.Idle;
        CurrentSession = null;
        SubmittedReason = null;
        return true;
    }

    /// <summary>Called on daemon switch/rediscovery/disconnect: bumps the epoch so any late
    /// reply from the previous instance can never mutate the new instance's Gate UI.</summary>
    internal void ResetForInstanceChange()
    {
        epoch++;
        State = GateControlState.Idle;
        CurrentSession = null;
        SubmittedReason = null;
    }

    internal static string BuildPauseExplanation()
    {
        return "暂停将阻止的新请求：\n" +
            "· 非 desktop 来源（MCP、CLI、原生客户端 native、daemon_terminal 等）经 daemon 新发起的命令执行、" +
            "批量执行、Playbook、命令片段与后台执行派发，以及新交互终端会话接入（返回 HTTP 423，并记审计）。\n" +
            "对已有运行中任务的影响：\n" +
            "· 已经运行中的任务不会被中止，会继续执行至完成或超时；已建立的交互式终端连接不会被强制断开。\n" +
            "· 交互终端内已建立连接后的部分操作仍受各自接口校验约束；来源为 desktop 的请求豁免执行 Gate。\n" +
            "共享 daemon 不会因暂停或关闭本窗口而停止。";
    }

    internal static string BuildResumeExplanation(GateStatus gate)
    {
        string reason = string.IsNullOrWhiteSpace(gate.Reason) ? "未记录原因" : gate.Reason!;
        string by = string.IsNullOrWhiteSpace(gate.UpdatedBy) ? "未知来源" : gate.UpdatedBy!;
        string at = gate.UpdatedAt?.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss") ?? "未知时间";
        return $"当前暂停信息：{reason}\n由 {by} 设置于 {at}。\n\n" +
            "恢复后：\n" +
            "· 新请求将继续受当前风险策略与审批姿态约束；被策略标记为 blocked/禁止 的规则仍然拒绝。\n" +
            "· 不会自动改变审批姿态或任何风险规则；可填写恢复原因供审计追踪。";
    }
}
