using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// One playbook as the daemon stores it. `steps` is the simple form (one command per line) and
/// `advanced_steps` the parameterised form; a playbook uses one or the other, never both.
/// </summary>
internal sealed record Playbook(
    string Name,
    string Description,
    string[] Steps,
    string[] Tags,
    [property: JsonPropertyName("risk_override")] string? RiskOverride,
    [property: JsonPropertyName("advanced_steps")] PlaybookStep[]? AdvancedSteps)
{
    internal int StepCount => AdvancedSteps?.Length ?? Steps.Length;

    public override string ToString() => Name;
}

internal sealed record PlaybookStep(string Command, string? Description, PlaybookParam[] Params);

internal sealed record PlaybookParam(string Name, string? Description, string? Default, bool Required);

/// <summary>One step's outcome from a run.</summary>
internal sealed record PlaybookStepResult(
    string Command, bool Success, int? ExitCode, string? Stdout, string? Stderr, ulong DurationMs)
{
    internal string Detail => $"{(Success ? "成功" : "失败")} · 退出码 {ExitCode?.ToString() ?? "—"} · {DurationMs} ms";
}

internal sealed record PlaybookRunResult(
    string Playbook, string Host, PlaybookStepResult[] StepsCompleted, bool Success, ulong TotalDurationMs)
{
    internal int Succeeded => StepsCompleted.Count(item => item.Success);
    internal int Failed => StepsCompleted.Count(item => !item.Success);
}

/// <summary>
/// A dry run: the playbook's steps with their templates resolved, and nothing executed. The
/// daemon does not classify risk here — it only shows what each step would become — so this model
/// carries exactly the fields the route returns and no invented ones.
/// </summary>
internal sealed record PlaybookDryRun(string Playbook, DryRunStep[] Steps);

internal sealed record DryRunStep(
    int Step,
    [property: JsonPropertyName("command_template")] string CommandTemplate,
    [property: JsonPropertyName("command_resolved")] string CommandResolved,
    [property: JsonPropertyName("params_used")] string[] ParamsUsed);

/// <summary>
/// PW14 / F37, F38. Reading and running already exist in the daemon; saving and deleting are the
/// PW14 contract. `playbooks.write` gates only the writing half, so a daemon without it still
/// lists and runs.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<Playbook[]> Playbooks(CancellationToken ct) => ReadReview<Playbook[]>("playbooks", ct);

    /// <summary>Saves (creates or overwrites) one playbook. A validation failure is a 400.</summary>
    internal Task<Playbook> SavePlaybook(Playbook playbook, CancellationToken ct) =>
        Manage<Playbook>(HttpMethod.Post, "playbooks", playbook, ct);

    /// <summary>Deletes by name. A name that is not there answers `deleted: false`, not a 404.</summary>
    internal async Task<bool> DeletePlaybook(string name, CancellationToken ct)
    {
        var answer = await Manage<JsonElement>(HttpMethod.Delete,
            $"playbooks/{Uri.EscapeDataString(name)}", null, ct).ConfigureAwait(false);
        return answer.ValueKind == JsonValueKind.Object
            && answer.TryGetProperty("deleted", out var deleted)
            && deleted.ValueKind == JsonValueKind.True;
    }

    /// <summary>Runs a playbook against one host. Approval and audit stay with the daemon.</summary>
    internal Task<PlaybookRunResult> RunPlaybook(string name, string host, bool force, CancellationToken ct) =>
        Manage<PlaybookRunResult>(HttpMethod.Post, "playbooks/run",
            new { playbook = name, host, force }, ct);

    internal Task<PlaybookDryRun> DryRunPlaybook(string name, CancellationToken ct) =>
        Manage<PlaybookDryRun>(HttpMethod.Post, $"playbooks/{Uri.EscapeDataString(name)}/dry-run",
            new { }, ct, readOnly: true);
}
