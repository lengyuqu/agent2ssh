using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal static class DesktopPrivilege
{
    internal const string Hosts = "hosts.privilege.v1";
    internal const string Prompts = "prompts.privilege.v1";
    internal const string Exec = "exec.privilege.v1";

    // AUTH-01 uses snake_case. These DTOs contain only the redacted desktop view.
    internal static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower, allowIntegerValues: false) }
    };

    internal static bool SupportsReview(Func<string, bool> supports, Func<string, bool> supportsMethod) =>
        supports(Exec) && supports(Prompts) && (supportsMethod("sudo") || supportsMethod("su"));
}

internal enum CredentialStateV1 { NotConfigured, Configured, Unavailable }
internal enum SuPasswordActionV1 { Keep, Clear, Replace }
internal enum DesktopChallengeV1 { AccountPassword, OneTimeCode }
internal enum DesktopSaveTargetV1 { LoginPassword, SuPassword }
internal enum DesktopPromptReceiptV1 { Received, AlreadyHandled, Expired, Stale }

internal sealed record HostPrivilegeStateV1([property: JsonRequired] string Host, [property: JsonRequired] string Revision,
    [property: JsonRequired] CredentialStateV1 SuPassword);
internal sealed record DesktopHostCredentials(HostPrivilegeStateV1 Privilege, CredentialStateV1? LoginPassword = null,
    CredentialStateV1? Passphrase = null);
internal sealed record HostPrivilegeUpdateV1(string ExpectedRevision, SuPasswordActionV1? SuPassword)
{
    [JsonIgnore]
    public SuPasswordActionV1 Action => SuPassword ?? SuPasswordActionV1.Keep;

    internal bool ValidFor(HostPrivilegeStateV1 state, string? replacement) =>
        !string.IsNullOrEmpty(ExpectedRevision) && ExpectedRevision == state.Revision &&
        (Action == SuPasswordActionV1.Replace
            ? !string.IsNullOrEmpty(replacement)
            : replacement == null && (Action == SuPasswordActionV1.Keep || state.SuPassword != CredentialStateV1.NotConfigured));
}

internal sealed record DesktopOperationIdentityV1(string Mode, string? Method, string? TargetAccount);
internal sealed record DesktopOperationPlanV1(string Host, string LoginAccount, DesktopOperationIdentityV1 Identity,
    string Command, string Source, string? Reason, string? ChangeId, string? SideEffect)
{
    internal bool IsSupported => Identity is { Mode: "privileged", Method: "sudo" or "su", TargetAccount: "root" } &&
        !string.IsNullOrWhiteSpace(Host) && !string.IsNullOrWhiteSpace(LoginAccount);
    internal string IdentityLabel => $"{Host} · {LoginAccount} → {Identity.TargetAccount} · {Identity.Method}";
}

internal sealed record DesktopOperationPreviewV1(DesktopOperationPlanV1 Plan, string EffectiveRisk, string Decision,
    bool MayRequireUserInput);
internal sealed record DesktopApprovalViewV1(string DaemonInstanceId, string TaskId, string PlanId,
    string ApprovalId, DesktopOperationPreviewV1 Preview, DateTimeOffset ExpiresAt)
{
    internal bool IsPending(string instance, DateTimeOffset now) => DaemonInstanceId == instance &&
        !string.IsNullOrWhiteSpace(TaskId) && !string.IsNullOrWhiteSpace(PlanId) && !string.IsNullOrWhiteSpace(ApprovalId) &&
        Preview is { Decision: "approval_required", Plan.IsSupported: true } && ExpiresAt > now;
}

internal sealed record DesktopPromptBindingV1(string DaemonInstanceId, string TaskId, string PromptId, string PlanId);
internal sealed record DesktopPrivilegePromptV1(DesktopPromptBindingV1 Binding, DesktopOperationPlanV1 Plan,
    DesktopChallengeV1 Challenge, DateTimeOffset ExpiresAt, DesktopSaveTargetV1? SaveTarget);
internal sealed record DesktopApprovalRewriteV1(string Command);

internal sealed record PrivilegeTaskViewV1(string TaskId, string RequestId, string Status, string? Phase,
    string? Approval, bool Dispatched, string CommandStarted, bool OutcomeUnknown, DateTimeOffset? WaitingUserUntil,
    string? OutputMode, PrivilegeBusinessResultV1? Result, string? ErrorCode);
internal sealed record PrivilegeBusinessResultV1(int ExitCode);

