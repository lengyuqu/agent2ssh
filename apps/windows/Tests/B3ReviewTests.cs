using System.Text;
using System.Text.Json;
using Agent2SSHNative;

internal static class B3ReviewTests
{
    internal static void Verify()
    {
        var now = DateTimeOffset.Parse("2026-12-26T00:05:00Z");
        var first = new Approval(Guid.NewGuid(), "a", "echo first", "low", now, 300, "pending", null);
        var next = first with { Id = Guid.NewGuid(), Command = "echo next" };
        var resolved = first with { Status = "rejected" };
        var arrivals = new ApprovalArrivals();
        Check(arrivals.Observe([first, first], now).Select(x => x.Id).SequenceEqual([first.Id]), "Duplicate request once");
        Check(arrivals.Observe([resolved, next], now).Select(x => x.Id).SequenceEqual([next.Id]), "Same pending count, new id");
        Check(arrivals.Observe([next], now).Length == 0, "Reconnect snapshot no repeat");
        Check(arrivals.Observe([first], now).Length == 0, "Seen request cannot alert again in the same instance");
        Check(new ApprovalArrivals().Observe([first], now).Length == 1, "New instance has distinct delivery state");
        Check(new ApprovalArrivals().Observe([first], now.AddMinutes(6)).Length == 0, "Expired request no alert");
        var days = Enumerable.Range(0, 35).Select(i => resolved with
        {
            Id = Guid.NewGuid(),
            RequestedAt = now.AddMinutes(-i)
        }).ToArray();
        Check(ApprovalHistory.Select(days, false, now, TimeZoneInfo.Utc).SequenceEqual(days), "All retained approvals");
        Check(ApprovalHistory.Select(days, true, now, TimeZoneInfo.Utc).Length == 6, "Midnight local window");
        var zone = TimeZoneInfo.CreateCustomTimeZone("UTC+8", TimeSpan.FromHours(8), "UTC+8", "UTC+8");
        Check(ApprovalHistory.Select(days, true, now, zone).Length == 35, "Today uses requested time in local zone");

        var data = JsonSerializer.SerializeToElement(new { id = first.Id, command = "echo same" });
        var evt = new DaemonEvent(Guid.NewGuid(), "approval_requested", now, data);
        Check(evt.ApprovalId == first.Id && evt.AuditId == null && evt.Id != evt.ApprovalId, "Event and request id remain distinct");
        Check((evt with { EventType = "exec_completed" }).ApprovalId == null, "Generic activity id not interpreted as approval id");
        Check((evt with { Data = JsonSerializer.SerializeToElement(new { audit_id = next.Id }) }).AuditId == next.Id,
            "Only an explicit audit id establishes correlation");

        var query = new AuditQuery("a+b & 主", "mcp", "approved", "change + &?/", now.AddDays(-1), now, 50);
        var queryPath = query.Path();
        Check(queryPath.StartsWith("audit?host=a%2Bb%20%26%20%E4%B8%BB&agent=mcp&decision=approved&search=change%20%2B%20%26%3F%2F"),
            "Server-side query encodes all text independently");
        Check(queryPath.Contains("since=2026-12-25T00%3A05%3A00.0000000Z&until=2026-12-26T00%3A05%3A00.0000000Z&limit=50"),
            "Explicit UTC bounds and cap");
        Check(query.Path(AuditFormat.Csv) == queryPath.Replace("audit?", "audit/export?", StringComparison.Ordinal) + "&format=csv",
            "Service export uses identical conditions and cap");
        Check(AuditExportData.TryDate("2026-12-26", true, out var until) && until?.TimeOfDay == TimeOnly.MaxValue.ToTimeSpan(),
            "Date-only end includes the selected day");
        Check(AuditExportData.TryDate(now.ToString("O"), false, out var time) && time == now &&
            !AuditExportData.TryDate("not-a-date", false, out _), "Explicit bounds validated");

        var item = new AuditEntry(now, "a", "echo", "low", "mcp", "exec", "success", "approved", "human",
            0, 2, null, null, null, false) { Id = next.Id };
        var terminal = item with { Action = "terminal_send", Outcome = "submitted" };
        var blocked = item with { Action = "terminal_send", Outcome = "blocked", Decision = "blocked" };
        var failed = item with { Outcome = "error", ExitCode = 1 };
        AuditEntry[] records = [item, terminal, blocked, failed, item with { Ts = now.AddDays(-10) }];
        Check(AuditResults.Apply(records, AuditResultFilter.Success).Length == 2, "PTY submission is not execution success");
        Check(AuditResults.Apply(records, AuditResultFilter.Failed).SequenceEqual([failed]), "Failed execution is separate");
        Check(AuditResults.Apply(records, AuditResultFilter.TerminalSubmitted).SequenceEqual([terminal]), "Submitted and blocked PTYs separate");
        Check(AuditResults.Apply(records, AuditResultFilter.Prevented).SequenceEqual([blocked]), "Blocked PTY remains visible");
        Check(!AuditResults.ServerExportAllowed(AuditResultFilter.Success), "Server export refuses local-only filter");
        Check(AuditModel.ByTime(records).Sum(x => x.Count) == records.Length &&
            AuditModel.HostByTime(records).Sum(x => x.Counts.Sum()) == records.Length, "Every visible row feeds time charts");

        var raw = JsonSerializer.SerializeToElement(new
        {
            id = item.Id, ts = item.Ts, host = "a", command = "echo \"comma,\nnewline\"", exit_code = 0, unknown_field = "保留"
        });
        item = item with { Raw = raw };
        var json = AuditExportData.Visible([item], AuditFormat.Jsonl);
        var csv = AuditExportData.Visible([item, item], AuditFormat.Csv);
        using var exported = JsonDocument.Parse(json);
        using var copied = JsonDocument.Parse(AuditExportData.SelectionJson([item]));
        Check(exported.RootElement.GetProperty("id").GetGuid() == item.Id &&
            copied.RootElement[0].GetProperty("unknown_field").GetString() == "保留", "Export and copy preserve daemon id and raw fields");
        Check(Encoding.UTF8.GetString(csv).Contains("\"echo \"\"comma,\nnewline\"\"\"") &&
            AuditExportData.Count(csv, AuditFormat.Csv) == 2, "CSV quotes multi-line command and counts records");
        Check(AuditExportData.Count(json, AuditFormat.Jsonl) == 1 && AuditExportData.Count([], AuditFormat.Jsonl) == 0,
            "JSONL count and empty result");
        Console.WriteLine("PASS B3 review: approval identity, history scope, audit query, rows, charts and exports");
    }

    private static void Check(bool value, string description)
    {
        if (!value) throw new InvalidOperationException($"B3 review: {description}");
    }
}
