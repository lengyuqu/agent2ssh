using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>Pure helpers shared by the Windows native surfaces for the daemon's shared core
/// operations. No window or HTTP dependency, so the rules below can be pinned by model tests.</summary>
internal static class SharedCoreModel
{
    /// <summary>Formats a structured daemon refusal with its code and bounded visible alias
    /// suggestions when present; falls back to the plain message for other failures.</summary>
    internal static string ErrorText(Exception error)
    {
        if (error is not DaemonApiException api) return error.Message;
        string text = api.Message;
        if (api.Code is { Length: > 0 } code && !text.Contains(code, StringComparison.OrdinalIgnoreCase))
            text += $" · {code}";
        if (api.Details is { ValueKind: JsonValueKind.Object } details &&
            details.TryGetProperty("host_suggestions", out var hints) &&
            hints.ValueKind == JsonValueKind.Object &&
            hints.TryGetProperty("candidates", out var candidates) &&
            candidates.ValueKind == JsonValueKind.Array)
        {
            var names = candidates.EnumerateArray()
                .Where(item => item.ValueKind == JsonValueKind.String)
                .Select(item => item.GetString()).Where(item => !string.IsNullOrEmpty(item))
                .Take(5).ToArray();
            if (names.Length > 0) text += " · 相近主机：" + string.Join(", ", names);
        }
        return text;
    }

    internal static string TaskStatusTitle(string? status) => status switch
    {
        "queued" => "等待执行",
        "waiting_approval" => "等待审批",
        "running" => "运行中",
        "cancelling" => "正在请求停止",
        "succeeded" => "成功",
        "failed" => "失败",
        "rejected" => "已拒绝",
        "cancelled" => "已取消",
        "timed_out" or "unknown" => "结果待确认",
        _ => status ?? "未知"
    };

    internal static string TransferStatusTitle(string? status, bool pauseRequested)
    {
        if (pauseRequested) return "正在请求暂停";
        return status switch
        {
            "running" => "传输中",
            "paused" => "已暂停",
            "failed" => "失败",
            "succeeded" => "成功",
            "unknown" => "结果待确认",
            _ => status ?? "未知"
        };
    }

    internal static string Bytes(double value) => value switch
    {
        < 1024 => $"{value:0} B",
        < 1024 * 1024 => $"{value / 1024:0.0} KiB",
        < 1024L * 1024 * 1024 => $"{value / (1024 * 1024):0.0} MiB",
        _ => $"{value / (1024 * 1024 * 1024):0.00} GiB"
    };

    internal static string FormatEvidence(ExecFailureEvidence? evidence)
    {
        if (evidence == null) return "";
        var parts = new List<string>();
        if (evidence.Dispatched == false) parts.Add("未派发");
        if (evidence.OutcomeUnknown == true) parts.Add("结果未知");
        if (evidence.ProcessStopped == true) parts.Add("已停止进程");
        if (evidence.ProcessStopped == false) parts.Add("远端进程可能仍在运行");
        if (evidence.OutputComplete == false) parts.Add("输出不完整");
        if (evidence.Truncated == true) parts.Add("输出已截断");
        if (evidence.DroppedBytes is > 0) parts.Add($"丢弃 {evidence.DroppedBytes} 字节");
        string text = string.Join(" · ", parts);
        if (!string.IsNullOrEmpty(evidence.Stdout)) text += (text.Length > 0 ? "\n" : "") + "部分标准输出：\n" + evidence.Stdout;
        if (!string.IsNullOrEmpty(evidence.Stderr)) text += (text.Length > 0 ? "\n" : "") + "部分标准错误：\n" + evidence.Stderr;
        return text;
    }
}

