using System;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record ApprovalPolicyFields(
    [property: JsonRequired] string Name, [property: JsonRequired] string[] Hosts,
    [property: JsonRequired] string[] Tags, string? MinRisk, string? CommandPattern,
    [property: JsonRequired] bool RequiresApproval, ulong? TtlSecs)
{
    internal bool SameFields(ApprovalPolicyFields other) =>
        this with { Hosts = other.Hosts, Tags = other.Tags } == other &&
        Hosts.SequenceEqual(other.Hosts) && Tags.SequenceEqual(other.Tags);
}

// Origin is the server's index in the base revision. Carry it through editing,
// reordering and disabling so the daemon preserves fields absent from its projection.
internal sealed record ApprovalPolicyRule(int? Origin, [property: JsonRequired] bool Enabled,
    [property: JsonRequired] ApprovalPolicyFields Policy)
{
    internal bool SameFields(ApprovalPolicyRule other) => Enabled == other.Enabled && Policy.SameFields(other.Policy);
}

internal sealed record ApprovalPolicyDocument(
    [property: JsonRequired] string Source, [property: JsonRequired] string Revision,
    [property: JsonRequired] ApprovalPolicyRule[] Rules)
{
    internal void CheckProjection()
    {
        if (string.IsNullOrWhiteSpace(Source) || string.IsNullOrWhiteSpace(Revision) || Rules == null ||
            Rules.Where((row, index) => row == null || row.Origin != index || row.Policy == null ||
                row.Policy.Name == null || row.Policy.Hosts == null || row.Policy.Tags == null).Any())
            throw new InvalidDataException("审批策略文档缺少有效的来源、版本或规则编号。");
    }
}

internal sealed record ApprovalPolicyTarget(string Connection, Guid Instance);
internal sealed record ApprovalPolicyRead(ApprovalPolicyTarget Target, ApprovalPolicyDocument Document);
internal sealed record ApprovalPolicyEdit(string Revision, ApprovalPolicyRule[] Rules);
internal sealed record ApprovalPolicyCheck(string Host, string Command, ApprovalPolicyRule[] Rules);
internal sealed record ApprovalPolicyMatch(int? MatchedIndex, string? MatchedPolicy,
    [property: JsonRequired] bool PolicyRequiresApproval, [property: JsonRequired] bool RequiresApproval,
    [property: JsonRequired] string RiskLevel, [property: JsonRequired] bool Blocked,
    [property: JsonRequired] string[] Tags, [property: JsonRequired] string Mode, ulong? TtlSecs);

internal sealed class ApprovalPolicyUnsupportedException() :
    IOException("当前服务缺少审批策略编辑能力或实例标识。");

internal sealed partial class DaemonClient
{
    private const string ApprovalPolicyEditor = "approval/policies/editor";

    private async Task<ApprovalPolicyTarget> ApprovalPolicyIdentity(ApprovalPolicyTarget? expected, CancellationToken ct)
    {
        var health = await VerifyHealth(ct).ConfigureAwait(false);
        if (!health.TryGetProperty("capabilities", out var capabilities) || capabilities.ValueKind != JsonValueKind.Array ||
            !capabilities.EnumerateArray().Any(item => item.ValueKind == JsonValueKind.String &&
                item.GetString() == "approval.policy_editor") ||
            !health.TryGetProperty("instance_id", out var value) || value.ValueKind != JsonValueKind.String ||
            !value.TryGetGuid(out var instance) || instance == Guid.Empty)
            throw new ApprovalPolicyUnsupportedException();
        var target = new ApprovalPolicyTarget(IdentityKey, instance);
        if (expected != null && target != expected) throw new DaemonInstanceChangedException();
        return target;
    }

    internal async Task<ApprovalPolicyRead> ReadApprovalPolicies(CancellationToken ct,
        ApprovalPolicyTarget? expected = null)
    {
        var target = await ApprovalPolicyIdentity(expected, ct).ConfigureAwait(false);
        var document = await ReadReview<ApprovalPolicyDocument>(ApprovalPolicyEditor, ct).ConfigureAwait(false);
        await ApprovalPolicyIdentity(target, ct).ConfigureAwait(false);
        document.CheckProjection();
        return new(target, document);
    }

    internal async Task<HostEntry[]> ReadApprovalPolicyHosts(ApprovalPolicyTarget target, CancellationToken ct)
    {
        await ApprovalPolicyIdentity(target, ct).ConfigureAwait(false);
        var profiles = await Hosts(ct).ConfigureAwait(false);
        await ApprovalPolicyIdentity(target, ct).ConfigureAwait(false);
        return profiles.GroupBy(item => item.Name, StringComparer.Ordinal).Where(group => group.Count() == 1)
            .Select(group => group.Single()).OrderBy(item => item.Name, StringComparer.CurrentCulture).ToArray();
    }

    internal Task<ApprovalPolicyDocument> WriteApprovalPolicies(ApprovalPolicyTarget target, ApprovalPolicyEdit edit,
        CancellationToken ct) => Manage<ApprovalPolicyDocument>(HttpMethod.Put, ApprovalPolicyEditor, edit, ct,
            approvalInstance: target.Instance);

    internal async Task<ApprovalPolicyMatch> PreviewApprovalPolicies(ApprovalPolicyTarget target,
        ApprovalPolicyCheck check, CancellationToken ct)
    {
        var profiles = await ReadApprovalPolicyHosts(target, ct).ConfigureAwait(false);
        if (!profiles.Any(profile => profile.Name == check.Host))
            throw new InvalidOperationException("主机已从目录移除。请刷新并重新选择。");
        var result = await Manage<ApprovalPolicyMatch>(HttpMethod.Post, "approval/policies/preview", check, ct,
            readOnly: true, approvalInstance: target.Instance).ConfigureAwait(false);
        await ApprovalPolicyIdentity(target, ct).ConfigureAwait(false);
        return result;
    }
}
