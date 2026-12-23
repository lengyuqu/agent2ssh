using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

/// <summary>
/// One executed batch, kept in memory so its results can be reviewed again. Viewing it — changing
/// the filter, switching to the comparison page, reopening the window — never runs the command
/// again: the daemon's `/exec/compare` executes, so the comparison shown here is computed from
/// these captured results instead.
/// </summary>
internal sealed class ExecutionBatch(string command, string[] hosts, ExecMultiResult[] results,
    DateTimeOffset at, long durationMs)
{
    internal string Command { get; } = command;
    internal string[] Hosts { get; } = hosts;
    internal ExecMultiResult[] Results { get; } = results;
    internal DateTimeOffset At { get; } = at;
    internal long DurationMs { get; } = durationMs;

    internal int Succeeded => Results.Count(item => item.Result is { ExitCode: 0 });
    internal int Failed => Results.Count(item => item.Result is null || item.Result.ExitCode != 0);
}

/// <summary>
/// Pure execution state: result filtering, local comparison and the execution counter. No UI and
/// no HTTP, so the "a review never re-executes" rule is a unit test rather than a claim.
/// </summary>
internal static class ExecutionModel
{
    /// <summary>How many commands this client has actually submitted. Reviews must not change it.</summary>
    internal static int Executions { get; private set; }

    /// <summary>Called only from the paths that post to `/exec`, `/local-exec` or `/exec-multi`.</summary>
    internal static void RecordExecution() => Executions++;

    internal static void ResetExecutions() => Executions = 0;

    /// <summary>The local target ids this build offers. PW16 adds the user-defined list.</summary>
    internal static readonly string[] LocalTargets = ["local", "local:pwsh", "local:cmd", "local:gitbash"];

    internal static bool IsLocal(string host) =>
        host == "local" || host.StartsWith("local:", StringComparison.Ordinal);

    /// <summary>Shows every result, or only the ones that did not exit 0.</summary>
    internal static ExecMultiResult[] Filter(ExecMultiResult[] results, bool failuresOnly) =>
        failuresOnly
            ? results.Where(item => item.Result is null || item.Result.ExitCode != 0).ToArray()
            : results;

    /// <summary>Detailed evidence for a failed or uncertain host, so partial output and an
    /// unknown outcome are never collapsed into one generic failure line.</summary>
    internal static string FailureDetail(ExecMultiResult item)
    {
        string evidence = SharedCoreModel.FormatEvidence(item.ErrorDetails);
        if (item.Result is null) return string.IsNullOrEmpty(evidence) ? item.Error ?? "未返回结果" : evidence;
        return string.IsNullOrEmpty(evidence) ? item.Error ?? "" : $"{item.Error} · {evidence}";
    }

    /// <summary>
    /// Compares captured results without executing anything. Mirrors the daemon's comparison shape
    /// — exit-code groups, then per-host stdout/stderr summaries — but reads the results already in
    /// hand, so a batch is never run a second time to look at it.
    /// </summary>
    internal static ExecComparison Compare(ExecMultiResult[] results)
    {
        var usable = results.Where(item => item.Result != null).ToArray();
        var groups = usable
            .GroupBy(item => item.Result!.ExitCode)
            .OrderBy(group => group.Key ?? int.MaxValue)
            .Select(group => new ExitCodeGroup(group.Key, group.Select(item => item.Host).ToArray()))
            .ToArray();
        string summary = results.Length == 0 ? "没有可对比的结果"
            : usable.Length == 0 ? $"{results.Length} 台主机都没有返回结果"
            : $"{results.Length} 台主机 · {groups.Length} 种退出码" +
              (results.Length == usable.Length ? "" : $" · {results.Length - usable.Length} 台无结果");
        return new(results.Length, groups, CompareOutput(usable, item => item.Result!.Stdout),
            CompareOutput(usable, item => item.Result!.Stderr), summary);
    }

    private static OutputComparison CompareOutput(ExecMultiResult[] usable, Func<ExecMultiResult, string> output)
    {
        if (usable.Length == 0) return new(true, "", []);
        string first = output(usable[0]);
        var diffs = usable.Select(item =>
        {
            string text = output(item);
            return new OutputDiff(item.Host, Summarize(text), !StringComparer.Ordinal.Equals(text, first));
        }).ToArray();
        bool identical = diffs.All(item => !item.DiffersFromFirst);
        return new(identical, identical ? Summarize(first) : CommonPrefix(usable.Select(output).ToArray()), diffs);
    }

    /// <summary>A one-line summary: the first non-empty line, with its length when longer.</summary>
    internal static string Summarize(string text)
    {
        var lines = text.ReplaceLineEndings("\n").Split('\n', StringSplitOptions.RemoveEmptyEntries);
        if (lines.Length == 0) return "（空输出）";
        string first = lines[0].TrimEnd();
        if (first.Length > 120) first = first[..120] + "…";
        return lines.Length == 1 ? first : $"{first}  … 共 {lines.Length} 行";
    }

    /// <summary>The longest common prefix of every output, cut at a line boundary for readability.</summary>
    internal static string CommonPrefix(string[] texts)
    {
        if (texts.Length == 0) return "";
        string prefix = texts[0];
        foreach (var text in texts.Skip(1))
        {
            int limit = Math.Min(prefix.Length, text.Length);
            int index = 0;
            while (index < limit && prefix[index] == text[index]) index++;
            prefix = prefix[..index];
            if (prefix.Length == 0) return "";
        }
        int line = prefix.LastIndexOf('\n');
        if (line > 0) prefix = prefix[..line];
        return prefix.Length > 400 ? prefix[..400] + "…" : prefix;
    }

    /// <summary>The risk badge for a preview or a check. A blocked command cannot run at all.</summary>
    internal static string RiskLabel(string? risk) => risk switch
    {
        "low" => "低风险",
        "medium" => "中风险",
        "high" => "高风险 · 需要审批或 force",
        "blocked" => "禁止执行",
        _ => "风险未知"
    };

    /// <summary>Whether the run button should be offered at all, and why not when it should not.</summary>
    internal static (bool Allowed, string? Reason) CanRun(string? risk, bool force) => risk switch
    {
        "blocked" => (false, "该命令被策略禁止，任何客户端都无法执行"),
        "high" when !force => (true, "高风险：将生成审批请求，需在审批侧栏批准后才执行"),
        "high" => (true, null),
        null => (true, null),
        _ => (true, null)
    };

    /// <summary>A preview request body: one host, a list, or tags — exactly one of them.</summary>
    internal static object PreviewRequest(string command, string[] hosts, string? host, string[] tags, int? timeoutSecs)
    {
        if (hosts.Length > 0) return new { hosts, command, timeout_secs = timeoutSecs };
        if (tags.Length > 0) return new { tags, command, timeout_secs = timeoutSecs };
        return new { host, command, timeout_secs = timeoutSecs };
    }
}
