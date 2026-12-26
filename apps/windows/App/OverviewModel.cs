using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;

namespace Agent2SSHNative;

internal enum OverviewKind { Hosts, Approvals, Anomalies, Executions, Credentials, Daemon }
internal enum OverviewState { Loading, Ready, Empty, Unknown, Failed, Offline }
internal sealed record OverviewCard(OverviewKind Kind, OverviewState State, string Value, string Detail, string Scope = "");

internal readonly record struct OverviewAuditWindow(DateTimeOffset Since, DateTimeOffset Until)
{
    internal const int Limit = 5000;

    internal static OverviewAuditWindow EndingAt(DateTimeOffset now)
    {
        var until = DateTimeOffset.FromUnixTimeMilliseconds(now.ToUnixTimeMilliseconds());
        return new(until.AddHours(-24), until);
    }

    internal AuditQuery Query => new("", "", "", "", Since, Until, Limit);
    internal string Scope => $"过去 24 小时 · {OverviewModel.Time(Since)} 至 {OverviewModel.Time(Until)}（最多 {Limit} 条）";
}

internal sealed record OverviewAuditSample(OverviewAuditWindow Window, int Count, int Succeeded, int Failed,
    int OtherExecutions, bool ReachedLimit)
{
    internal static OverviewAuditSample From(AuditEntry[] rows, OverviewAuditWindow window)
    {
        int count = 0, success = 0, failed = 0, other = 0;
        foreach (var row in rows.Take(OverviewAuditWindow.Limit))
        {
            if (row.Ts < window.Since || row.Ts > window.Until) continue;
            count++;
            if (row.TerminalInput || row.Action is not (null or "exec")) continue;
            // A rejected command can carry outcome=error without ever executing.
            // Older audit entries only expose an exit code. Match macOS AuditEntry.result.
            string? outcome = row.Prevented ? "not_executed" : row.Outcome ??
                (row.ExitCode is int code ? code == 0 ? "success" : "error" : null);
            switch (outcome)
            {
                case "success": success++; break;
                case "error": failed++; break;
                default: other++; break;
            }
        }
        return new(window, count, success, failed, other, rows.Length >= OverviewAuditWindow.Limit);
    }

    internal string Scope => Window.Scope + (ReachedLimit ? " · 已达到上限，较早记录可能未计入" : "");
}

/// <summary>Each summary uses data from a single daemon identity. Missing reads stay distinct from empty ones.</summary>
internal sealed record OverviewInput(DateTimeOffset Now, int? Pid = null, string? Version = null,
    bool Online = false, bool Discovering = false, bool Loading = false, bool EventStreamOnline = false,
    bool EventStreamInterrupted = false, DateTimeOffset? LastOnlineAt = null, Inventory? Inventory = null,
    Retained[]? Connections = null, int Terminals = 0, string? ConnectionError = null,
    ReviewSnapshot? Review = null, string? ReviewError = null, ForwardStatus[]? Forwards = null,
    string? ForwardError = null, OverviewAuditSample? Audit = null, OverviewAuditWindow? AuditWindow = null,
    string? AuditError = null, bool CredentialsSupported = false, CredentialStatus? Credential = null,
    string? CredentialError = null);

internal static class OverviewModel
{
    internal static OverviewCard[] Build(OverviewInput input) =>
        [Hosts(input), Approvals(input), Anomalies(input), Audit(input), Credentials(input), Daemon(input)];

    internal static string Time(DateTimeOffset time) => time.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss");

    private static OverviewCard Missing(OverviewInput input, OverviewKind kind, string? error = null, string scope = "") =>
        !input.Online && !input.Discovering ? new(kind, OverviewState.Unknown, "未知", "离线，尚未取得有效快照。", scope) :
        error is not null ? new(kind, OverviewState.Failed, "读取失败", error, scope) :
        input.Loading || input.Discovering ? new(kind, OverviewState.Loading, "读取中…", "正在读取状态。", scope) :
        new(kind, OverviewState.Unknown, "未知", "尚未取得有效快照。", scope);

