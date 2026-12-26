using System.Text.Json;
using Agent2SSHNative;

internal static class ApprovalPolicyTests
{
    internal static void Verify()
    {
        var target = new ApprovalPolicyTarget("fixture", Guid.NewGuid());
        var replacement = target with { Instance = Guid.NewGuid() };
        var primary = new ApprovalPolicyRule(0, true, new("primary", ["test-host"], ["lab"], "high", "*probe*", true, 40));
        var secondary = new ApprovalPolicyRule(1, true, new("secondary", [], [], null, null, false, null));
        var baseRead = Read(target, "original", primary, secondary);
        baseRead.Document.CheckProjection();
        var draft = new ApprovalPolicyDraft();
        Check(draft.Observe(baseRead) == ApprovalPolicyReadOutcome.Loaded && !draft.Dirty, "load starts clean");
        draft.Rules[0] = primary with { Policy = primary.Policy with { Hosts = ["test-host"], Tags = ["lab"] } };
        Check(!draft.Dirty, "identical arrays are semantically equal");

        var renamed = primary with { Enabled = false, Policy = primary.Policy with { Name = "renamed" } };
        draft.Rules.Clear();
        draft.Rules.AddRange([secondary, renamed, new(null, true, primary.Policy with { Name = "new" })]);
        var plan = draft.Plan(target) ?? throw new Exception("missing plan");
        Check(plan.Edit.Revision == "original" && plan.Edit.Rules[0].Origin == 1 && plan.Edit.Rules[1].Origin == 0 &&
            plan.Edit.Rules[2].Origin == null, "rename and order keep original indices");
        Check(plan.Summary.Contains("新增") && plan.Summary.Contains("停用") && plan.Summary.Contains("移动"),
            "review summarizes additions, state and order");
        Check(draft.Plan(replacement) == null, "cannot apply a reviewed plan to a replacement");

        using var request = JsonDocument.Parse(JsonSerializer.Serialize(plan.Edit, DaemonClient.ReviewJson));
        var wire = request.RootElement;
        Check(wire.GetProperty("revision").GetString() == "original" &&
            wire.GetProperty("rules")[1].GetProperty("origin").GetInt32() == 0 &&
            wire.GetProperty("rules")[1].GetProperty("policy").GetProperty("ttl_secs").GetUInt64() == 40 &&
            wire.GetProperty("rules")[1].GetProperty("policy").GetProperty("command_pattern").GetString() == "*probe*",
            "write uses revision and public fields with daemon spelling");

        var result = Read(target, "write", plan.Edit.Rules.Select((row, i) => row with { Origin = i }).ToArray());
        Check(plan.ObservedIn(result) && !plan.ObservedIn(result with { Target = replacement }),
            "read-back ignores reindexed rows and stays on the original instance");
        draft.MarkUnconfirmed(plan);
        Check(draft.Plan(target) == null, "uncertain response blocks another PUT");
        Check(draft.Observe(result with { Target = replacement }) == ApprovalPolicyReadOutcome.InstanceChanged &&
            draft.Dirty && draft.Unconfirmed == plan, "replacement cannot resolve a lost reply");
        Check(draft.Observe(Read(target, "external", primary, secondary)) == ApprovalPolicyReadOutcome.Conflict &&
            draft.Dirty && draft.Plan(target) == null, "outside edit preserves draft and blocks writes");
        Check(draft.Observe(result) == ApprovalPolicyReadOutcome.WriteObserved && !draft.Dirty &&
            draft.Unconfirmed == null, "same-instance observation does read-only recovery");

        draft.Rules.RemoveAt(1);
        var deletion = draft.Plan(target) ?? throw new Exception("missing deletion plan");
        Check(deletion.Summary.Contains("删除") && deletion.Summary.Contains("renamed"), "summary names deleted rule");
        draft.MarkUnconfirmed(deletion);
        Check(draft.Observe(result) == ApprovalPolicyReadOutcome.SameVersion && draft.Plan(target) != null,
            "original revision permits a newly confirmed operation");

        // Two equal visible rows can carry different server-owned unknown fields. An unrelated
        // revision bump cannot prove that a lost reorder write changed those unknown fields.
        var duplicate = primary with { Origin = 1 };
        var duplicates = Read(target, "duplicates", primary, duplicate);
        draft.Adopt(duplicates);
        (draft.Rules[0], draft.Rules[1]) = (draft.Rules[1], draft.Rules[0]);
        var reorder = draft.Plan(target) ?? throw new Exception("missing duplicate reorder plan");
        draft.MarkUnconfirmed(reorder);
        Check(draft.Observe(Read(target, "another-version", primary, duplicate)) == ApprovalPolicyReadOutcome.Conflict,
            "visibly identical reorder cannot resolve lost response from changed revision alone");

        draft.Adopt(baseRead);
        Check(draft.Observe(Read(target, "external", primary), hasUnparsedFields: true) == ApprovalPolicyReadOutcome.Conflict,
            "reload keeps invalid local text available until explicit discard");
        Check(!ApprovalPolicyDraft.ParseTtl("0", "policy.toml", out _) &&
            !ApprovalPolicyDraft.ParseTtl("-1", "policy.toml", out _) &&
            !ApprovalPolicyDraft.ParseTtl("9223372036854775808", "policy.toml", out _) &&
            ApprovalPolicyDraft.ParseTtl("18446744073709551615", "policy.json", out var ttl) && ttl == ulong.MaxValue &&
            ApprovalPolicyDraft.ParseTtl(" ", "policy.toml", out ttl) && ttl == null,
            "TTL uses the source format limits and supports clearing");
        Check(ApprovalPolicyDraft.ValidationError([primary with { Policy = primary.Policy with { Name = " " } }], "x.toml") != null,
            "empty names block saving and previewing");
        var match = new ApprovalPolicyMatch(2, "later", true, false, "blocked", true, ["lab"], "full", 40);
        var text = ApprovalPolicyDraft.FormatMatch(match);
        Check(text.Contains("第 3 条 · later") && text.Contains("策略条件：要求审批") && text.Contains("预览决定：阻止"),
            "preview shows original position, policy requirement and blocked decision separately");
        Console.WriteLine("PASS approval policies (revision and instance, order, recovery, preview result, TTL)");
    }

    private static ApprovalPolicyRead Read(ApprovalPolicyTarget target, string revision, params ApprovalPolicyRule[] rules) =>
        new(target, new("approval_policies.toml", revision, rules));

    private static void Check(bool condition, string label)
    {
        if (!condition) throw new Exception("Approval policies: " + label);
    }
}
