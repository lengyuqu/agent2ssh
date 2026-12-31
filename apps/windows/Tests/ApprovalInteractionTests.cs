using Agent2SSHNative;

internal static class ApprovalInteractionTests
{
    internal static void Verify()
    {
        var now = DateTimeOffset.Parse("2026-12-27T12:00:00Z");
        var instance = Guid.NewGuid();
        var row = new Approval(Guid.NewGuid(), "host", "printf 'original\n'", "low", now, 60, "pending",
            new("127.0.0.1", "stdio", null, null, null, false));
        const string draft = "  printf 'edited\n'\r\n";
        Check(ApprovalInteraction.Command(row, draft) == draft, "editable text keeps spaces and line endings");
        Check(ApprovalInteraction.Command(row, " \r\n\t") == row.Command &&
            ApprovalInteraction.Command(row, null) == row.Command, "blank editor and card use the original");

        var snapshot = new ReviewSnapshot([row], new("running", null, null, null), instance);
        Check(ApprovalInteraction.Matches(snapshot, row, instance, now), "review supports a non-rewritable row");
        Check(ApprovalPrefillTarget.Resolve(row, [new("host", "127.0.0.1")]) != null,
            "a non-rewritable row can still identify a single SSH host");
        Check(ApprovalPrefillTarget.Resolve(row with { Host = "local:cmd" }, [new("local:cmd", "127.0.0.1")]) == null,
            "a local request cannot prefill the SSH workbench");
        foreach (var changed in new[] { row with { Id = Guid.NewGuid() }, row with { Command = draft },
            row with { Host = "other" }, row with { TtlSecs = 59 }, row with { Status = "approved" } })
            Check(!ApprovalInteraction.Matches(snapshot with { Approvals = [changed] }, row, instance, now),
                "confirmed row cannot change");
        Check(!ApprovalInteraction.Matches(snapshot, row, Guid.NewGuid(), now) &&
            !ApprovalInteraction.Matches(snapshot, row, instance, row.ExpiresAt) &&
            !ApprovalInteraction.Matches(snapshot with { Approvals = [row, row] }, row, instance, now),
            "changed instance, expired and duplicate request IDs invalidate approval");

        var critical = row with { Id = Guid.NewGuid(), RiskLevel = "blocked", Command = "reboot" };
        var high = row with { Id = Guid.NewGuid(), RiskLevel = "high", RequestedAt = now.AddSeconds(1) };
        var prompts = snapshot with { Approvals = [row, high, critical, critical with { Id = Guid.NewGuid(), Status = "rejected" }] };
        HashSet<Guid> shown = [];
        Check(ApprovalInteraction.NextPrompt(prompts, shown, now) == critical, "oldest live risky command opens first");
        shown.Add(critical.Id);
        Check(ApprovalInteraction.NextPrompt(prompts, shown, now) == high, "a refresh cannot reopen or replace a prompt");
        Check(ApprovalInteraction.NextPrompt(prompts, shown, now.AddMinutes(5)) == null &&
            ApprovalInteraction.NextPrompt(prompts with { ApprovalInstance = null }, shown, now) == null,
            "expired and unbound requests do not prompt");

        Guid first = row.Id, second = Guid.NewGuid(), third = Guid.NewGuid();
        Guid[] visible = [first, second, third];
        Check(ApprovalInteraction.Adjacent(null, visible, 1) == first &&
            ApprovalInteraction.Adjacent(first, visible, -1) == first &&
            ApprovalInteraction.Adjacent(first, visible, 1) == second &&
            ApprovalInteraction.Adjacent(second, visible, 1) == third &&
            ApprovalInteraction.Adjacent(third, visible, 1) == third &&
            ApprovalInteraction.Adjacent(third, visible, -1) == second,
            "review navigation follows the visible rows and stops at the boundaries");
        Check(ApprovalInteraction.Adjacent(first, [second], -1) == second &&
            ApprovalInteraction.Adjacent(first, [], 1) == null, "filtered and empty lists cannot retain a hidden selection");
        Console.WriteLine("PASS B11 approval interaction bindings");
    }

    private static void Check(bool condition, string description)
    {
        if (!condition) throw new InvalidOperationException(description);
    }
}
