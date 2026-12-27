using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.Json;

namespace Agent2SSHNative;

/// <summary>PW21 / PA05 pure rules. The daemon returns `exec_binary` and `exec_args` so the
/// client quotes each argument for its own shell; this never executes anything.</summary>
internal static class ContainerModel
{
    internal const string CaptureCapability = "containers.capture-target";

    internal static string? CaptureProblem(ContainerDiscoveryTarget target)
    {
        if (target.Platform is not ("docker" or "wslc" or "apple"))
            return "此运行时仅支持交互式终端。";
        if (target.Platform == "apple" && string.IsNullOrWhiteSpace(target.InstanceId))
            return "运行时未提供创建标识，无法确认容器身份。";
        string status = target.Status.Trim().ToLowerInvariant();
        bool running = status == "running" || (target.Platform != "apple" &&
            (status == "up" || status.StartsWith("up ", StringComparison.Ordinal) ||
                status.StartsWith("up\t", StringComparison.Ordinal)) && !status.Contains("paused", StringComparison.Ordinal));
        return running ? null : $"容器未运行（{target.Status}）。";
    }

    internal static string? CaptureChange(ContainerDiscoveryTarget selected, ContainerDiscoveryTarget[] current)
    {
        var target = current.FirstOrDefault(item => item.Id == selected.Id && item.Platform == selected.Platform);
        if (target == null)
        {
            bool replaced = current.Any(item => item.Platform == selected.Platform && item.Context == selected.Context &&
                item.Namespace == selected.Namespace && item.ContainerName == selected.ContainerName);
            return replaced ? "同名容器已更换。" : "容器已移除或不可见。";
        }
        if (target.Context != selected.Context || target.ContainerId != selected.ContainerId ||
            target.Namespace != selected.Namespace || target.InstanceId != selected.InstanceId ||
            target.ExecBinary != selected.ExecBinary || !target.ExecArgs.SequenceEqual(selected.ExecArgs))
            return "容器身份或运行时配置已变化。";
        return CaptureProblem(target);
    }

    internal static string? CaptureRefusal(string? code) => code switch
    {
        "container_target_not_running" => "容器已停止或暂停。",
        "container_target_missing" => "容器已移除或不可见。",
        "container_target_recreated" => "同名容器已更换。",
        "container_target_changed" => "容器身份或运行时配置已变化。",
        "container_runtime_unavailable" => "容器运行时不可用。",
        "container_invalid_target" or "container_invalid_argv" => "容器无法通过当前运行时捕获输出。",
        _ => null
    };

    /// <summary>PowerShell single-quoted literal: everything is literal except ' which doubles.
    /// An empty argument is an explicit empty string so it is not dropped at the call site.</summary>
    internal static string PowerShellQuote(string? value)
    {
        string text = value ?? "";
        return "'" + text.Replace("'", "''") + "'";
    }

    /// <summary>Builds an executable PowerShell command for the target shell. The call operator
    /// is always used so a quoted path with spaces is invoked, never treated as a string.</summary>
    internal static string BuildExecCommand(string binary, IReadOnlyList<string> args)
    {
        var command = new StringBuilder("& ").Append(PowerShellQuote(binary));
        foreach (string arg in args) command.Append(' ').Append(PowerShellQuote(arg));
        return command.ToString();
    }

    internal static bool Matches(ContainerDiscoveryTarget target, string query)
    {
        var tokens = (query ?? "").Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (tokens.Length == 0) return true;
        string haystack = string.Join(" ", target.ContainerName, target.ContainerId, target.Image, target.Status,
            target.Platform, target.Context, target.Namespace ?? "", target.ShortId);
        return tokens.All(token => haystack.Contains(token, StringComparison.OrdinalIgnoreCase));
    }

    internal static ContainerDiscoveryTarget[] Filter(IEnumerable<ContainerDiscoveryTarget> targets, string query) =>
        targets.Where(target => Matches(target, query)).ToArray();