/// <summary>Reads an `/exec-multi` response including the optional `groups` form. Grouped rows
/// share the group's stdout/stderr while each member keeps its own exit code and timing.</summary>
internal static class ExecMultiParser
{
    internal static ExecMultiBatch Parse(JsonElement raw)
    {
        var results = new List<ExecMultiResult>();
        if (raw.TryGetProperty("results", out var ungrouped) && ungrouped.ValueKind == JsonValueKind.Array)
            foreach (var item in ungrouped.EnumerateArray())
                results.Add(ParseMember(item, null, null, isGroupMember: false));
        if (raw.TryGetProperty("groups", out var groups) && groups.ValueKind == JsonValueKind.Array)
        {
            foreach (var group in groups.EnumerateArray())
            {
                string groupOut = StringOrEmpty(group, "stdout");
                string groupErr = StringOrEmpty(group, "stderr");
                if (!group.TryGetProperty("members", out var members) || members.ValueKind != JsonValueKind.Array) continue;
                foreach (var member in members.EnumerateArray())
                    results.Add(ParseMember(member, groupOut, groupErr, isGroupMember: true));
            }
        }
        return new ExecMultiBatch(results.ToArray(), Int(raw, "total_hosts"), Int(raw, "successful"),
            Int(raw, "failed"), Int(raw, "skipped"), Bool(raw, "stopped_early"),
            Int(raw, "batches_executed"), Long(raw, "total_duration_ms"));
    }

    private static ExecMultiResult ParseMember(JsonElement item, string? groupOut, string? groupErr, bool isGroupMember)
    {
        string host = StringOrEmpty(item, "host");
        string? error = item.TryGetProperty("error", out var err) && err.ValueKind == JsonValueKind.String
            ? err.GetString() : null;
        ExecFailureEvidence? evidence = null;
        if (item.TryGetProperty("error_details", out var details) && details.ValueKind == JsonValueKind.Object)
            evidence = JsonSerializer.Deserialize<ExecFailureEvidence>(details.GetRawText(), DaemonClient.ReviewJson);
        ExecResult? result = null;
        if (item.TryGetProperty("result", out var value) && value.ValueKind == JsonValueKind.Object)
        {
            result = JsonSerializer.Deserialize<ExecResult>(value.GetRawText(), DaemonClient.ReviewJson);
            if (result != null && isGroupMember)
                result = result with
                {
                    Host = result.Host.Length == 0 ? host : result.Host,
                    Stdout = groupOut ?? result.Stdout,
                    Stderr = groupErr ?? result.Stderr
                };
        }
        return new ExecMultiResult(host, result, error) { ErrorDetails = evidence };
    }

    private static string StringOrEmpty(JsonElement item, string key) =>
        item.ValueKind == JsonValueKind.Object && item.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String
            ? value.GetString() ?? "" : "";

    private static int Int(JsonElement item, string key) =>
        item.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out int parsed)
            ? parsed : 0;

    private static long Long(JsonElement item, string key) =>
        item.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt64(out long parsed)
            ? parsed : 0L;

    private static bool Bool(JsonElement item, string key) =>
        item.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.True;
}

/// <summary>Offset-addressed output pages of one background task. Byte offsets are preserved
/// independently for stdout and stderr; a rolling-server gap and the local display cap are
/// both made visible instead of silently pretending the text was complete.</summary>
internal sealed class SharedOutputBuffer
{
    private readonly List<byte> data = [];
    internal ulong Offset { get; private set; }
    internal bool Incomplete { get; private set; }

    internal void Append(ExecTaskOutputPage page)
    {
        byte[] bytes;
        try { bytes = Convert.FromBase64String(page.ContentBase64); }
        catch (FormatException) { throw new InvalidDataException("任务输出页无效。"); }
        if (page.Offset < Offset || page.Gap != page.Offset > Offset || page.Offset < page.RetainedFrom ||
            page.NextOffset < page.Offset || page.NextOffset - page.Offset != (ulong)bytes.Length)
            throw new InvalidDataException("任务输出页无效。");
        if (page.Gap)
        {
            if (data.Count > 0) data.AddRange(Encoding.UTF8.GetBytes("\n[…]\n"));
            Incomplete = true;
        }
        data.AddRange(bytes);
        Offset = page.NextOffset;
        if (data.Count > 1024 * 1024)
        {
            data.RemoveRange(0, data.Count - 1024 * 1024);
            Incomplete = true;
        }
    }