    private static OverviewState CountState(OverviewInput input, int count) =>
        !input.Online ? OverviewState.Offline : count == 0 ? OverviewState.Empty : OverviewState.Ready;

    private static OverviewCard Hosts(OverviewInput input)
    {
        if (input.Inventory is not { } inventory) return Missing(input, OverviewKind.Hosts, input.ConnectionError);
        var connections = input.Connections ?? inventory.Connections;
        int count = inventory.Hosts.Length;
        int held = connections.Count(row => row is { Connected: true, Healthy: true, Reconnecting: false });
        int reconnecting = connections.Count(row => row.Reconnecting);
        int automatic = connections.Count(row => row.AutomaticTransport?.State is "active" or "idle");
        string detail = $"保持连接 {held} 台 · 自动复用 {automatic} 台 · 重连中 {reconnecting} 台 · 终端会话 {input.Terminals} 个";
        if (count == 0) detail = "尚未配置主机。";
        if (input.Online && input.ConnectionError is not null)
            return new(OverviewKind.Hosts, OverviewState.Failed, $"{count} 台主机", $"连接状态读取失败 · {input.ConnectionError}");
        return new(OverviewKind.Hosts, CountState(input, count), $"{count} 台主机", detail);
    }

    private static OverviewCard Approvals(OverviewInput input)
    {
        if ((input.Online && input.ReviewError is not null) || input.Review is not { } review)
            return Missing(input, OverviewKind.Approvals, input.ReviewError);
        int pending = review.Approvals.Count(row => row.Status == "pending" && row.ExpiresAt > input.Now);
        int resolved = review.Approvals.Count(row => row.Status != "pending");
        string detail = $"最近已处理 {resolved} 条（本次快照）" + (review.Gate.Paused ? " · 执行开关已暂停" : "");
        return new(OverviewKind.Approvals, CountState(input, pending), $"{pending} 条待审批", detail);
    }

    private static OverviewCard Anomalies(OverviewInput input)
    {
        var audit = input.Online && input.AuditError is not null ? null : input.Audit;
        var connections = input.Online && input.ConnectionError is not null ? null : input.Connections ?? input.Inventory?.Connections;
        var forwards = input.Online && input.ForwardError is not null ? null : input.Forwards;
        var gate = input.Online && input.ReviewError is not null ? null : input.Review?.Gate;
        var scope = audit?.Scope ?? input.AuditWindow?.Scope ?? "";
        if (audit == null && connections == null && forwards == null && gate == null)
            return Missing(input, OverviewKind.Anomalies, input.AuditError ?? input.ForwardError, scope);

        int badConnections = connections?.Count(row => row.Reconnecting || !string.IsNullOrEmpty(row.LastError) ||
            row is { Connected: true, Healthy: false } || row.State is "failed" or "unhealthy" or "recovery_failed") ?? 0;
        int badTunnels = forwards?.Count(row => row.State is "error" or "stopping_error" or "failed") ?? 0;
        int badExecutions = audit?.Failed ?? 0;
        int total = badConnections + badTunnels + badExecutions + (gate?.Paused == true ? 1 : 0);
        var parts = new List<string>();
        if (audit != null) parts.Add($"执行失败 {badExecutions} 条");
        if (connections != null) parts.Add($"连接异常 {badConnections} 条");
        if (forwards != null) parts.Add($"隧道失败 {badTunnels} 条");
        if (gate?.Paused == true) parts.Add("执行开关已暂停");
        var missing = new List<string>();
        if (audit == null) missing.Add("审计");
        if (connections == null) missing.Add("连接");
        if (forwards == null) missing.Add("隧道");
        if (gate == null) missing.Add("执行开关");
        if (missing.Count > 0) parts.Add($"状态未确认 · {string.Join('、', missing)}");
        string value = total > 0 ? $"{total} 项" : missing.Count == 0 ? "未发现异常" : "已检查项无异常";
        var state = !input.Online ? OverviewState.Offline : missing.Count > 0 ? OverviewState.Unknown : CountState(input, total);
        return new(OverviewKind.Anomalies, state, value, string.Join(" · ", parts), scope);
    }

