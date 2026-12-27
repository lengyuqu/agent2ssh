using System.Text.Json;
using Agent2SSHNative;

internal static class ApprovalRewriteTests
{
    internal static void Verify()
    {
        var now = DateTimeOffset.Parse("2026-12-27T12:00:00Z");
        var instance = Guid.NewGuid();
        var item = new Approval(Guid.NewGuid(), "target", "echo unchanged\necho original", "low", now, 120, "pending",
            new("127.0.0.1", "mcp", null, null, null, true));
        var gate = new GateStatus("running", null, null, null);
        var snapshot = new ReviewSnapshot([item], gate, instance);
        var plan = new ApprovalRewritePlan(item, instance);
        Check(plan.Matches(snapshot, now), "explicit pending request can be rewritten");
        Check(plan.Replacement("   ") == null && plan.Replacement(" " + item.Command.Replace("\n", "\r\n") + " ") == null,
            "whitespace and line endings alone do not approve the original");
        Check(plan.Replacement("  echo replacement\r\ntrue  ") == "echo replacement\ntrue", "submit the displayed replacement");
        Check(plan.Difference("echo unchanged\necho replacement") == "− echo original\n+ echo replacement",
            "difference retains removed and added lines");
        foreach (var changed in new[] { item with { Id = Guid.NewGuid() }, item with { Host = "other" },
            item with { Command = "echo other" }, item with { Status = "rejected" }, item with { Context = item.Context! with { Rewritable = false } } })
            Check(!plan.Matches(snapshot with { Approvals = [changed] }, now), "changed approval invalidates confirmation");
        Check(!plan.Matches(snapshot with { ApprovalInstance = Guid.NewGuid() }, now) &&
            !plan.Matches(snapshot with { ApprovalInstance = null }, now), "check live daemon instance");
        Check(!plan.Matches(snapshot with { Approvals = [item, item] }, now), "ambiguous approval ID");
        Check(!plan.Matches(snapshot, now.AddSeconds(120)), "effective TTL boundary");
        var legacy = JsonSerializer.Deserialize<Approval>($$"""
            { "id":"{{item.Id}}", "host":"target", "command":"echo original", "requested_at":"2026-12-27T12:00:00Z",
              "ttl_secs":120, "status":"pending", "context":{"host_address":"127.0.0.1"} }
            """, DaemonClient.ReviewJson)!;
        Check(legacy.Context?.Rewritable == null && legacy.RewrittenCommand == null &&
            !new ApprovalRewritePlan(legacy, instance).Matches(snapshot with { Approvals = [legacy] }, now),
            "legacy card has no rewrite affordance");

        const string replacement = "echo replacement";
        var approved = item with { Status = "approved", RewrittenCommand = replacement };
        Check(plan.Confirmed(snapshot with { Approvals = [approved] }, replacement), "exact read-only receipt");
        Check(!plan.Confirmed(snapshot, replacement) &&
            !plan.Confirmed(snapshot with { Approvals = [approved with { RewrittenCommand = null }] }, replacement) &&
            !plan.Confirmed(snapshot with { Approvals = [approved, approved] }, replacement) &&
            !plan.Confirmed(snapshot with { Approvals = [approved], ApprovalInstance = Guid.NewGuid() }, replacement),
            "pending, ordinary, duplicate and cross-instance rows cannot confirm rewrite");
        HostEntry host = new("target", "127.0.0.1");
        Check(ApprovalPrefillTarget.Resolve(item, [host]) == host, "exact configured SSH target and recorded address");
        Check(ApprovalPrefillTarget.Resolve(item, [host, host]) == null &&
            ApprovalPrefillTarget.Resolve(item, [host with { Host = "127.0.0.2" }]) == null &&
            ApprovalPrefillTarget.Resolve(item with { Host = "local:cmd" }, [host with { Name = "local:cmd" }]) == null &&
            ApprovalPrefillTarget.Resolve(item with { Context = null }, [host]) == null,
            "ambiguous, changed, local and unidentified targets cannot prefill");
        Console.WriteLine("PASS B10 approval rewrite and execution prefill bindings");
    }

    private static void Check(bool condition, string description)
    {
        if (!condition) throw new InvalidOperationException(description);
    }
}
