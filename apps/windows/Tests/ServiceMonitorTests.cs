using System.Net;
using System.Text.Json;
using Agent2SSHNative;

internal static class ServiceMonitorTests
{
    internal static void Verify()
    {
        var now = DateTimeOffset.Parse("2026-12-27T11:34:56Z");
        var process = new MonitorHealth(true, "fixture-version", 50, "fixture-private-directory",
            Guid.NewGuid(), 300, true, true, null, ["remote.workflow.metrics"]);
        var counters = new MonitorCounters(31, 5, 1, 33, 2, new(4, 3, 2, 1, 3, 50, 10));
        var trend = JsonSerializer.Deserialize<MonitorTrend>("""
            {
                "period": "last24h", "total_executions": 6, "success_count": 4,
                "failure_count": 2, "blocked_count": 1, "failure_rate": 0.33333333333,
                "risk_distribution": { "low": 3, "medium": 1, "high": 1, "blocked": 1 },
                "avg_duration_ms": 1.75,
                "top_hosts": [{ "host": "fixture-private-host", "count": 6 }],
                "hourly_breakdown": [
                    { "hour": "2026-12-27T07:00:00Z", "count": 3, "failures": 2 },
                    { "hour": "2026-12-26T23:00:00Z", "count": 1, "failures": 0 },
                    { "hour": "2026-12-26T21:00:00Z", "count": 2, "failures": 0 }
                ]
            }
            """, DaemonClient.ReviewJson)!;
        Check(trend.Period == MonitorPeriod.Day.ResponsePeriod() && MonitorPeriod.Month.Query() == "30d" &&
              MonitorPeriod.All.ResponsePeriod() == "all", "Daemon accepts the period value sent by the UI");
        var hourly = trend.Buckets(MonitorGranularity.Hourly);
        var daily = trend.Buckets(MonitorGranularity.Daily);
        Check(hourly.Length == 3 && hourly[0].Start.Hour == 21 && hourly[2].Failures == 2 &&
              daily.Length == 2 && daily[0].Start.Hour == 0 && daily[0].Count == 3 && daily[1].Failures == 2,
            "UTC rollups retain failure counts and omit unsampled hours");
        Check(counters.AverageDurationMs == 6.6 && (counters with { ExecTotal = 0 }).AverageDurationMs == null,
            "No average duration is inferred without executions");
        try
        {
            _ = JsonSerializer.Deserialize<MonitorCounters>("""{"exec_total": 5}""", DaemonClient.ReviewJson);
            throw new InvalidOperationException("Missing values were replaced with zero");
        }
        catch (JsonException) { }

        var local = new MonitorRecord();
        var peer = new MonitorRecord();
        var first = new MonitorSample(process, now, MonitorPeriod.Day, new(counters, null), new(trend, null));
        local.Apply(new(first, null));
        peer.Apply(new(first with { Process = process with { InstanceId = Guid.NewGuid() },
            Counters = new(counters with { ExecTotal = 9 }, null) }, null));
        Check(!local.IsStale(now.AddSeconds(44)) && local.IsStale(now.AddSeconds(45)) &&
              local.TrendFor(MonitorPeriod.Week) == null, "Staleness and trend windows are explicit");
        peer.Apply(new(null, MonitorIssue.Offline));
        Check(peer.IsStale(now) && peer.Sample?.Counters.Value?.ExecTotal == 9 &&
              local.Sample?.Counters.Value?.ExecTotal == 5, "Offline peer retains only its own last sample");
        var resetAt = now.AddMinutes(1);
        local.Apply(new(first with { CapturedAt = resetAt, Counters = new(null, MonitorIssue.Unsupported) }, null));
        Check(local.Sample?.Counters.Value == null && local.Sample?.Counters.Issue == MonitorIssue.Unsupported &&
              local.Sample?.Trend.Value?.TotalExecutions == 6, "Independent unsupported read does not mask trend");
        local.Apply(new(first with { CapturedAt = resetAt,
            Counters = new(counters with { SshAutoReuse = counters.SshAutoReuse! with { Joined = 0 } }, null) }, null));
        Check(local.ResetAt == resetAt, "Reuse resets are detected across a failed read");
        var restartAt = now.AddMinutes(2);
        local.Apply(new(first with { CapturedAt = restartAt, Process = process with { InstanceId = Guid.NewGuid() } }, null));
        Check(local.ResetAt == restartAt, "Instance changes detect reset even if counters have caught up");
        peer.ClearSelection();
        Check(peer.Sample == null && peer.Issue == null, "Re-selected target does not temporarily publish its former sample");

        var generation = new MonitorRefreshScope();
        var old = generation.Advance();
        var next = generation.Advance();
        Check(!generation.IsCurrent(old) && generation.IsCurrent(next), "Selection, hide or time-window change discards old responses");

        string summary = ServiceMonitorModel.Export([(true, local), (false, peer)], MonitorPeriod.Day,
            MonitorGranularity.Daily, restartAt);
        using var json = JsonDocument.Parse(summary);
        var rows = json.RootElement.GetProperty("services");
        Check(rows[0].GetProperty("trend").GetProperty("timeline").GetArrayLength() == 2 &&
              rows[0].GetProperty("counters").GetProperty("exec_total").GetUInt64() == 5 &&
              !rows[1].TryGetProperty("counters", out _) && !summary.Contains("fixture-private") &&
              !summary.Contains("fixture-version") && !summary.Contains("instance_id"),
            "Numeric export is scoped, preserves aggregation and strips service details");
        Check(DaemonClient.MonitorFailure(new HttpRequestException(null, null, HttpStatusCode.Conflict)) == MonitorIssue.Changed &&
              DaemonClient.MonitorFailure(new HttpRequestException(null, null, HttpStatusCode.Forbidden)) == MonitorIssue.Refused &&
              DaemonClient.MonitorFailure(new HttpRequestException(null, null, HttpStatusCode.PreconditionFailed)) == MonitorIssue.Unsupported,
            "Changed, refused and old service are separate outcomes");
        Console.WriteLine("service monitor models passed");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
