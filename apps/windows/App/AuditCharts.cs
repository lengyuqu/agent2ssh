using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

/// <summary>One bucket of an audit chart: a label and how many records fell into it.</summary>
internal sealed record AuditBucket(string Label, int Count);

/// <summary>
/// PW10 / F64: audit filtering and chart aggregation computed from the records the window already
/// fetched. `/audit` is capped at 50 rows per query, so the charts describe that window and say so
/// rather than implying a full history.
/// </summary>
internal static class AuditModel
{
    /// <summary>How far back the audit list reaches, matching the daemon's own limit.</summary>
    internal const int QueryLimit = 50;

    /// <summary>
    /// The filters the audit page offers. An empty field means "no constraint"; `From` is the
    /// oldest record the window kept.
    /// </summary>
    internal sealed record Filter(string Host, string Source, string Decision, string Search,
        TimeSpan? Window)
    {
        internal static readonly Filter None = new("", "", "", "", null);
    }

    internal static AuditEntry[] Apply(AuditEntry[] entries, Filter filter, DateTimeOffset now)
    {
        IEnumerable<AuditEntry> query = entries;
        if (filter.Host.Length > 0)
            query = query.Where(item => item.Host.Contains(filter.Host, StringComparison.OrdinalIgnoreCase));
        if (filter.Source.Length > 0)
            query = query.Where(item => (item.Source ?? "").Contains(filter.Source, StringComparison.OrdinalIgnoreCase));
        if (filter.Decision.Length > 0)
            query = query.Where(item => (item.Decision ?? "").Contains(filter.Decision, StringComparison.OrdinalIgnoreCase));
        if (filter.Search.Length > 0)
            query = query.Where(item =>
                item.Command.Contains(filter.Search, StringComparison.OrdinalIgnoreCase) ||
                (item.OriginalCommand?.Contains(filter.Search, StringComparison.OrdinalIgnoreCase) ?? false) ||
                (item.Reason?.Contains(filter.Search, StringComparison.OrdinalIgnoreCase) ?? false) ||
                (item.ChangeId?.Contains(filter.Search, StringComparison.OrdinalIgnoreCase) ?? false));
        if (filter.Window is { } window)
        {
            var from = now - window;
            query = query.Where(item => item.Ts >= from);
        }
        return query.ToArray();
    }

    /// <summary>Records per hour over the selected window, oldest first, with empty hours kept.</summary>
    internal static AuditBucket[] ByHour(AuditEntry[] entries, TimeSpan window, DateTimeOffset now)
    {
        int hours = Math.Max(1, (int)Math.Ceiling(window.TotalHours));
        // 24 points is the widest a compact strip can show without becoming a smear.
        if (hours > 24) hours = 24;
        var start = now.AddHours(-hours + 1);
        var counts = new int[hours];
        foreach (var entry in entries)
        {
            var delta = entry.Ts - start;
            if (delta < TimeSpan.Zero) continue;
            int index = (int)delta.TotalHours;
            if (index >= 0 && index < hours) counts[index]++;
        }
        return Enumerable.Range(0, hours)
            .Select(index => new AuditBucket(start.AddHours(index).ToLocalTime().ToString("HH:00"), counts[index]))
            .ToArray();
    }

    internal static AuditBucket[] ByRisk(AuditEntry[] entries) =>
        Group(entries, item => RiskLabel(item.RiskLevel), ordered: true);

    internal static AuditBucket[] BySource(AuditEntry[] entries) =>
        Group(entries, item => string.IsNullOrWhiteSpace(item.Source) ? "未标注" : item.Source!);

    internal static AuditBucket[] ByDecision(AuditEntry[] entries) =>
        Group(entries, item => DecisionLabel(item.Decision));

    /// <summary>Host × hour heat rows: one row per host, one column per hour, empty hours kept.</summary>
    internal static (string Host, int[] Counts)[] HostByHour(AuditEntry[] entries, TimeSpan window,
        DateTimeOffset now)
    {
        int hours = Math.Max(1, Math.Min(24, (int)Math.Ceiling(window.TotalHours)));
        var start = now.AddHours(-hours + 1);
        return entries
            .GroupBy(item => item.Host)
            .OrderBy(group => group.Key, StringComparer.Ordinal)
            .Select(group =>
            {
                var counts = new int[hours];
                foreach (var entry in group)
                {
                    var delta = entry.Ts - start;
                    if (delta < TimeSpan.Zero) continue;
                    int index = (int)delta.TotalHours;
                    if (index >= 0 && index < hours) counts[index]++;
                }
                return (group.Key, counts);
            })
            .ToArray();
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
        "低风险" => 0, "中风险" => 1, "高风险" => 2, "禁止" => 3, _ => 4
    };

    private static string RiskLabel(string risk) => risk switch
    {
        "low" => "低风险", "medium" => "中风险", "high" => "高风险", "blocked" => "禁止", _ => risk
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

    /// <summary>
    /// What the charts are actually drawn from. A trend over 24 hours that only had 50 records
    /// to work with is not a 24-hour history, and saying so is what keeps the bars honest.
    /// </summary>
    internal static string ChartScope(int records, TimeSpan window) =>
        $"{records} 条记录（单次查询上限 {QueryLimit}）· 时间窗 {(int)window.TotalHours} 小时" +
        (records >= QueryLimit ? " · 样本已满，更早的记录不在图中" : "");

    /// <summary>The truncation notice the page shows when the 50-row window is full.</summary>
    internal static string Coverage(int shown, int limit) => shown >= limit
        ? $"显示最近 {shown} 条（已达单次查询上限 {limit}，更早的记录需缩小时间范围）"
        : $"显示最近 {shown} 条";
}
