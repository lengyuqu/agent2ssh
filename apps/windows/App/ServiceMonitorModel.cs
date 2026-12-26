using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

internal enum MonitorPeriod { Day, Week, Month, All }
internal enum MonitorGranularity { Hourly, Daily }
internal enum MonitorIssue { Offline, Unsupported, Refused, Changed, InvalidResponse }

internal static class ServiceMonitorModel
{
    private static readonly JsonSerializerOptions SummaryJson = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower) },
        WriteIndented = true
    };

    internal static string Query(this MonitorPeriod period) => period switch
    {
        MonitorPeriod.Day => "24h",
        MonitorPeriod.Week => "7d",
        MonitorPeriod.Month => "30d",
        _ => "all"
    };

    internal static string ResponsePeriod(this MonitorPeriod period) =>
        period == MonitorPeriod.All ? "all" : $"last{period.Query()}";

    internal static string Message(this MonitorIssue issue) => issue switch
    {
        MonitorIssue.Changed => "服务实例或登记已变化，请刷新服务列表并重新选择",
        MonitorIssue.Unsupported => "当前版本不支持此读取",
        MonitorIssue.Refused => "服务拒绝读取，远程总量需要无限制的登记和服务许可",
        MonitorIssue.InvalidResponse => "服务返回了无法识别的监控数据",
        _ => "服务离线或读取失败"
    };

    internal static string Export(IEnumerable<(bool Local, MonitorRecord Record)> selected, MonitorPeriod period,
        MonitorGranularity granularity, DateTimeOffset now) => JsonSerializer.Serialize(new
        {
            ExportedAt = now,
            Period = period.Query(),
            Granularity = granularity,
            Services = selected.Select((item, i) =>
            {
                var (local, record) = item;
                var sample = record.Sample;
                var trend = record.TrendFor(period);
                // Only structured counts and time values leave this window. Alias, instance,
                // hostname, endpoint, profile path and arbitrary server text are all excluded.
                return new
                {
                    Service = i + 1,
                    Local = local,
                    SampledAt = sample?.CapturedAt,
                    Stale = record.IsStale(now),
                    record.Issue,
                    CountersResetAt = record.ResetAt,
                    UptimeSeconds = sample?.Process.UptimeSecs,
                    Counters = sample?.Counters.Value,
                    CountersIssue = sample?.Counters.Issue,
                    TrendIssue = trend?.Issue,
                    Trend = trend?.Value is { } value ? new
                    {
                        value.TotalExecutions,
                        value.SuccessCount,
                        value.FailureCount,
                        value.BlockedCount,
                        value.FailureRate,
                        AverageDurationMs = value.TotalExecutions > 0 ? (double?)value.AvgDurationMs : null,
                        value.RiskDistribution,
                        Timeline = value.Buckets(granularity)
                    } : null
                };
            }).ToArray()
        }, SummaryJson);
}

internal sealed record MonitorHealth(
    [property: JsonRequired] bool Ok,
    [property: JsonRequired] string Version,
    [property: JsonRequired] int Pid,
    [property: JsonRequired] string ConfigDir,
    Guid? InstanceId, ulong? UptimeSecs, bool? ConfigDirAvailable, bool? EmbeddedSshAvailable,
    bool? EmbeddedKeygenAvailable, string[]? Capabilities)
{
    internal bool SupportsRemoteMetrics => Capabilities?.Contains("remote.workflow.metrics") == true;

    internal bool SameProcess(MonitorHealth other) =>
        Pid == other.Pid && InstanceId == other.InstanceId && ConfigDir == other.ConfigDir;

    internal bool RestartedSince(MonitorHealth other) =>
        !SameProcess(other) || (UptimeSecs is { } current && other.UptimeSecs is { } previous && current < previous);
}

internal sealed record MonitorReuse(
    [property: JsonRequired] ulong Established,
    [property: JsonRequired] ulong ReusedChannels,
    [property: JsonRequired] ulong Joined,
    [property: JsonRequired] ulong Fallbacks,
    [property: JsonRequired] ulong IdleReaped,
    [property: JsonRequired] ulong ConnectMs,
    [property: JsonRequired] ulong WaitMs)
{
    internal bool DecreasedFrom(MonitorReuse prior) => Established < prior.Established ||
        ReusedChannels < prior.ReusedChannels || Joined < prior.Joined || Fallbacks < prior.Fallbacks ||
        IdleReaped < prior.IdleReaped || ConnectMs < prior.ConnectMs || WaitMs < prior.WaitMs;
}