    private static OverviewCard Audit(OverviewInput input)
    {
        if (input.Online && input.AuditError is not null)
            return Missing(input, OverviewKind.Executions, input.AuditError, input.AuditWindow?.Scope ?? "");
        if (input.Audit is not { } sample)
            return Missing(input, OverviewKind.Executions, scope: input.AuditWindow?.Scope ?? "");
        string detail = $"执行成功 {sample.Succeeded} · 执行失败 {sample.Failed}";
        if (sample.OtherExecutions != 0) detail += $" · 其他执行结果 {sample.OtherExecutions}";
        return new(OverviewKind.Executions, CountState(input, sample.Count), $"{sample.Count} 条记录", detail, sample.Scope);
    }

    private static OverviewCard Credentials(OverviewInput input)
    {
        if (input.Online && !input.CredentialsSupported)
            return new(OverviewKind.Credentials, OverviewState.Unknown, "状态不可用", "当前 daemon 未声明 secrets.unlock。");
        if ((input.Online && input.CredentialError is not null) || input.Credential is not { } credential)
            return Missing(input, OverviewKind.Credentials, input.CredentialError);
        string detail = $"自动加密 {(credential.Automatic ? "已开启" : "未开启")} · {(credential.Initialized ? "已初始化" : "未初始化")}";
        var state = !input.Online ? OverviewState.Offline : credential.KeyMissing ? OverviewState.Failed :
            credential.Ready ? OverviewState.Ready : credential.Initialized ? OverviewState.Ready : OverviewState.Empty;
        return new(OverviewKind.Credentials, state, credential.Label, detail);
    }

    private static OverviewCard Daemon(OverviewInput input)
    {
        if (!input.Online)
        {
            if (input.Discovering) return Missing(input, OverviewKind.Daemon);
            return new(OverviewKind.Daemon, input.LastOnlineAt == null ? OverviewState.Unknown : OverviewState.Offline, "离线",
                input.LastOnlineAt is { } at ? $"最后在线 {Time(at)}" : "尚未连接本地 daemon。");
        }
        string stream = input.EventStreamOnline ? "事件流在线" : input.EventStreamInterrupted ? "事件流中断，正在重连" : "正在等待事件流";
        return new(OverviewKind.Daemon, input.EventStreamInterrupted ? OverviewState.Failed :
            input.EventStreamOnline ? OverviewState.Ready : OverviewState.Loading,
            input.Version is { } version ? $"运行中 · {version}" : "运行中", $"PID {input.Pid} · {stream}");
    }
}

/// <summary>UI-thread lifecycle. A hidden or replaced scope retires the lease before canceling I/O.</summary>
internal sealed class OverviewRefreshGate
{
    internal sealed class Attempt : CancellationTokenSource { }
    private object? scope;
    private Attempt? current;
    private DateTimeOffset next;

    internal bool IsLoading => current != null;

    internal void SetScope(object? value)
    {
        if (ReferenceEquals(scope, value)) return;
        scope = value;
        next = default;
        var previous = current;
        current = null;
        previous?.Cancel();
    }

    internal Attempt? Begin(DateTimeOffset now, bool force)
    {
        if (scope == null || current != null || (!force && now < next)) return null;
        return current = new Attempt();
    }

    internal bool IsCurrent(Attempt attempt) => ReferenceEquals(current, attempt);

    internal void Complete(Attempt attempt, DateTimeOffset now)
    {
        if (!IsCurrent(attempt)) return;
        current = null;
        next = now.AddSeconds(60);
    }
}