    internal string Text => Encoding.UTF8.GetString(data.ToArray());
}

/// <summary>A frozen host chain (profile, jump hosts and proxy profiles) for a background
/// operation. Confirmations verify it against the daemon's current config so an edited route
/// cannot silently become the destination of an already-confirmed request.</summary>
internal sealed class SharedHostRoute
{
    internal HostEntry[] Profiles { get; }
    internal HostProxy[] Proxies { get; }
    internal HostEntry Host => Profiles[0];
    internal string Address => Host.Address;
    internal ExpectedExecRoute Expectation => new(Profiles, Proxies);

    private SharedHostRoute(HostEntry[] profiles, HostProxy[] proxies)
    {
        Profiles = profiles;
        Proxies = proxies;
    }

    internal static SharedHostRoute? Create(string alias, HostEntry[] hosts, HostProxy[] proxies)
    {
        if (string.IsNullOrEmpty(alias)) return null;
        var route = new List<HostEntry>();
        var proxyChain = new List<HostProxy>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        string? next = alias;
        while (next != null)
        {
            if (!seen.Add(next)) return null;
            var profile = hosts.FirstOrDefault(item => item.Name == next);
            if (profile == null) return null;
            route.Add(profile);
            if (profile.ProxyId is { Length: > 0 } proxyId)
            {
                var proxy = proxies.FirstOrDefault(item => item.Id == proxyId);
                if (proxy == null) return null;
                proxyChain.Add(proxy);
            }
            next = string.IsNullOrWhiteSpace(profile.JumpHost) ? null : profile.JumpHost.Trim();
        }
        return route.Count == 0 ? null : new(route.ToArray(), proxyChain.ToArray());
    }

    internal bool Matches(HostEntry[] hosts, HostProxy[] proxies) =>
        Create(Host.Name, hosts, proxies) is { } current &&
        current.Profiles.Length == Profiles.Length && current.Proxies.Length == Proxies.Length &&
        current.Profiles.Zip(Profiles).All(pair => SameConnection(pair.First, pair.Second)) &&
        current.Proxies.Zip(Proxies).All(pair => SameProxy(pair.First, pair.Second));

    internal static bool SameConnection(HostEntry left, HostEntry right) =>
        left.Name == right.Name && left.Host == right.Host && left.Port == right.Port && left.User == right.User &&
        left.KeyPath == right.KeyPath && left.JumpHost == right.JumpHost && left.ProxyId == right.ProxyId;

    private static bool SameProxy(HostProxy left, HostProxy right) =>
        left.Id == right.Id && left.Name == right.Name && left.Protocol == right.Protocol &&
        left.Host == right.Host && left.Port == right.Port && left.Username == right.Username;

    internal string ChainSummary() => string.Join(" → ", Profiles.Select(item => item.Name));
}

internal sealed record OccupancyCount(string Id, string Label, string Key, int Count, int Limit);

internal static class SessionOccupancyModel
{
    internal static OccupancyCount[] Counts(SessionOccupancyReport report)
    {
        static string Normalize(string value) => value.Trim().ToLowerInvariant();
        var limits = report.Limits;
        var sourceRules = NormalizeRules(limits.Source);
        var hostRules = NormalizeRules(limits.Host);
        var tagRules = NormalizeRules(limits.Tag);

        var sourceGroups = report.Sessions.Where(row => Normalize(row.Source).Length > 0)
            .GroupBy(row => Normalize(row.Source)).OrderBy(group => group.Key, StringComparer.Ordinal);
        var hostGroups = report.Sessions.Where(row => Normalize(row.Host).Length > 0)
            .GroupBy(row => Normalize(row.Host)).OrderBy(group => group.Key, StringComparer.Ordinal);
        var tagGroups = report.Sessions
            .SelectMany(row => row.Tags.Select(Normalize).Where(tag => tag.Length > 0).Distinct())
            .GroupBy(tag => tag).OrderBy(group => group.Key, StringComparer.Ordinal);

        var counts = new List<OccupancyCount>();
        foreach (var group in sourceGroups)
            counts.Add(new($"来源: {group.Key}", "来源", group.Key, group.Count(),
                sourceRules.TryGetValue(group.Key, out var rule) && rule.MaxSessions is { } max
                    ? max : report.Limits.DefaultSourceMaxSessions));
        foreach (var group in hostGroups)
            counts.Add(new($"主机: {group.Key}", "主机", group.Key, group.Count(),
                hostRules.TryGetValue(group.Key, out var rule) && rule.MaxSessions is { } max
                    ? max : report.Limits.DefaultHostMaxSessions));
        foreach (var group in tagGroups)
            counts.Add(new($"标签: {group.Key}", "标签", group.Key, group.Count(),
                tagRules.TryGetValue(group.Key, out var rule) && rule.MaxSessions is { } max
                    ? max : report.Limits.DefaultTagMaxSessions));
        return counts.ToArray();
    }

