using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;

namespace Agent2SSHNative;

internal enum ApprovalPolicyReadOutcome { Loaded, SameVersion, WriteObserved, Conflict, InstanceChanged }

internal sealed record ApprovalPolicyPlan(ApprovalPolicyRead Baseline, ApprovalPolicyEdit Edit, string Summary)
{
    internal bool ObservedIn(ApprovalPolicyRead current) =>
        Baseline.Target == current.Target && Baseline.Document.Source == current.Document.Source &&
        current.Document.Rules.Length == Edit.Rules.Length &&
        current.Document.Rules.Zip(Edit.Rules).All(pair => pair.First.SameFields(pair.Second));
}

internal sealed class ApprovalPolicyDraft
{
    internal ApprovalPolicyRead? Baseline { get; private set; }
    internal ApprovalPolicyRead? External { get; private set; }
    internal ApprovalPolicyPlan? Unconfirmed { get; private set; }
    internal List<ApprovalPolicyRule> Rules { get; } = [];
    internal bool Dirty => Baseline is { Document.Rules: var original } &&
        (original.Length != Rules.Count || !original.Zip(Rules).All(pair =>
            pair.First.Origin == pair.Second.Origin && pair.First.SameFields(pair.Second)));

    internal void Adopt(ApprovalPolicyRead read)
    {
        Baseline = read;
        External = null;
        Unconfirmed = null;
        Rules.Clear();
        Rules.AddRange(read.Document.Rules);
    }

    internal ApprovalPolicyReadOutcome Observe(ApprovalPolicyRead read, bool hasUnparsedFields = false)
    {
        if (Baseline == null || (!Dirty && Unconfirmed == null && !hasUnparsedFields))
        {
            Adopt(read);
            return ApprovalPolicyReadOutcome.Loaded;
        }
        if (read.Target != Baseline.Target)
        {
            External = read;
            return ApprovalPolicyReadOutcome.InstanceChanged;
        }
        if (SameVersion(Baseline, read))
        {
            External = null;
            Unconfirmed = null;
            return ApprovalPolicyReadOutcome.SameVersion;
        }
        if (Unconfirmed is { } plan && !plan.ObservedIn(plan.Baseline) && plan.ObservedIn(read))
        {
            Adopt(read);
            return ApprovalPolicyReadOutcome.WriteObserved;
        }
        External = read;
        return ApprovalPolicyReadOutcome.Conflict;
    }

    internal ApprovalPolicyPlan? Plan(ApprovalPolicyTarget target)
    {
        if (Baseline is not { } original || original.Target != target || !Dirty || External != null ||
            Unconfirmed != null || ValidationError(Rules, original.Document.Source) != null) return null;
        return new(original, new(original.Document.Revision, Rules.ToArray()), Changes(original.Document.Rules, Rules));
    }

    internal void MarkUnconfirmed(ApprovalPolicyPlan plan) => Unconfirmed = plan;

    internal static bool SameVersion(ApprovalPolicyRead a, ApprovalPolicyRead b) =>
        a.Target == b.Target && a.Document.Source == b.Document.Source && a.Document.Revision == b.Document.Revision;

    internal static string? ValidationError(IReadOnlyList<ApprovalPolicyRule> rules, string source)
    {
        for (int index = 0; index < rules.Count; index++)
        {
            var policy = rules[index].Policy;
            if (string.IsNullOrWhiteSpace(policy.Name)) return $"请填写第 {index + 1} 条策略名称。";
            if (policy.Hosts.Concat(policy.Tags).Any(string.IsNullOrWhiteSpace)) return $"第 {index + 1} 条的主机或标签为空。";
            if (policy.TtlSecs == 0 || (source.EndsWith(".toml", StringComparison.Ordinal) && policy.TtlSecs > long.MaxValue))
                return $"第 {index + 1} 条的审批有效期超出范围。";
        }
        return null;
    }

    internal static bool ParseTtl(string text, string source, out ulong? seconds)
    {
        text = text.Trim();
        seconds = null;
        if (text.Length == 0) return true;
        if (!ulong.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out ulong value) ||
            value == 0 || (source.EndsWith(".toml", StringComparison.Ordinal) && value > long.MaxValue)) return false;
        seconds = value;
        return true;
    }

    internal static string RiskTitle(string? risk) => risk switch
    {
        null => "任意",
        "low" => "低",
        "medium" => "中",
        "high" => "高",
        "blocked" => "极高",
        _ => risk
    };

    internal static string FormatMatch(ApprovalPolicyMatch result) =>
        $"匹配策略：{(result.MatchedIndex is int index ? $"第 {index + 1} 条 · {result.MatchedPolicy}" : "无")}" +
        $"\n风险：{RiskTitle(result.RiskLevel)} · 审批姿态：{result.Mode}" +
        $"\n策略条件：{(result.MatchedIndex == null ? "无匹配" : result.PolicyRequiresApproval ? "要求审批" : "允许通过")}" +
        $"\n预览决定：{(result.Blocked ? "阻止" : result.RequiresApproval ? "需要审批" : "无需审批")}" +
        (result.TtlSecs is ulong seconds ? $" · 策略有效期 {seconds} 秒" : "");

    internal static string Describe(ApprovalPolicyFields policy) =>
        $"{(policy.RequiresApproval ? "要求审批" : "允许通过")} · 主机 {Items(policy.Hosts)} · 标签 {Items(policy.Tags)}" +
        $" · 最低风险 {RiskTitle(policy.MinRisk)} · 命令 {policy.CommandPattern ?? "任意"} · 有效期 " +
        (policy.TtlSecs is ulong seconds ? $"{seconds} 秒" : "默认");

    private static string Items(string[] items) => items.Length == 0 ? "任意" : string.Join(", ", items);

    private static string Changes(ApprovalPolicyRule[] original, List<ApprovalPolicyRule> next)
    {
        var lines = new List<string>();
        var retained = next.Select(rule => rule.Origin).ToHashSet();
        for (int old = 0; old < original.Length; old++)
            if (!retained.Contains(original[old].Origin))
                lines.Add($"删除第 {old + 1} 条「{original[old].Policy.Name}」");
        for (int index = 0; index < next.Count; index++)
        {
            var row = next[index];
            if (row.Origin is not int previous)
            {
                lines.Add($"新增第 {index + 1} 条「{row.Policy.Name}」 · {(row.Enabled ? "启用" : "停用")}\n  {Describe(row.Policy)}");
                continue;
            }
            var before = original[previous];
            if (!before.Policy.SameFields(row.Policy))
                lines.Add($"修改「{before.Policy.Name}」→「{row.Policy.Name}」\n  原：{Describe(before.Policy)}\n  新：{Describe(row.Policy)}");
            if (before.Enabled != row.Enabled) lines.Add($"{(row.Enabled ? "启用" : "停用")}「{row.Policy.Name}」");
            if (previous != index) lines.Add($"移动「{row.Policy.Name}」 · 第 {previous + 1} 条 → 第 {index + 1} 条");
        }
        return string.Join("\n", lines);
    }
}
