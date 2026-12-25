using System;
using System.Collections.Generic;
using System.IO;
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
    [property: JsonPropertyName("params_used")] string[] ParamsUsed)
{
    public string[] RuntimeVariables { get; init; } = [];
}

internal sealed record BackgroundPlaybookSummary(Guid RunId, string Host, string Playbook, bool Finished)
{
    public string Label => $"{Playbook} · {Host} · {(Finished ? "已结束" : "运行中")}";
}
internal sealed record BackgroundPlaybookList
{
    public BackgroundPlaybookSummary[] Runs { get; init; } = [];
}
internal sealed record BackgroundPlaybookOutcome
{
    public PlaybookRunResult? Result { get; init; }
    public int? Status { get; init; }
    public DaemonOperationError? Error { get; init; }
}
internal sealed record BackgroundPlaybookRun
{
    public Guid RunId { get; init; }
    public string Host { get; init; } = "";
    public string Playbook { get; init; } = "";
    public bool Finished { get; init; }
    public AuditEntry[]? Progress { get; init; }
    public BackgroundPlaybookOutcome? Outcome { get; init; }
}

/// A daemon-owned run reached a terminal error. The status read succeeded;
/// this is not a lost response and may follow partially completed steps.
internal sealed class PlaybookRunFinishedException(string message, int? status, Guid runId)
    : Exception($"{message} · 状态 {status?.ToString() ?? "未知"} · run_id={runId:D}");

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
        var raw = await ReadReview<JsonElement>(Supports("playbooks.documents_checked") ? "playbooks/documents" : "playbooks", ct).ConfigureAwait(false);
        return PlaybookDocument.ParseArray(raw);
    }

    internal Task<Playbook> SavePlaybook(Playbook playbook, CancellationToken ct) =>
        Manage<Playbook>(HttpMethod.Post, "playbooks", playbook, ct);

    internal async Task<PlaybookDocument> SavePlaybookDocument(JsonObject document, PlaybookDocument? expected, CancellationToken ct)
    {
        if (!Supports("playbooks.documents_checked")) throw new InvalidOperationException("daemon 缺少无损及原子保存能力");
        var body = new JsonObject { ["document"] = document.DeepClone(),
            ["expected"] = expected == null ? null : JsonNode.Parse(expected.RawJson) };
        var saved = await Manage<JsonElement>(HttpMethod.Post, "playbooks/documents", body, ct).ConfigureAwait(false);
        return PlaybookDocument.From(saved.Clone());
    }

    internal async Task<bool> DeletePlaybook(string name, CancellationToken ct)
    {
        var answer = await Manage<JsonElement>(HttpMethod.Delete,
            $"playbooks/{Uri.EscapeDataString(name)}", null, ct).ConfigureAwait(false);
        return answer.ValueKind == JsonValueKind.Object
            && answer.TryGetProperty("deleted", out var deleted)
            && deleted.ValueKind == JsonValueKind.True;
    }

    internal async Task<PlaybookRunResult> RunPlaybook(string name, string host, bool force,
        IReadOnlyDictionary<string, string>? parameters, JsonElement? expected, CancellationToken ct)
    {
        var body = new JsonObject
        {
            ["playbook"] = name,
            ["host"] = host,
            ["force"] = force,
            ["source"] = "native"
        };
        if (parameters != null)
        {
            var map = new JsonObject();
            foreach (var pair in parameters) map[pair.Key] = pair.Value;
            body["params"] = map;
        }
        if (expected is { } definition) body["expected_playbook"] = JsonNode.Parse(definition.GetRawText());
        if (Supports("playbooks.runs") && Supports("playbooks.run_receipts") && expected != null)
            return await RunPlaybookBackground(name, host, body, ct).ConfigureAwait(false);
        return await Manage<PlaybookRunResult>(HttpMethod.Post, "playbooks/run", body, ct).ConfigureAwait(false);
    }

    /// <summary>Uses the daemon-owned run registry with a durable run_id. A lost start reply is
    /// reconciled only by reading that same run; a status read is retried a bounded number of
    /// times; the run is never posted again.</summary>
    private async Task<PlaybookRunResult> RunPlaybookBackground(string name, string host, JsonObject body, CancellationToken ct)
    {
        var runId = Guid.NewGuid();
        var route = $"playbooks/runs/{runId:D}";
        body["run_id"] = runId.ToString("D");
        try
        {
            await Manage<JsonElement>(HttpMethod.Post, "playbooks/runs", body, ct).ConfigureAwait(false);
        }
        catch (DaemonApiException error) when (error.Code is "playbook_run_unavailable" or "playbook_request_conflict")
        {
            throw new IOException($"{(error.Message ?? error.Message)} · run_id={runId:D}", error);
        }
        catch (ManagementResultUnknownException)
        {
            // The reservation may have succeeded: only the same run ID may be queried.
        }
        catch (OperationCanceledException error) when (ct.IsCancellationRequested)
        {
            throw new IOException($"结果待确认；启动请求已取消 · run_id={runId:D}", error);
        }
        catch (DaemonApiException error) when (error.StatusCode == System.Net.HttpStatusCode.Conflict)
        {
            // A definition conflict (409) happened before reservation; surface it unchanged so the
            // caller reloads the changed playbook instead of treating it as an uncertain run.
            throw;
        }
        catch (Exception error) when (error is not DaemonApiException)
        {
            // Verify/transport failure can happen around dispatch; retain the
            // generated id even when the failure did not come from SendAsync.
            throw new IOException($"结果待确认；无法确认启动状态 · run_id={runId:D}", error);
        }
        var deadline = DateTimeOffset.UtcNow.AddMinutes(30);
        int consecutiveReadFailures = 0;
        while (DateTimeOffset.UtcNow < deadline && !ct.IsCancellationRequested)
        {
            BackgroundPlaybookRun status;
            try
            {
                status = await Manage<BackgroundPlaybookRun>(HttpMethod.Get, route, null, ct, readOnly: true).ConfigureAwait(false);
                consecutiveReadFailures = 0;
            }
            catch (Exception error)
            {
                if (ct.IsCancellationRequested)
                    throw new IOException($"结果待确认；运行状态查询已取消 · run_id={runId:D}", error);
                consecutiveReadFailures++;
                bool notFound = error is DaemonApiException { StatusCode: System.Net.HttpStatusCode.NotFound };
                bool instanceLost = error is DaemonInstanceChangedException or DaemonApiException { StatusCode: System.Net.HttpStatusCode.Unauthorized };
                if (!notFound && !instanceLost && consecutiveReadFailures < 4)
                {
                    try { await Task.Delay(TimeSpan.FromSeconds(1), ct).ConfigureAwait(false); }
                    catch (OperationCanceledException canceled)
                    { throw new IOException($"结果待确认；运行状态查询已取消 · run_id={runId:D}", canceled); }
                    continue;
                }
                throw new IOException($"结果待确认；运行状态读取失败 · {error.Message} · run_id={runId:D}");
            }
            if (status.Finished)
            {
                if (status.Outcome?.Result is { } result) return result;
                if (status.Outcome?.Error is { } failure)
                {
                    throw new PlaybookRunFinishedException(failure.Text, status.Outcome.Status, runId);
                }
                throw new IOException($"结果待确认；运行已结束但未返回结果 · run_id={runId:D}");
            }
            try { await Task.Delay(TimeSpan.FromMilliseconds(500), ct).ConfigureAwait(false); }
            catch (OperationCanceledException) { break; }
        }
        throw new IOException($"结果待确认；等待剧本运行超时 · run_id={runId:D}");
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

    internal Task<BackgroundPlaybookList> BackgroundPlaybooks(CancellationToken ct) =>
        Manage<BackgroundPlaybookList>(HttpMethod.Get, "playbooks/runs", null, ct, readOnly: true);

    internal Task<BackgroundPlaybookRun> BackgroundPlaybook(Guid runId, CancellationToken ct) =>
        Manage<BackgroundPlaybookRun>(HttpMethod.Get, $"playbooks/runs/{runId:D}", null, ct, readOnly: true);

    /// <summary>Reserves a run ID with the exact definition the operator previewed. The caller
    /// polls that same ID on an uncertain reply instead of posting the run again.</summary>
    internal async Task<BackgroundPlaybookRun> StartBackgroundPlaybook(string name, string host, bool force,
        IReadOnlyDictionary<string, string>? parameters, JsonElement expected, Guid runId, CancellationToken ct)
    {
        var body = new JsonObject
        {
            ["run_id"] = runId.ToString("D"),
            ["playbook"] = name,
            ["host"] = host,
            ["force"] = force,
            ["source"] = "native",
            ["expected_playbook"] = JsonNode.Parse(expected.GetRawText())
        };
        if (parameters != null)
        {
            var map = new JsonObject();
            foreach (var pair in parameters) map[pair.Key] = pair.Value;
            body["params"] = map;
        }
        var answer = await Manage<JsonElement>(HttpMethod.Post, "playbooks/runs", body, ct).ConfigureAwait(false);
        bool finished = answer.ValueKind == JsonValueKind.Object && answer.TryGetProperty("finished", out var done) &&
            done.ValueKind == JsonValueKind.True;
        return new BackgroundPlaybookRun { RunId = runId, Host = host, Playbook = name, Finished = finished };
    }
}