    private static Dictionary<string, SessionLimitRule> NormalizeRules(Dictionary<string, SessionLimitRule>? rules)
    {
        var result = new Dictionary<string, SessionLimitRule>(StringComparer.Ordinal);
        if (rules == null) return result;
        foreach (var (key, value) in rules)
        {
            string normalized = key.Trim().ToLowerInvariant();
            if (normalized.Length > 0) result.TryAdd(normalized, value);
        }
        return result;
    }
}

internal sealed record NetcattyOptions(string Path, string? Service, bool SkipCredentials, bool? Incremental);

internal sealed class NetcattyPreviewBinding(NetcattyOptions options, string digest, ulong bytes, DaemonClient client)
{
    internal NetcattyOptions Options { get; } = options;
    internal string Digest { get; } = digest;
    internal ulong Bytes { get; } = bytes;
    internal DaemonClient Client { get; } = client;

    internal bool Matches(NetcattyOptions current, string? currentDigest, ulong? currentBytes, DaemonClient currentClient) =>
        Options == current && Digest == currentDigest && Bytes == currentBytes && ReferenceEquals(Client, currentClient);
}

internal static class NetcattyModel
{
    internal static bool IsPlanChanged(Exception error) =>
        error is DaemonApiException { Code: "import_plan_changed" };

    internal static string? CredentialProblem(Exception error)
    {
        if (error is not DaemonApiException { StatusCode: HttpStatusCode.Conflict } api) return null;
        return api.Code switch
        {
            "credential_automatic_disabled" => "当前服务已关闭凭据自动存储。请检查 AGENT2SSH_AUTO_UNLOCK 设置，恢复自动模式后重新预览。",
            "credential_key_unavailable" => "无法读取原凭据库的系统密钥或本机密钥文件。请恢复原密钥后重新预览，不要新建或覆盖凭据库。",
            "credential_legacy_locked" => "旧凭据库需要原主密码。请在「管理 → 凭据」恢复一次，再重新预览。",
            "credential_pair_mismatch" => "主机配置与凭据库版本不一致。请恢复同一份快照中的主机配置和凭据库后重新预览。",
            "credential_store_changed" => "导入期间凭据库发生变化。请先核对现有主机及密钥，再重新预览。",
            // Older daemons do not distinguish a stale cache from a locked legacy store.
            null or "" when api.Message.Contains("credential store", StringComparison.OrdinalIgnoreCase)
                => "当前服务无法保存凭据。请核对「管理 → 凭据」的状态及服务版本，确认导入结果后重新预览。",
            _ => null
        };
    }