    internal static string DescribeRuntime(ContainerRuntimeInfo info)
    {
        string state = !info.Supported ? $"不支持此平台{(string.IsNullOrWhiteSpace(info.UnsupportedReason) ? "" : "：" + info.UnsupportedReason)}"
            : !info.Available ? "未安装"
            : info.ServiceRunning switch
            {
                true => "已安装 · 服务运行中",
                false => "已安装 · 服务未运行",
                null => "已安装 · 服务状态未知"
            };
        string chosen = info.Selected ? " · 自动选择" : "";
        string binary = string.IsNullOrWhiteSpace(info.Binary) ? "未解析到可执行文件" : info.Binary!;
        return $"{info.DisplayName}（{info.Runtime}）：{state}{chosen} · {binary}";
    }

    internal static string DescribeRuntimes(ContainerRuntimesResponse? response)
    {
        if (response == null) return "尚未读取容器运行时信息";
        var lines = response.Runtimes.Select(DescribeRuntime).ToList();
        if (!string.IsNullOrWhiteSpace(response.Reason)) lines.Add("说明：" + response.Reason);
        return string.Join("\n", lines);
    }

    internal static string DescribeListState(ContainersResponse? response, ContainerRuntimesResponse? runtimes,
        int shown, int total, string runtimeFilter, bool includeStopped, bool failed, string? error, bool remote = false)
    {
        if (failed) return $"探测失败 · {error ?? "容器发现请求失败"}";
        if (response == null) return "尚未读取容器列表";
        if (!string.IsNullOrWhiteSpace(response.Reason)) return response.Reason!;
        bool anyAvailable = runtimes?.Runtimes.Any(info => info.Available) == true;
        var stopped = runtimes?.Runtimes.Where(info => info.Available && info.ServiceRunning == false).ToArray() ?? [];
        if (!anyAvailable)
        {
            return runtimes != null && runtimes.Runtimes.Any(info => info.Supported)
                ? "已支持运行时但尚未安装：请先安装支持的容器运行时（Docker 或 wslc）。"
                : "未安装可用的容器运行时。";
        }
        if (total == 0 && stopped.Length > 0)
            return $"服务未运行：{string.Join("、", stopped.Select(info => info.DisplayName))}。" +
                (remote ? "请在选定服务所在设备启动运行时。" : "查询不会自动启动服务，确认后可使用「启动运行时服务」。");
        if (total == 0)
            return includeStopped ? "当前没有容器" : "当前没有运行中的容器（可勾选「包含已停止」查看全部）";
        string filterNote = string.IsNullOrWhiteSpace(runtimeFilter) ? "全部运行时" : $"运行时筛选：{runtimeFilter}";
        return shown == total
            ? $"{total} 个容器 · {filterNote} · {(includeStopped ? "包含已停止" : "仅运行中")}"
            : $"显示 {shown} / {total} 个容器 · {filterNote} · {(includeStopped ? "包含已停止" : "仅运行中")}";
    }
}

/// <summary>PW14 / PM14 pure binding rules for previewed playbooks.</summary>
internal static class PlaybookModel
{
    internal const string RawKeySeparator = "\u001e";
    internal const string RawPairSeparator = "\u001f";

    internal static bool TryParseParams(string? text, out Dictionary<string, string> values, out string? error)
    {
        values = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (string rawLine in (text ?? "").Replace("\r\n", "\n").Replace('\r', '\n').Split('\n'))
        {
            string line = rawLine.Trim();
            if (line.Length == 0) continue;
            int equals = line.IndexOf('=');
            if (equals <= 0)
            {
                error = $"参数行格式应为 key=value：{line}";
                return false;
            }
            string key = line[..equals].Trim();
            if (key.Length == 0)
            {
                error = $"参数名不能为空：{line}";
                return false;
            }
            if (values.ContainsKey(key))
            {
                error = $"参数名重复：{key}";
                return false;
            }
            values[key] = line[(equals + 1)..].Trim();
        }
        error = null;
        return true;
    }

    internal static string ParamsKey(IReadOnlyDictionary<string, string> values) =>
        string.Join("\u001f", values.OrderBy(pair => pair.Key, StringComparer.Ordinal)
            .Select(pair => pair.Key + "\u001e" + pair.Value));
}

