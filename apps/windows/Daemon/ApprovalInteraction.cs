using System;
using System.Linq;

namespace Agent2SSHNative;

internal static class ApprovalInteraction
{
    internal static string Command(Approval request, string? draft) =>
        string.IsNullOrWhiteSpace(draft) ? request.Command : draft;

    internal static bool Matches(ReviewSnapshot snapshot, Approval request, Guid? instance, DateTimeOffset now) =>
        snapshot.ApprovalInstance == instance && ApprovalRewritePlan.IsPending(request, now) &&
        ApprovalRewritePlan.HasExactRow(snapshot, request);

    internal static Approval? NextPrompt(ReviewSnapshot snapshot, System.Collections.Generic.ISet<Guid> presented,
        DateTimeOffset now) => snapshot.ApprovalInstance is not Guid instance || instance == Guid.Empty ? null :
        snapshot.Approvals.Where(item => item.RiskLevel is "high" or "blocked" && !presented.Contains(item.Id)
            && Matches(snapshot, item, instance, now)).OrderBy(item => item.RequestedAt).FirstOrDefault();

    internal static Guid? Adjacent(Guid? selected, Guid[] visible, int direction)
    {
        if (visible.Length == 0) return null;
        int index = selected is Guid id ? Array.IndexOf(visible, id) : -1;
        return visible[index < 0 ? 0 : Math.Clamp(index + direction, 0, visible.Length - 1)];
    }
}
