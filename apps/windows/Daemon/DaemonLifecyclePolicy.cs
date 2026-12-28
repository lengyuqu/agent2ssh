using System;
using System.IO;
using System.Net.Http;
using System.Text.Json;
using System.Threading;

namespace Agent2SSHNative;

/// <summary>
/// WA04 C5: aligns with macOS <c>Daemon.isCompatibleVersion</c> (MAC-FIX-07).
/// Pre-1.0 daemon compatibility is SemVer-based (major 0, minor &gt;= 6); features are gated by
/// the capabilities advertised by <c>/health</c>. Process identity (PID + config_dir + token)
/// is still verified separately and unchanged.
/// </summary>
internal static class DaemonVersionPolicy
{
    internal const int MinimumMinorForMajorZero = 6;
    internal const string SupportedRangeText = "0.6.0 及以上 0.x 版本";

    internal static bool IsCompatibleVersion(string? version)
    {
        if (string.IsNullOrWhiteSpace(version)) return false;
        string trimmed = version.Trim();
        int cut = trimmed.IndexOfAny(['-', '+']);
        string core = cut >= 0 ? trimmed[..cut] : trimmed;
        var parts = core.Split('.', StringSplitOptions.None);
        if (parts.Length != 3) return false;
        Span<int> numbers = stackalloc int[3];
        for (int i = 0; i < 3; i++)
        {
            if (parts[i].Length == 0) return false;
            foreach (char c in parts[i])
                if (c is < '0' or > '9') return false;
            if (!int.TryParse(parts[i], out int value) || value < 0) return false;
            numbers[i] = value;
        }
        return numbers[0] == 0 && numbers[1] >= MinimumMinorForMajorZero;
    }
}

/// <summary>
/// WA04 C5: pure decisions for discovery, start vs rediscovery and automatic recovery after
/// disconnect or instance replacement. Rediscovery never starts a daemon; only the explicit
/// start action (or initial local discovery that allows start) may launch the bundled CLI.
/// </summary>
internal static class DaemonDiscoveryPolicy
{
    internal static bool ShouldClearStaleDaemon(string? verdict, string? pidLock, string? observationState,
        string? healthState, bool cleared, bool allowStart, bool listening) =>
        !cleared && allowStart &&
        verdict == "stale" && pidLock == "free" &&
        observationState == "absent" && healthState == "inactive" && !listening;

    internal static bool ShouldStartDaemon(string? verdict, string? pidLock, string? healthState,
        bool attempted, bool allowStart, bool listening) =>
        !attempted && allowStart && !string.IsNullOrEmpty(verdict) &&
        pidLock == "free" && verdict == "not-running" && healthState == "inactive" && !listening;

    internal static int BackoffSeconds(int failureCount, int initialSeconds = 5, int maxSeconds = 60)
    {
        if (initialSeconds < 1) initialSeconds = 1;
        if (maxSeconds < initialSeconds) maxSeconds = initialSeconds;
        if (failureCount <= 1) return initialSeconds;
        double value = initialSeconds;
        for (int i = 1; i < failureCount; i++)
        {
            value *= 2;
            if (value >= maxSeconds) return maxSeconds;
        }
        return Math.Min(maxSeconds, (int)value);
    }

    internal static bool ShouldAutoRediscover(bool closed, bool everConnected, bool clientConnected,
        bool findingInProgress, DateTimeOffset now, DateTimeOffset nextAttempt) =>
        !closed && everConnected && !clientConnected && !findingInProgress && now >= nextAttempt;
}

/// <summary>Daemon answered /health but its version is outside the supported pre-1.0 range.
/// Deliberately NOT a DaemonInstanceChangedException, so callers do not spin in rediscovery.</summary>
internal sealed class DaemonVersionMismatchException(string actual, string clientVersion)
    : System.IO.IOException(
        $"daemon 版本 {actual} 不在兼容范围（{DaemonVersionPolicy.SupportedRangeText}，客户端 {clientVersion}）内，未连接该实例。")
{
    internal string Actual { get; } = actual;
}

internal enum GateWriteOutcomeKind { Acknowledged, Rejected, ResultUnknown, Cancelled }

/// <summary>
/// WA04 C4: separates "daemon explicitly answered and refused" from "reply lost / timeout / body
/// unreadable, daemon may have applied it". Never turns a refusal or a lost reply into success.
/// </summary>
internal static class GateFailureClassifier
{
    internal static GateWriteOutcomeKind Classify(Exception error, CancellationToken ct)
    {
        if (error is ManagementResultUnknownException) return GateWriteOutcomeKind.ResultUnknown;
        if (error is OperationCanceledException) return ct.IsCancellationRequested ? GateWriteOutcomeKind.Cancelled : GateWriteOutcomeKind.ResultUnknown;
        if (error is HttpRequestException http)
            return http.StatusCode.HasValue ? GateWriteOutcomeKind.Rejected : GateWriteOutcomeKind.ResultUnknown;
        if (error is JsonException or InvalidDataException) return GateWriteOutcomeKind.ResultUnknown;
        return GateWriteOutcomeKind.ResultUnknown;
    }

    internal static string BuildNotice(bool pause, GateWriteOutcomeKind kind, string? errorDetail,
        GateStatus? actualGate, bool rereadCompleted)
    {
        string action = pause ? "暂停" : "恢复";
        string actualLabel = actualGate == null ? "状态未知" : actualGate.Paused ? "已暂停" : "允许执行";
        string rereadSuffix = rereadCompleted && actualGate != null ? $"已重新读取执行状态，当前为{actualLabel}。" : "未能重新读取执行状态，请手动刷新核对。";
        return kind switch
        {
            GateWriteOutcomeKind.Acknowledged when rereadCompleted && actualGate != null && actualGate.Paused == pause
                => (pause ? "已暂停执行" : "已恢复执行") + $"（已重新读取 daemon 状态确认，当前为{actualLabel}）。" ,
            GateWriteOutcomeKind.Acknowledged
                => $"daemon 已响应，但{action}结果与回读不一致；{rereadSuffix}不会显示未确认的成功状态。",
            GateWriteOutcomeKind.Rejected
                => $"daemon 拒绝了本次{action}请求（未按预期生效：{TrimDetail(errorDetail)}）；{rereadSuffix}未显示为{action}成功。",
            GateWriteOutcomeKind.ResultUnknown
                => $"结果未确认（回复丢失或超时，{TrimDetail(errorDetail)}），{rereadSuffix}不会自动重发{action}请求。",
            _ => $"本次{action}已停止本地等待，结果以 daemon 实际状态为准；{rereadSuffix}不会自动重发。"
        };
    }

    private static string TrimDetail(string? detail)
    {
        if (string.IsNullOrWhiteSpace(detail)) return "无附加说明";
        string clean = detail.Replace('\r', ' ').Replace('\n', ' ').Trim();
        return clean.Length <= 140 ? clean : clean[..140] + "…";
    }
}
