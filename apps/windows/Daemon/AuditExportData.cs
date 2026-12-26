using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Text.Json;

namespace Agent2SSHNative;

internal enum AuditResultFilter { All, Success, Failed, TerminalSubmitted, Prevented }

internal static class AuditResults
{
    internal static AuditEntry[] Apply(IEnumerable<AuditEntry> entries, AuditResultFilter filter) =>
        entries.Where(entry => filter switch
        {
            AuditResultFilter.Success => !entry.TerminalInput && !entry.Prevented &&
                (entry.Outcome == "success" || (entry.Outcome == null && entry.ExitCode == 0)),
            AuditResultFilter.Failed => !entry.TerminalInput && !entry.Prevented &&
                (entry.Outcome is "error" or "timeout" || (entry.Outcome == null && entry.ExitCode is not (null or 0))),
            AuditResultFilter.TerminalSubmitted => !entry.Prevented && entry.TerminalInput &&
                (entry.Outcome == "submitted" || (entry.Outcome == null && entry.ExitCode == 0)),
            AuditResultFilter.Prevented => entry.Prevented || entry.Outcome == "blocked",
            _ => true
        }).ToArray();

    internal static bool ServerExportAllowed(AuditResultFilter filter) => filter == AuditResultFilter.All;
}

internal static class AuditExportData
{
    private static readonly string[] csvFields =
        ["id", "ts", "host", "command", "exit_code", "duration_ms", "risk_level", "reason", "change_id", "source"];

    internal static string SelectionJson(IEnumerable<AuditEntry> rows) =>
        JsonSerializer.Serialize(rows.Select(Value), new JsonSerializerOptions { WriteIndented = true });

    internal static byte[] Visible(IEnumerable<AuditEntry> rows, AuditFormat format)
    {
        var text = new StringBuilder();
        if (format == AuditFormat.Csv)
            text.Append("id,timestamp,host,command,exit_code,duration_ms,risk_level,reason,change_id,source\n");
        foreach (var row in rows.Select(Value))
        {
            text.Append(format == AuditFormat.Jsonl ? JsonSerializer.Serialize(row) :
                string.Join(',', csvFields.Select(key => CsvField(row, key)))).Append('\n');
        }
        return Encoding.UTF8.GetBytes(text.ToString());
    }

    private static JsonElement Value(AuditEntry row) => row.Raw.ValueKind == JsonValueKind.Object
        ? row.Raw : JsonSerializer.SerializeToElement(row, DaemonClient.ReviewJson);

    private static string CsvField(JsonElement row, string key)
    {
        if (!row.TryGetProperty(key, out var field) || field.ValueKind == JsonValueKind.Null) return "";
        var text = field.ValueKind == JsonValueKind.String ? field.GetString()! : field.GetRawText();
        return text.Contains(',') || text.Contains('"') || text.Contains('\r') || text.Contains('\n')
            ? "\"" + text.Replace("\"", "\"\"") + "\"" : text;
    }

    internal static int Count(byte[] data, AuditFormat format)
    {
        string text = Encoding.UTF8.GetString(data);
        if (format == AuditFormat.Jsonl) return text.Split('\n').Count(line => !string.IsNullOrWhiteSpace(line));
        bool quoted = false;
        bool content = false;
        int records = 0;
        foreach (char ch in text)
        {
            if (ch == '"') quoted = !quoted;
            if (ch == '\n' && !quoted)
            {
                if (content) records++;
                content = false;
            }
            else if (ch != '\r') content = true;
        }
        return Math.Max(0, records + (content ? 1 : 0) - 1);
    }

    internal static bool TryDate(string text, bool endOfDay, out DateTimeOffset? result)
    {
        result = null;
        if (string.IsNullOrWhiteSpace(text)) return true;
        text = text.Trim();
        if (DateOnly.TryParseExact(text, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var day))
        {
            result = new DateTimeOffset(day.ToDateTime(endOfDay ? TimeOnly.MaxValue : TimeOnly.MinValue));
            return true;
        }
        if (!DateTimeOffset.TryParseExact(text, ["yyyy-MM-dd HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ssK", "O"],
                CultureInfo.InvariantCulture, DateTimeStyles.AssumeLocal, out var parsed)) return false;
        result = parsed;
        return true;
    }
}