/// <summary>PW14 / O1: wording for a rejected preview/run whose definition changed in the
/// daemon. Reload results are reported separately so "reloaded" only appears when the fresh
/// definition was actually fetched and selected; deletion, reload failure and an instance
/// change each keep their own explanation.</summary>
internal static class PlaybookConflictModel
{
    internal static string ConflictReloading(string verb, string name) =>
        $"{verb}被拒绝（409）：「{name}」在 daemon 中的剧本定义已与预览时不同，未执行任何命令。正在重新加载最新定义…";

    internal static string Reloaded(string verb, string name) =>
        $"{verb}被拒绝（409）：「{name}」在 daemon 中的剧本定义已与预览时不同，未执行任何命令。已重新加载最新定义，请核对新定义与参数后重新预演。";

    internal static string TargetDeleted(string verb, string name) =>
        $"{verb}被拒绝（409）：「{name}」在 daemon 中的剧本定义已与预览时不同，未执行任何命令。重新加载成功，但目标「{name}」已在 daemon 中删除，已清除选择；请选择其他 Playbook 或重新创建。";

    internal static string ReloadFailed(string verb, string name, string error) =>
        $"{verb}被拒绝（409）：「{name}」在 daemon 中的剧本定义已与预览时不同，未执行任何命令。重新加载最新定义失败 · {error}；未执行任何命令，请手动刷新或重新打开 Playbook 后再预演。";

    internal static string InstanceChanged(string verb, string name) =>
        $"{verb}被拒绝（409）：「{name}」定义已变化，未执行任何命令；随后 daemon 实例已更换或认证失效，重新加载未完成、结果未知；未执行任何命令，请重新连接并核对后再预演。";
    internal static string EditedDuringConflict(string verb) =>
        $"{verb}被拒绝（409）：请求期间当前剧本已被编辑，不会自动重载以免覆盖草稿，未执行任何命令；请保存或重新选择后重新预演。";

    internal static string NotFoundReloading(string verb, string name) =>
        $"{verb}未找到（目标不存在）：「{name}」可能已在 daemon 中删除，未执行任何命令。正在重新加载列表核对…";

    internal static string NotFoundDeleted(string verb, string name) =>
        $"{verb}未找到（目标不存在）：「{name}」已在 daemon 中删除，已清除选择；未执行任何命令。请选择其他 Playbook 或重新创建。";

    internal static string NotFoundStillThere(string verb, string name) =>
        $"{verb}未找到目标，但重新加载列表仍看到「{name}」；未执行任何命令，已刷新定义，请核对后重新预演。";

    internal static string NotFoundReloadFailed(string verb, string name, string error) =>
        $"{verb}未找到目标，未执行任何命令；重新加载列表失败 · {error}，请刷新或重新打开 Playbook 后再试。";
}

/// <summary>PW14 / O1: wording for a run whose outcome the client cannot confirm. The command
/// may already have executed on the host, so the notice must never claim success or failure
/// and must not offer an automatic resend.</summary>
internal static class PlaybookRunModel
{
    internal static string KnownFailure(string name, string error) =>
        $"「{name}」运行已返回失败 · {error}。请核对运行记录；部分步骤可能已执行。";
    internal static string UnknownOutcome(string name, string error) =>
        $"「{name}」运行未确认 · {error.TrimEnd('。')}。请求可能已发送并生效，结果未知；不会自动重发，" +
        "请先核对主机与 Playbook 状态，再决定是否重新预演并运行。";
    internal static string PreviewFailed(string error) =>
        $"预览失败 · {error}";

    internal static string PreviewStale() =>
        "预览已失效：预演期间剧本、参数或主机已改变，结果已丢弃；请重新预演后再运行。";
}

/// <summary>A playbook as the daemon returned it. The raw JSON is kept verbatim so the same
/// definition (including params, defaults and unknown extension fields) is sent back as
/// `expected_playbook` on both preview and run.</summary>
internal sealed class PlaybookDocument
{
    internal JsonElement Raw { get; }
    internal string Name { get; }
    internal string Description { get; }
    internal string[] Tags { get; }
    internal string[] Steps { get; }
    internal string[] AdvancedCommands { get; }
    internal bool HasAdvanced { get; }
    internal string? RiskOverride { get; }
    internal int StepCount => HasAdvanced ? AdvancedCommands.Length : Steps.Length;