    internal static async Task<(string Digest, ulong Bytes)> ReadDigest(string path, CancellationToken ct)
    {
        FileInfo info;
        try { info = new FileInfo(path); }
        catch (Exception ex) { throw new IOException($"无法读取备份文件：{ex.Message}", ex); }
        if (!info.Exists) throw new FileNotFoundException($"备份文件不存在：{path}");
        if ((info.Attributes & FileAttributes.ReparsePoint) != 0 || (info.Attributes & FileAttributes.Directory) != 0)
            throw new IOException($"备份路径不是普通文件：{path}");
        await using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20,
            FileOptions.Asynchronous | FileOptions.SequentialScan);
        byte[] hash = await SHA256.HashDataAsync(stream, ct);
        return (Convert.ToHexString(hash).ToLowerInvariant(), (ulong)stream.Length);
    }

    internal static int[] DefaultSelection(NetcattyReport report) =>
        (report.HostsDispositions ?? [])
            .Where(row => row.Disposition is "imported" or "updated")
            .Select(row => row.Id).OrderBy(id => id).ToArray();

    internal static List<string> DetailLines(NetcattyReport report)
    {
        string[] Array(string[]? items) => items ?? [];
        var lines = new List<string>();
        string verb = report.DryRun ? "预计新增" : "已新增";
        string skipVerb = report.DryRun ? "将跳过" : "已跳过";
        lines.Add(report.Imported.Length == 0 ? $"{verb}主机：无" : $"{verb}主机 {report.Imported.Length} 台：{string.Join("、", report.Imported)}");
        if (report.HostsUpdated is { Length: > 0 } updated)
            lines.Add($"更新主机 {updated.Length} 台：{string.Join("、", updated)}");
        if (report.Skipped.Length > 0)
            lines.Add($"{skipVerb}已存在的主机 {report.Skipped.Length} 台：{string.Join("、", report.Skipped)}");
        if (report.HostsRenamed is { Length: > 0 } renamed)
            lines.Add($"备份内重名已改名 {renamed.Length} 台：{string.Join("、", renamed.Select(pair =>
                pair.Length >= 2 ? $"{pair[0]} → {pair[1]}" : string.Join(" → ", pair)))}");
        if (Array(report.GroupsCreated).Length > 0)
            lines.Add($"{(report.DryRun ? "将新增" : "已新增")}分组：{string.Join("、", Array(report.GroupsCreated))}");
        if (Array(report.KeysWritten).Length > 0)
            lines.Add($"{(report.DryRun ? "将写入" : "已写入")}密钥 {Array(report.KeysWritten).Length} 个：{string.Join("、", Array(report.KeysWritten))}");
        if (Array(report.KeysSkippedExisting).Length > 0)
            lines.Add($"已存在并跳过的密钥 {Array(report.KeysSkippedExisting).Length} 个：{string.Join("、", Array(report.KeysSkippedExisting))}");
        if (Array(report.SnippetsImported).Length > 0)
            lines.Add($"{(report.DryRun ? "将导入" : "已导入")}命令片段 {Array(report.SnippetsImported).Length} 条：{string.Join("、", Array(report.SnippetsImported))}");
        if (Array(report.SnippetsSkippedExisting).Length > 0)
            lines.Add($"已存在并跳过的片段 {Array(report.SnippetsSkippedExisting).Length} 条：{string.Join("、", Array(report.SnippetsSkippedExisting))}");
        if (report.JumpHostsLinked > 0) lines.Add($"跳板关联 {report.JumpHostsLinked} 处");
        if (Array(report.Warnings).Length > 0)
            lines.Add($"警告 {Array(report.Warnings).Length} 条：{string.Join("；", Array(report.Warnings))}");
        if (Array(report.ForwardsNotImported).Length > 0)
            lines.Add($"未导入的转发规则 {Array(report.ForwardsNotImported).Length} 条（不会自动创建）：{string.Join("；", Array(report.ForwardsNotImported))}");
        return lines;
    }
}

internal static class SnippetModel
{
    /// <summary>Mirrors the daemon's validation so obvious bad values are refused before a round trip.</summary>
    internal static string? Validate(Snippet snippet)
    {
        string name = snippet.Name.Trim();
        if (name.Length == 0) return "片段名称不能为空。";
        if (name.Length > 128) return "片段名称最多 128 个字符。";
        if (name.Any(char.IsControl)) return "片段名称不能包含控制字符。";
        if (snippet.Command.Trim().Length == 0) return "片段命令不能为空。";
        if (Encoding.UTF8.GetByteCount(snippet.Command) > 64 * 1024) return "片段命令最多 64 KiB。";
        if (snippet.Description is { } description && description.Trim().Length > 4096) return "片段说明最多 4096 个字符。";
        return snippet.Params is { } parameters
            ? ParameterErrors(parameters).FirstOrDefault(error => error != null)
            : null;
    }

