using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// One playbook as the editor sends it. `steps` is the simple form (one command per line) and
/// `advanced_steps` the parameterised form. Reading uses <see cref="PlaybookDocument"/>, which
/// keeps the daemon's raw JSON so `expected_playbook` is byte-faithful for the fields the daemon
/// compares.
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

/// <summary>One step's outcome from a run: `{step, command, result, error}` as the daemon returns it.</summary>
internal sealed record PlaybookStepResult(int Step, string Command, ExecResult? Result, string? Error)
{
    internal bool Success => Error == null && Result is { Ok: true };
    internal string Detail => Error != null
        ? $"失败：{Error}"
        : Result == null ? "未返回结果"
        : $"{Result.Outcome} · {Result.DurationMs} ms" +
          (string.IsNullOrEmpty(Result.Stdout) ? "" : $" · 输出 {Result.Stdout.Length} 字符") +
          (string.IsNullOrEmpty(Result.Stderr) ? "" : " · 错误输出 " + Result.Stderr.Length + " 字符");
}

internal sealed record PlaybookRunResult(
    string Playbook, string Host, PlaybookStepResult[] StepsCompleted, bool Success, ulong TotalDurationMs)
{
    internal int Succeeded => StepsCompleted.Count(item => item.Success);
    internal int Failed => StepsCompleted.Count(item => !item.Success);
}

/// <summary>
/// A dry run: the playbook's steps with their templates resolved, and nothing executed.
/// </summary>
internal sealed record PlaybookDryRun(string Playbook, DryRunStep[] Steps);

internal sealed record DryRunStep(
    int Step,
    [property: JsonPropertyName("command_template")] string CommandTemplate,
    [property: JsonPropertyName("command_resolved")] string CommandResolved,
    [property: JsonPropertyName("params_used")] string[] ParamsUsed);

/// <summary>
/// PW14 / F37, F38. Reading and running exist in the daemon; saving and deleting are gated by
/// `playbooks.write`. Preview and run accept the same complete `expected_playbook` definition
/// (advertised by `playbooks.dry_run_expected` and `playbooks.run_expected`), so the daemon
/// refuses with 409 instead of executing a version the user did not preview.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<Playbook[]> Playbooks(CancellationToken ct) => ReadReview<Playbook[]>("playbooks", ct);

    /// <summary>The daemon's stored definitions as raw JSON — used as `expected_playbook`.</summary>
    internal async Task<PlaybookDocument[]> PlaybookDocuments(CancellationToken ct)
    {
        var raw = await ReadReview<JsonElement>("playbooks", ct).ConfigureAwait(false);
        return PlaybookDocument.ParseArray(raw);
    }

    internal Task<Playbook> SavePlaybook(Playbook playbook, CancellationToken ct) =>
        Manage<Playbook>(HttpMethod.Post, "playbooks", playbook, ct);

    internal async Task<bool> DeletePlaybook(string name, CancellationToken ct)
    {
        var answer = await Manage<JsonElement>(HttpMethod.Delete,
            $"playbooks/{Uri.EscapeDataString(name)}", null, ct).ConfigureAwait(false);
        return answer.ValueKind == JsonValueKind.Object
            && answer.TryGetProperty("deleted", out var deleted)
            && deleted.ValueKind == JsonValueKind.True;
    }

    internal Task<PlaybookRunResult> RunPlaybook(string name, string host, bool force,
        IReadOnlyDictionary<string, string>? parameters, JsonElement? expected, CancellationToken ct)
    {
        var body = new JsonObject
        {
            ["playbook"] = name,
            ["host"] = host,
            ["force"] = force
        };
        if (parameters != null)
        {
            var map = new JsonObject();
            foreach (var pair in parameters) map[pair.Key] = pair.Value;
            body["params"] = map;
        }
        if (expected is { } definition) body["expected_playbook"] = JsonNode.Parse(definition.GetRawText());
        return Manage<PlaybookRunResult>(HttpMethod.Post, "playbooks/run", body, ct);
    }

    internal Task<PlaybookDryRun> DryRunPlaybook(string name, IReadOnlyDictionary<string, string>? parameters,
        JsonElement? expected, CancellationToken ct)
    {
        var body = new JsonObject();
        if (parameters != null)
        {
            var map = new JsonObject();
            foreach (var pair in parameters) map[pair.Key] = pair.Value;
            body["params"] = map;
        }
        if (expected is { } definition) body["expected_playbook"] = JsonNode.Parse(definition.GetRawText());
        return Manage<PlaybookDryRun>(HttpMethod.Post, $"playbooks/{Uri.EscapeDataString(name)}/dry-run", body, ct, readOnly: true);
    }
}