internal sealed record MonitorCounters(
    [property: JsonRequired] ulong RequestsTotal,
    [property: JsonRequired] ulong ExecTotal,
    [property: JsonRequired] ulong ExecBlockedTotal,
    [property: JsonRequired] ulong ExecTotalDurationMs,
    [property: JsonRequired] ulong ApprovalsTotal, MonitorReuse? SshAutoReuse)
{
    internal double? AverageDurationMs => ExecTotal == 0 ? null : (double)ExecTotalDurationMs / ExecTotal;

    internal bool DecreasedFrom(MonitorCounters prior) => RequestsTotal < prior.RequestsTotal ||
        ExecTotal < prior.ExecTotal || ExecBlockedTotal < prior.ExecBlockedTotal ||
        ExecTotalDurationMs < prior.ExecTotalDurationMs || ApprovalsTotal < prior.ApprovalsTotal ||
        (prior.SshAutoReuse is { } previous && SshAutoReuse?.DecreasedFrom(previous) == true);
}

internal sealed record MonitorRisk(
    [property: JsonRequired] ulong Low, [property: JsonRequired] ulong Medium,
    [property: JsonRequired] ulong High, [property: JsonRequired] ulong Blocked);
internal sealed record MonitorHour(
    [property: JsonRequired] DateTimeOffset Hour,
    [property: JsonRequired] ulong Count,
    [property: JsonRequired] ulong Failures);
internal sealed record MonitorBucket(DateTimeOffset Start, ulong Count, ulong Failures);
internal sealed record MonitorTrend(
    [property: JsonRequired] string Period,
    [property: JsonRequired] ulong TotalExecutions,
    [property: JsonRequired] ulong SuccessCount,
    [property: JsonRequired] ulong FailureCount,
    [property: JsonRequired] ulong BlockedCount,
    [property: JsonRequired] double FailureRate,
    [property: JsonRequired] MonitorRisk RiskDistribution,
    [property: JsonRequired] double AvgDurationMs,
    [property: JsonRequired] MonitorHour[] HourlyBreakdown)
{
    internal MonitorBucket[] Buckets(MonitorGranularity granularity) => HourlyBreakdown.GroupBy(hour =>
    {
        var utc = hour.Hour.UtcDateTime;
        return new DateTimeOffset(utc.Year, utc.Month, utc.Day,
            granularity == MonitorGranularity.Hourly ? utc.Hour : 0, 0, 0, TimeSpan.Zero);
    }).OrderBy(group => group.Key).Select(group => new MonitorBucket(group.Key,
        group.Aggregate(0UL, (sum, hour) => checked(sum + hour.Count)),
        group.Aggregate(0UL, (sum, hour) => checked(sum + hour.Failures)))).ToArray();
}

internal sealed record MonitorRead<T>(T? Value, MonitorIssue? Issue) where T : class;
internal sealed record MonitorSample(MonitorHealth Process, DateTimeOffset CapturedAt, MonitorPeriod Period,
    MonitorRead<MonitorCounters> Counters, MonitorRead<MonitorTrend> Trend);

internal sealed class MonitorRecord
{
    private MonitorHealth? lastProcess;
    private MonitorCounters? lastCounters;

    internal MonitorSample? Sample { get; private set; }
    internal MonitorIssue? Issue { get; private set; }
    internal DateTimeOffset? ResetAt { get; private set; }

    internal void ClearSelection()
    {
        Sample = null;
        Issue = null;
        ResetAt = null;
    }

    internal void Apply(MonitorRead<MonitorSample> result)
    {
        Issue = result.Issue;
        if (result.Value is not { } sample) return;
        if (lastProcess != null && sample.Process.RestartedSince(lastProcess))
        {
            ResetAt = sample.CapturedAt;
            lastCounters = null;
        }
        lastProcess = sample.Process;
        if (sample.Counters.Value is { } counters)
        {
            if (lastCounters != null && counters.DecreasedFrom(lastCounters)) ResetAt = sample.CapturedAt;
            lastCounters = counters;
        }
        Sample = sample;
    }

    internal MonitorRead<MonitorTrend>? TrendFor(MonitorPeriod period) => Sample?.Period == period ? Sample.Trend : null;

    internal bool IsStale(DateTimeOffset now) => Sample is { } sample &&
        (Issue != null || now - sample.CapturedAt >= TimeSpan.FromSeconds(45));
}

internal sealed class MonitorRefreshScope
{
    private long generation;
    internal long Current => generation;
    internal long Advance() => ++generation;
    internal bool IsCurrent(long value) => value == generation;
}