    internal static string?[] ParameterErrors(IReadOnlyList<SnippetParameter> parameters)
    {
        var counts = parameters.GroupBy(parameter => parameter.Name, StringComparer.Ordinal)
            .ToDictionary(group => group.Key, group => group.Count(), StringComparer.Ordinal);
        return parameters.Select(parameter =>
        {
            string name = parameter.Name;
            if (name.Length == 0 || name.Trim() != name)
                return "参数名称不能为空或包含首尾空白。";
            if (name.Any(char.IsControl) || name.Contains("}}", StringComparison.Ordinal))
                return "参数名称不能包含控制字符或参数结束符 }}。";
            return counts[name] > 1 ? "参数名称不能重复。" : null;
        }).ToArray();
    }

    // POST omits null Params, which tells the daemon to keep existing definitions.
    // Send [] explicitly when the form replaces or clears an existing definition.
    internal static SnippetParameter[]? ParametersForSave(Snippet? existing, SnippetParameter[] rows) =>
        rows.Length == 0 && existing?.Params == null ? null : rows;

    // WinUI may display all newline variants using one convention. Preserve the source
    // spelling of untouched text and emit LF for newly entered multiline content.
    internal static string? EditedText(string? original, string initialDisplay, string currentDisplay) =>
        currentDisplay == initialDisplay ? original : currentDisplay.ReplaceLineEndings("\n");

    internal static string? RequiredMissing(Snippet snippet, IReadOnlyDictionary<string, string> values)
    {
        foreach (var parameter in snippet.Params ?? [])
        {
            if (!parameter.Required || parameter.Default != null) continue;
            if (!values.TryGetValue(parameter.Name, out string? value) || value.Length == 0)
                return $"缺少必填参数：{parameter.Name}";
        }
        return null;
    }

}

internal sealed class SnippetRunInput(IEnumerable<string> hosts, IReadOnlyDictionary<string, string> parameters, bool force)
{
    internal IReadOnlyList<string> Hosts { get; } = Array.AsReadOnly(hosts.ToArray());
    internal IReadOnlyDictionary<string, string> Parameters { get; } =
        new System.Collections.ObjectModel.ReadOnlyDictionary<string, string>(
            new Dictionary<string, string>(parameters, StringComparer.Ordinal));
    internal bool Force { get; } = force;

    internal bool Matches(SnippetRunInput other) =>
        Hosts.SequenceEqual(other.Hosts, StringComparer.Ordinal) && Force == other.Force &&
        Parameters.Count == other.Parameters.Count &&
        Parameters.All(pair => other.Parameters.TryGetValue(pair.Key, out string? value) && value == pair.Value);
}

internal sealed record SnippetRunBinding(SnippetRunInput Input, ExpectedExecRoute[] Routes, Snippet Definition, string Command);

internal sealed class SnippetPreviewState
{
    private SnippetRunBinding? binding;

    internal void Bind(SnippetRunBinding preview) => binding = preview;
    internal void Clear() => binding = null;
    internal bool Matches(SnippetRunInput input) => binding?.Input.Matches(input) == true;
    internal SnippetRunBinding? Current(SnippetRunInput input) => Matches(input) ? binding : null;

    internal SnippetRunBinding? Take(SnippetRunInput input, SnippetRunBinding expected)
    {
        if (!ReferenceEquals(binding, expected) || !Matches(input)) return null;
        var preview = binding;
        Clear();
        return preview;
    }
}

internal enum SnippetHostState { Succeeded, Failed, NotDispatched, Refused, Unknown }

