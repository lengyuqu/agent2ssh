using System;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record ApprovalRewritePlan(Approval Request, Guid Instance)
{
    internal static bool IsPending(Approval approval, DateTimeOffset now) =>
        approval.Id != Guid.Empty && approval.Status == "pending" && approval.ExpiresAt > now;

    internal static bool HasExactRow(ReviewSnapshot snapshot, Approval request) =>
        snapshot.Approvals.Where(item => item.Id == request.Id).Take(2).ToArray() is [var current] && current == request;

    internal bool Matches(ReviewSnapshot snapshot, DateTimeOffset now) =>
        Instance != Guid.Empty && snapshot.ApprovalInstance == Instance &&
        Request.Context?.Rewritable == true && IsPending(Request, now) &&
        HasExactRow(snapshot, Request);

    internal string? Replacement(string draft)
    {
        string next = Normalize(draft);
        return next.Length > 0 && next != Normalize(Request.Command) ? next : null;
    }

    private static string Normalize(string text) => text.Replace("\r\n", "\n", StringComparison.Ordinal)
        .Replace('\r', '\n').Trim();

    internal string Difference(string draft)
    {
        string? replacement = Replacement(draft);
        if (replacement == null) return "请输入与原文不同的非空命令。";

        string[] oldLines = Normalize(Request.Command).Split('\n');
        string[] newLines = replacement.Split('\n');
        int first = 0;
        while (first < Math.Min(oldLines.Length, newLines.Length) && oldLines[first] == newLines[first])
            first++;
        int oldEnd = oldLines.Length, newEnd = newLines.Length;
        while (oldEnd > first && newEnd > first && oldLines[oldEnd - 1] == newLines[newEnd - 1])
        {
            oldEnd--;
            newEnd--;
        }
        return string.Join("\n", oldLines[first..oldEnd].Select(line => "− " + line)
            .Concat(newLines[first..newEnd].Select(line => "+ " + line)));
    }

    internal bool Confirmed(ReviewSnapshot snapshot, string command) =>
        snapshot.ApprovalInstance == Instance &&
        snapshot.Approvals.Where(item => item.Id == Request.Id).Take(2).ToArray() is [{ Status: "approved" } current] &&
        current.Host == Request.Host && current.Command == Request.Command &&
        current.RequestedAt == Request.RequestedAt && current.RewrittenCommand == command;
}

internal static class ApprovalPrefillTarget
{
    internal static HostEntry? Resolve(Approval approval, HostEntry[] hosts)
    {
        if (approval.Host == "local" || approval.Host.StartsWith("local:", StringComparison.Ordinal) ||
            string.IsNullOrWhiteSpace(approval.Command) || approval.Context?.HostAddress is not { Length: > 0 } address)
            return null;
        var matches = hosts.Where(host => host.Name == approval.Host).Take(2).ToArray();
        return matches.Length == 1 && matches[0].Host == address ? matches[0] : null;
    }
}