// Read model composed by the desktop adapter. Credential state is optional;
// a missing state cannot tell the client whether saving would replace a value.
internal sealed record DesktopAuthentication(DesktopPrivilegePromptV1 Prompt, PrivilegeTaskViewV1 Task,
    CredentialStateV1? SavedCredential, DesktopSaveTargetV1? SavedChoice = null)
{
    internal bool IsPending(string instance, DateTimeOffset now) =>
        Prompt is { Binding: { } binding, Plan.IsSupported: true } && binding.DaemonInstanceId == instance &&
        !string.IsNullOrWhiteSpace(binding.TaskId) && !string.IsNullOrWhiteSpace(binding.PromptId) &&
        !string.IsNullOrWhiteSpace(binding.PlanId) && Task.TaskId == binding.TaskId &&
        Task is { Status: "running", Phase: "waiting_user", CommandStarted: "no",
            Approval: "user_approved" or "mode_skipped", WaitingUserUntil: { } deadline } &&
        deadline > now && Prompt.ExpiresAt > now;

    internal DesktopSaveTargetV1? AllowedSave => Prompt.Challenge == DesktopChallengeV1.AccountPassword &&
        SavedCredential is CredentialStateV1.Configured or CredentialStateV1.NotConfigured
        ? (Prompt.Plan.Identity.Method, Prompt.SaveTarget) switch
        {
            ("sudo", DesktopSaveTargetV1.LoginPassword) => DesktopSaveTargetV1.LoginPassword,
            ("su", DesktopSaveTargetV1.SuPassword) => DesktopSaveTargetV1.SuPassword,
            _ => null
        }
        : null;

    internal DesktopSaveTargetV1? AllowedSavedChoice => Prompt.Challenge == DesktopChallengeV1.AccountPassword &&
        SavedCredential == CredentialStateV1.Configured
        ? (Prompt.Plan.Identity.Method, SavedChoice) switch
        {
            ("sudo", DesktopSaveTargetV1.LoginPassword) => SavedChoice,
            ("su", DesktopSaveTargetV1.SuPassword) => SavedChoice,
            _ => null
        }
        : null;

    internal string? SaveLabel => AllowedSave is { } target
        ? (SavedCredential == CredentialStateV1.Configured ? "验证成功后替换已保存的" : "验证成功后保存为") +
          (target == DesktopSaveTargetV1.LoginPassword ? "登录账户密码，用于 SSH 密码兜底和 sudo" : "此主机的 su 密码")
        : null;

    internal DateTimeOffset Deadline => Task.WaitingUserUntil is { } deadline && deadline < Prompt.ExpiresAt
        ? deadline : Prompt.ExpiresAt;
}

internal sealed record DesktopPrivilegeSnapshot(string Instance, DesktopApprovalViewV1[] Approvals,
    DesktopAuthentication[] Prompts, PrivilegeTaskViewV1[] Tasks)
{
    // The prompt takes the review card's place for the same task only.
    internal DesktopApprovalViewV1[] PendingApprovals(DateTimeOffset now) => Approvals
        .Where(item => item.IsPending(Instance, now) && !Prompts.Any(prompt => prompt.Task.TaskId == item.TaskId) &&
            !Tasks.Any(task => task.TaskId == item.TaskId && task.Status != "waiting_approval"))
        .GroupBy(item => item.TaskId).Where(group => group.Count() == 1).Select(group => group.Single()).ToArray();

    internal DesktopAuthentication[] PendingPrompts(DateTimeOffset now) => Prompts
        .Where(item => item.IsPending(Instance, now) && !Tasks.Any(task => task.TaskId == item.Task.TaskId && task != item.Task))
        .GroupBy(item => item.Task.TaskId).Where(group => group.Count() == 1).Select(group => group.Single()).ToArray();

    internal bool MatchesRoute(string instance, string task) => Instance == instance &&
        (Tasks.Any(item => item.TaskId == task) || Approvals.Any(item => item.TaskId == task && item.DaemonInstanceId == instance) ||
         Prompts.Any(item => item.Prompt.Binding is { } binding && binding.TaskId == task && binding.DaemonInstanceId == instance));

    internal bool Contains(DesktopAuthentication displayed, DateTimeOffset now) => PendingPrompts(now).Contains(displayed);
    internal bool Contains(DesktopApprovalViewV1 displayed, DateTimeOffset now) => PendingApprovals(now).Contains(displayed);
}

internal sealed class DesktopPrivilegeAttempts
{
    private readonly HashSet<DesktopPromptBindingV1> answered = [];
    private readonly HashSet<DesktopPromptBindingV1> cancelled = [];
    private readonly HashSet<(string Instance, string Task, string Plan, string Approval)> decided = [];

    private static (string, string, string, string) DecisionBinding(DesktopApprovalViewV1 approval) =>
        (approval.DaemonInstanceId, approval.TaskId, approval.PlanId, approval.ApprovalId);

    internal bool CanAnswer(DesktopPromptBindingV1 binding) => !answered.Contains(binding) && !cancelled.Contains(binding);
    internal bool BeginAnswer(DesktopPromptBindingV1 binding) => CanAnswer(binding) && answered.Add(binding);
    internal bool CanCancel(DesktopPromptBindingV1 binding) => !cancelled.Contains(binding);
    internal bool BeginCancel(DesktopPromptBindingV1 binding) => cancelled.Add(binding);
    internal bool CanDecide(DesktopApprovalViewV1 approval) => !decided.Contains(DecisionBinding(approval));
    internal bool BeginDecision(DesktopApprovalViewV1 approval) => decided.Add(DecisionBinding(approval));
}