internal sealed record SnippetHostOutcome(string Host, SnippetHostState State, ExecMultiResult? Report = null,
    string? Detail = null)
{
    internal bool Retryable => State == SnippetHostState.Failed && Report?.Result?.ExitCode is not null ||
        State == SnippetHostState.NotDispatched && Report?.ErrorDetails?.Dispatched == false;

    internal static SnippetHostOutcome[] FromResponse(SnippetRunBinding plan, SnippetRunResponse response)
    {
        var rows = (response.Result?.Results ?? []).Where(row => row != null).ToLookup(row => row.Host, StringComparer.Ordinal);
        return plan.Input.Hosts.Select(host =>
        {
            var matches = rows[host].Take(2).ToArray();
            if (matches.Length != 1 || response.RunId == Guid.Empty)
                return new SnippetHostOutcome(host, SnippetHostState.Unknown, Detail: "服务未返回此主机的唯一执行结果。");
            var row = matches[0];
            var state = row switch
            {
                { ErrorDetails.OutcomeUnknown: true } => SnippetHostState.Unknown,
                { Result.ExitCode: 0 } => SnippetHostState.Succeeded,
                { Result.ExitCode: not null } => SnippetHostState.Failed,
                { Error: not null, ErrorDetails: { Dispatched: false, OutcomeUnknown: false } } => SnippetHostState.NotDispatched,
                { ErrorDetails: { ProcessStopped: true, OutcomeUnknown: false } } => SnippetHostState.Failed,
                _ => SnippetHostState.Unknown
            };
            return new SnippetHostOutcome(host, state, row);
        }).ToArray();
    }
}

internal static class SnippetTargetModel
{
    internal static HostEntry[] Visible(IEnumerable<HostEntry> hosts, HostGroup[] groups, string query,
        string? group, string? tag) => hosts
        .Where(host => (group == null || host.Group == group) &&
            (tag == null || host.Tags?.Contains(tag, StringComparer.Ordinal) == true) &&
            host.Matches(query, groups.FirstOrDefault(item => item.Id == host.Group)?.Name))
        .OrderBy(host => host.Name, StringComparer.Ordinal).ToArray();

    internal static ExpectedExecRoute[]? Routes(SnippetInventory inventory, IReadOnlyList<string> targets)
    {
        if (targets.Count == 0 || targets.Distinct(StringComparer.Ordinal).Count() != targets.Count) return null;
        var routes = inventory.Routes.ToLookup(route => route.Profiles[0].Name, StringComparer.Ordinal);
        var ordered = targets.Select(alias => routes[alias].Take(2).ToArray()).ToArray();
        return ordered.All(group => group.Length == 1) ? ordered.Select(group => group[0]).ToArray() : null;
    }

    internal static bool SameRoutes(ExpectedExecRoute[] left, ExpectedExecRoute[]? right) =>
        right != null && left.Length == right.Length && left.Zip(right).All(pair =>
            pair.First.Profiles.Length == pair.Second.Profiles.Length &&
            pair.First.Profiles.Zip(pair.Second.Profiles).All(host => SharedHostRoute.SameConnection(host.First, host.Second)) &&
            pair.First.Proxies.SequenceEqual(pair.Second.Proxies));

    internal static bool SameDefinition(Snippet left, Snippet? right) => right != null &&
        left.Name == right.Name && left.Command == right.Command && left.Description == right.Description &&
        left.Favorite == right.Favorite && (left.Params == null
            ? right.Params == null : right.Params != null && left.Params.SequenceEqual(right.Params));

    internal static bool SameTargetSettings(SnippetInventory expected, SnippetInventory current, IReadOnlyList<string> targets) =>
        targets.All(alias =>
        {
            var before = expected.Hosts.SingleOrDefault(host => host.Name == alias);
            var after = current.Hosts.SingleOrDefault(host => host.Name == alias);
            return before != null && after != null && before with { Tags = null } == after with { Tags = null } &&
                (before.Tags ?? []).SequenceEqual(after.Tags ?? [], StringComparer.Ordinal);
        });
}
