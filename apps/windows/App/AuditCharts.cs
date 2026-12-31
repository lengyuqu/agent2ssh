using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

/// <summary>One bucket of an audit chart: a label and how many records fell into it.</summary>
internal sealed record AuditBucket(string Label, int Count);

/// <summary>Aggregate precisely the rows visible in the audit list.</summary>
internal static class AuditModel
{
    internal const int QueryLimit = 50;
    private const int MaximumTimeBuckets = 12;

    internal static AuditBucket[] ByTime(AuditEntry[] entries)
    {
        if (entries.Length == 0) return [];
        var window = TimeBuckets(entries);
        var counts = new int[window.Count];
        foreach (var entry in entries) counts[window.Index(entry)]++;
        return counts.Select((count, index) => new AuditBucket(window.Label(index), count)).ToArray();
    }

    internal static AuditBucket[] ByRisk(AuditEntry[] entries) =>
        Group(entries, item => item.RiskUnclassified ? "未经风险分类" : RiskLabel(item.RiskLevel), ordered: true);

    internal static AuditBucket[] BySource(AuditEntry[] entries) =>
        Group(entries, item => string.IsNullOrWhiteSpace(item.Source) ? "未标注" : item.Source!);

    internal static AuditBucket[] ByDecision(AuditEntry[] entries) =>
        Group(entries, item => DecisionLabel(item.Decision));

    internal static (string Host, int[] Counts)[] HostByTime(AuditEntry[] entries)
    {
        if (entries.Length == 0) return [];
        var window = TimeBuckets(entries);
        return entries.GroupBy(item => item.Host).OrderBy(group => group.Key, StringComparer.Ordinal)
            .Select(group =>
            {
                var counts = new int[window.Count];
                foreach (var entry in group) counts[window.Index(entry)]++;
                return (group.Key, counts);
            }).ToArray();
    }

    private sealed record TimeWindow(DateTimeOffset Start, long StepTicks, int Count)
    {
        internal int Index(AuditEntry entry) => (int)((entry.Ts - Start).Ticks / StepTicks);
        internal string Label(int index) => Start.AddTicks(index * StepTicks).ToLocalTime().ToString("MM-dd HH:mm");
    }

    private static TimeWindow TimeBuckets(AuditEntry[] entries)
    {
        var start = entries.Min(item => item.Ts);
        var end = entries.Max(item => item.Ts);
        long ticks = (end - start).Ticks;
        long step = Math.Max(TimeSpan.TicksPerMinute, ticks / MaximumTimeBuckets + 1);
        return new TimeWindow(start, step, (int)(ticks / step) + 1);
    }

    private static AuditBucket[] Group(AuditEntry[] entries, Func<AuditEntry, string> key, bool ordered = false)
    {
        var groups = entries.GroupBy(key)
            .Select(group => new AuditBucket(group.Key, group.Count()));
        // Risk has a meaningful order (low → blocked); the others sort by volume.
        return ordered
            ? groups.OrderBy(item => RiskOrder(item.Label)).ToArray()
            : groups.OrderByDescending(item => item.Count).ThenBy(item => item.Label, StringComparer.Ordinal).ToArray();
    }

    private static int RiskOrder(string label) => label switch
    {
        "低风险" => 0, "中风险" => 1, "高风险" => 2, "极高风险" => 3, _ => 4
    };

    private static string RiskLabel(string risk) => risk switch
    {
        "low" => "低风险", "medium" => "中风险", "high" => "高风险", "blocked" => "极高风险", _ => risk
    };

    private static string DecisionLabel(string? decision) => decision switch
    {
        "pending" => "待审批", "approved" => "已批准", "approved_rewritten" => "已改写并批准",
        "rejected" => "已拒绝", "timed_out" => "已过期", "revoked" => "已撤销",
        "auto_allowed" => "规则放行", "blocked" => "已拦截", _ => decision ?? "无记录"
    };

    /// <summary>
    /// A compact text rendering for the chart strip. Bars are scaled to the largest bucket so a
    /// quiet window still shows its shape instead of a row of dots.
    /// </summary>
    internal static string Render(AuditBucket[] buckets, int width = 24)
    {
        if (buckets.Length == 0) return "（无数据）";
        int max = Math.Max(1, buckets.Max(item => item.Count));
        var lines = new List<string>();
        foreach (var bucket in buckets)
        {
            int filled = (int)Math.Round(bucket.Count * (double)width / max);
            lines.Add($"{bucket.Label}  {new string('█', filled)}{new string('·', width - filled)}  {bucket.Count}");
        }
        return string.Join("\n", lines);
    }

    internal static string Coverage(int shown, int limit) => shown switch
    {
        0 => $"没有匹配的审计记录（单次查询上限 {limit} 条）",
        _ when shown >= limit => $"显示最近 {shown} 条（已达单次查询上限 {limit}，可缩小条件查找更早的记录）",
        _ => $"显示 {shown} 条 · 单次查询上限 {limit} 条"
    };
}