    private PlaybookDocument(JsonElement raw)
    {
        Raw = raw;
        Name = Text(raw, "name");
        Description = Text(raw, "description");
        Tags = Strings(raw, "tags");
        Steps = Strings(raw, "steps");
        if (raw.TryGetProperty("advanced_steps", out var advanced) && advanced.ValueKind == System.Text.Json.JsonValueKind.Array)
        {
            HasAdvanced = advanced.GetArrayLength() > 0;
            AdvancedCommands = advanced.EnumerateArray()
                .Select(step => step.ValueKind == System.Text.Json.JsonValueKind.Object ? Text(step, "command") : "")
                .ToArray();
        }
        else AdvancedCommands = [];
        if (raw.TryGetProperty("risk_override", out var risk) && risk.ValueKind == System.Text.Json.JsonValueKind.String)
            RiskOverride = risk.GetString();
    }

    internal static PlaybookDocument From(JsonElement raw) => new(raw);
    internal static PlaybookDocument[] ParseArray(JsonElement array) =>
        array.ValueKind == System.Text.Json.JsonValueKind.Array
            ? array.EnumerateArray().Select(item => new PlaybookDocument(item)).ToArray()
            : [];

    internal string RawJson => Raw.GetRawText();
    internal string Commands => string.Join(Environment.NewLine, HasAdvanced ? AdvancedCommands : Steps);
    internal static string NormalizeEditorNewlines(string value) => value.Replace("\r\n", "\n").Replace('\r', '\n');
    internal string Title => $"{Name} · {StepCount} 步";
    public override string ToString() => Title;

    /// <summary>Build from the loaded definition, touching only fields changed in the form.
    /// Only raw-aware atomic daemon writes may be used for this result.</summary>
    internal System.Text.Json.Nodes.JsonObject BuildFormSave(string name, string description, string tags, string commands)
    {
        if (HasAdvanced && NormalizeEditorNewlines(commands) != NormalizeEditorNewlines(Commands))
            throw new InvalidOperationException("高级步骤不能在简易步骤框中修改；保存已取消，原定义未变。");
        var result = System.Text.Json.Nodes.JsonNode.Parse(RawJson)!.AsObject();
        if (name != Name) result["name"] = name;
        if (description != Description) result["description"] = description;
        if (tags != string.Join(", ", Tags))
            result["tags"] = new System.Text.Json.Nodes.JsonArray(tags.Split(',', StringSplitOptions.RemoveEmptyEntries)
                .Select(tag => tag.Trim()).Where(tag => tag.Length > 0)
                .Select(tag => (System.Text.Json.Nodes.JsonNode?)System.Text.Json.Nodes.JsonValue.Create(tag)).ToArray());
        if (!HasAdvanced && NormalizeEditorNewlines(commands) != NormalizeEditorNewlines(Commands))
            result["steps"] = new System.Text.Json.Nodes.JsonArray(commands.Replace("\r\n", "\n").Split('\n', StringSplitOptions.RemoveEmptyEntries)
                .Where(line => line.Trim().Length > 0)
                .Select(line => (System.Text.Json.Nodes.JsonNode?)System.Text.Json.Nodes.JsonValue.Create(line)).ToArray());
        return result;
    }

    private static string Text(JsonElement element, string property) =>
        element.ValueKind == System.Text.Json.JsonValueKind.Object && element.TryGetProperty(property, out var value) &&
        value.ValueKind == System.Text.Json.JsonValueKind.String ? value.GetString() ?? "" : "";

    private static string[] Strings(JsonElement element, string property) =>
        element.ValueKind == System.Text.Json.JsonValueKind.Object && element.TryGetProperty(property, out var value) &&
        value.ValueKind == System.Text.Json.JsonValueKind.Array
            ? value.EnumerateArray().Where(item => item.ValueKind == System.Text.Json.JsonValueKind.String)
                .Select(item => item.GetString() ?? "").ToArray()
            : [];
}