// Host management and a trusted task receiver have independent capabilities.
internal interface IDesktopHostPrivilegeAdapter
{
    string Instance { get; }
    Task<DesktopHostCredentials> ReadHost(string host, CancellationToken ct);
    // One revision-checked transaction, including ordinary fields. A null revision is
    // used for a new host; the adapter creates it atomically with its credentials.
    Task<HostEntry> SaveHost(HostEntry? original, HostEntry profile, string? password, string? passphrase,
        string? expectedRevision, SuPasswordActionV1 action, string? replacement, CancellationToken ct);
}

internal interface IDesktopPrivilegeAdapter : IDesktopHostPrivilegeAdapter
{
    Task<DesktopPrivilegeSnapshot> ReadReview(CancellationToken ct);
    Task Decide(DesktopApprovalViewV1 approval, bool approve, DesktopApprovalRewriteV1? rewrite, CancellationToken ct);
    Task<DesktopPromptReceiptV1> Answer(DesktopPromptBindingV1 binding, string answer,
        DesktopSaveTargetV1? save, CancellationToken ct);
    Task Cancel(DesktopPromptBindingV1 binding, CancellationToken ct);
}

// Available only when the local management adapter can submit the bound
// action without receiving or sending a password as part of the request.
internal interface ISavedDesktopPrivilegeAdapter : IDesktopPrivilegeAdapter
{
    Task<DesktopPromptReceiptV1> UseSavedPassword(DesktopPromptBindingV1 binding, CancellationToken ct);
}

internal sealed class DesktopPrivilegeSession(IDesktopPrivilegeAdapter adapter, Func<CancellationToken, Task> verify,
    Func<DateTimeOffset>? clock = null, DesktopPrivilegeAttempts? attempts = null)
{
    internal string Instance { get; } = adapter.Instance;
    internal DesktopPrivilegeAttempts Attempts { get; } = attempts ?? new();
    internal bool SupportsSavedPassword => adapter is ISavedDesktopPrivilegeAdapter;
    private DateTimeOffset Now => clock?.Invoke() ?? DateTimeOffset.UtcNow;

    internal async Task<DesktopPrivilegeSnapshot> Read(CancellationToken ct)
    {
        await verify(ct);
        var snapshot = await adapter.ReadReview(ct);
        ct.ThrowIfCancellationRequested();
        if (snapshot.Instance != Instance) throw new DaemonInstanceChangedException();
        return snapshot;
    }

    internal async Task<DesktopPromptReceiptV1> Answer(DesktopAuthentication displayed, string answer,
        DesktopSaveTargetV1? save, CancellationToken ct)
    {
        var binding = displayed.Prompt.Binding;
        if (answer.Length == 0 || (save != null && displayed.AllowedSave != save))
            throw new ArgumentException("请输入应答并核对保存位置。");
        if (!Attempts.CanAnswer(binding)) return DesktopPromptReceiptV1.AlreadyHandled;
        var fresh = await Read(ct);
        if (displayed.Deadline <= Now) return DesktopPromptReceiptV1.Expired;
        if (!fresh.Contains(displayed, Now)) return DesktopPromptReceiptV1.Stale;
        if (!Attempts.BeginAnswer(binding)) return DesktopPromptReceiptV1.AlreadyHandled;
        return await adapter.Answer(binding, answer, save, ct);
    }

    internal async Task<DesktopPromptReceiptV1> UseSavedPassword(DesktopAuthentication displayed, CancellationToken ct)
    {
        var binding = displayed.Prompt.Binding;
        if (adapter is not ISavedDesktopPrivilegeAdapter saved || displayed.AllowedSavedChoice is null)
            return DesktopPromptReceiptV1.Stale;
        if (!Attempts.CanAnswer(binding)) return DesktopPromptReceiptV1.AlreadyHandled;
        var fresh = await Read(ct);
        if (displayed.Deadline <= Now) return DesktopPromptReceiptV1.Expired;
        if (!fresh.Contains(displayed, Now)) return DesktopPromptReceiptV1.Stale;
        if (!Attempts.BeginAnswer(binding)) return DesktopPromptReceiptV1.AlreadyHandled;
        return await saved.UseSavedPassword(binding, ct);
    }

    internal async Task<bool> Cancel(DesktopAuthentication displayed, CancellationToken ct)
    {
        var fresh = await Read(ct);
        if (!fresh.Contains(displayed, Now) || !Attempts.BeginCancel(displayed.Prompt.Binding)) return false;
        await adapter.Cancel(displayed.Prompt.Binding, ct);
        return true;
    }

    internal async Task<bool> Decide(DesktopApprovalViewV1 displayed, bool approve, DesktopApprovalRewriteV1? rewrite,
        CancellationToken ct)
    {
        if (rewrite != null && (!approve || string.IsNullOrWhiteSpace(rewrite.Command)))
            throw new ArgumentException("请输入需要重新复核的业务命令。");
        var fresh = await Read(ct);
        if (!fresh.Contains(displayed, Now) || !Attempts.BeginDecision(displayed)) return false;
        await adapter.Decide(displayed, approve, rewrite, ct);
        return true;
    }
}
