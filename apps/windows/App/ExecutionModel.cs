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

    internal static ExecMultiResult[] RestoreRows(string[] targets, ExecMultiBatch batch)
    {
        var known = batch.Results.Select(item => item.Host).ToHashSet(StringComparer.Ordinal);
        var missing = targets.Where(host => !known.Contains(host)).ToArray();
        bool knownSkipped = batch.StoppedEarly && batch.Skipped == missing.Length &&
            batch.Results.All(item => item.Host != "unknown");
        return batch.Results.Concat(missing.Select(host => new ExecMultiResult(host, null,
            knownSkipped ? "已跳过（提前停止）" : "daemon 未返回该主机的结果"))).ToArray();
    }

    /// <summary>Line-oriented diff over captured output; bounds memory for very large outputs.</summary>
    internal static string LineDiff(string before, string after)
    {
        if (before == after) return "（相同）";
        var a = before.ReplaceLineEndings("\n").Split('\n');
        var b = after.ReplaceLineEndings("\n").Split('\n');
        if ((long)a.Length * b.Length > 1_000_000)
            return "输出较大：显示完整旧输出和新输出（未计算逐行匹配）\n- " +
                string.Join("\n- ", a) + "\n+ " + string.Join("\n+ ", b);
        var lcs = new int[a.Length + 1, b.Length + 1];
        for (int i = a.Length - 1; i >= 0; i--)
            for (int j = b.Length - 1; j >= 0; j--)
                lcs[i, j] = a[i] == b[j] ? lcs[i + 1, j + 1] + 1 : Math.Max(lcs[i + 1, j], lcs[i, j + 1]);
        var lines = new List<string>();
        int x = 0, y = 0;
        while (x < a.Length || y < b.Length)
        {
            if (x < a.Length && y < b.Length && a[x] == b[y]) { lines.Add("  " + a[x++]); y++; }
            else if (y < b.Length && (x == a.Length || lcs[x, y + 1] > lcs[x + 1, y])) lines.Add("+ " + b[y++]);
            else lines.Add("- " + a[x++]);
        }
        return string.Join("\n", lines);
    }

    internal static SharedHostRoute? ResolveEntryRoute(HostEntry requested, SharedHostRoute? bound,
        HostEntry[] hosts, HostProxy[] proxies)
    {
        var mapped = SharedHostRoute.Create(requested.Name, hosts, proxies);
        if (mapped == null || !SharedHostRoute.SameConnection(requested, mapped.Host) ||
            mapped.Profiles.Any(profile => hosts.Count(host => host.Name == profile.Name) != 1) ||
            mapped.Proxies.Any(proxy => proxies.Count(item => item.Id == proxy.Id) != 1) ||
            bound != null && (bound.Host.Name != requested.Name || !bound.Matches(hosts, proxies)))
            return null;
        return bound ?? mapped;
    }

    internal static string[] MatchingHosts(HostEntry[] hosts, string? group, string? tag) => hosts
        .Where(item => (group == null || item.Group == group) &&
            (tag == null || (item.Tags ?? []).Contains(tag, StringComparer.Ordinal)))
        .Select(item => item.Name).OrderBy(name => name, StringComparer.Ordinal).ToArray();

    // The wire risk is a classification. Only the service knows whether a specific target is prohibited.
    internal static string RiskLabel(string? risk) => risk switch
    {
        "low" => "低风险",
        "medium" => "中风险",
        "high" => "高风险",
        "blocked" => "极高风险",
        _ => "风险未知"
    };

    internal const string ForceHelp = "force 不能替代服务端要求的人工确认，也不能解除禁止规则。";

    internal static string ForceSummary(bool enabled) => enabled ? "force 已开启，服务端仍可能要求确认" : "force 已关闭";

    internal static string ApprovalNotice(RiskCheck check, bool force) => check switch
    {
        { RiskLevel: "blocked", RequiresApproval: false } => "当前服务禁止执行此命令，无法通过审批放行。",
        { RiskLevel: "blocked", RequiresApproval: true } => "此命令每次执行都需要人工确认。请在审批窗口核对目标和完整命令。",
        { RequiresApproval: true } => "按当前策略需要审批。请在主窗口核对请求。" + (force ? ForceHelp : ""),
        { RequiresApproval: false, RiskLevel: "high" } => "当前模式下预计无需审批。提交时仍会核对策略。",
        { RequiresApproval: null } => "仅提供风险等级。是否允许执行或需要审批，由目标服务决定。",
        _ => ""
    };

    internal static string BatchNotice(ExecPreview plan, bool force)
    {
        var denied = plan.Targets.Where(t => t.Blocked).Select(t => t.Host).ToArray();
        var critical = plan.Targets.Where(t => !t.Blocked && t.RiskLevel == "blocked").Select(t => t.Host).ToArray();
        var notices = new List<string>();
        if (denied.Length > 0) notices.Add($"禁止执行：{string.Join("、", denied)}");
        if (critical.Length > 0) notices.Add($"每次均需人工确认：{string.Join("、", critical)}");
        if ((plan.RequiresApproval && critical.Length == 0 && denied.Length == 0) ||
            plan.Targets.Any(t => !t.Blocked && t.RiskLevel == "high"))
            notices.Add("部分目标可能需要审批，请核对各主机的请求。");
        if (force && notices.Count > 0) notices.Add(ForceHelp);
        return notices.Count > 0 ? string.Join("  ", notices) : string.Join("；", plan.Warnings);
    }

    /// <summary>A preview request body: one host, a list, or tags — exactly one of them.</summary>
    internal static object PreviewRequest(string command, string[] hosts, string? host, string[] tags, int? timeoutSecs)
    {
        if (hosts.Length > 0) return new { hosts, command, timeout_secs = timeoutSecs };
        if (tags.Length > 0) return new { tags, command, timeout_secs = timeoutSecs };
        return new { host, command, timeout_secs = timeoutSecs };
    }
}

internal enum ExecutionDraftChoice { Keep, StartNew, Carry }

internal sealed record ExecutionDraftInput(string Command, string Stdin, bool FileInput, string StdinPath,
    string Timeout, string OutputLimit, bool Force, bool HasPreview)
{
    internal bool HasDraft => Command.Length != 0 || Stdin.Length != 0 || FileInput || StdinPath.Length != 0 ||
        Timeout.Length != 0 || OutputLimit.Length != 0 || Force || HasPreview;

    internal bool RequiresChoice(bool samePosition, string? prefill) =>
        HasDraft && (!samePosition || prefill != null && prefill != Command);

    internal static string NextCommand(string current, string? prefill, ExecutionDraftChoice choice) =>
        choice == ExecutionDraftChoice.Keep ? current :
        prefill ?? (choice == ExecutionDraftChoice.StartNew ? "" : current);
}


internal enum ExecutionBatchChoice { Cancel, Visible, All }

internal sealed record ExecutionBatchSelection(string[] All, string[] Visible)
{
    internal static ExecutionBatchSelection Create(IEnumerable<string> selected, IEnumerable<string> shown)
    {
        var all = selected.Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).ToArray();
        return new(all, all.Intersect(shown, StringComparer.Ordinal).ToArray());
    }

    internal bool SameAs(ExecutionBatchSelection other) => All.SequenceEqual(other.All, StringComparer.Ordinal) &&
        Visible.SequenceEqual(other.Visible, StringComparer.Ordinal);
}

internal sealed class ExecutionBatchScope
{
    private readonly ExecutionBatchSelection selection;
    internal ExecutionBatchChoice Choice { get; }
    internal SharedHostRoute[] AllRoutes { get; }
    internal string[] Targets { get; }
    internal ExpectedExecRoute[] Routes { get; }
    internal string Label => Choice == ExecutionBatchChoice.Visible ? "仅可见" : "全部已选";

    private ExecutionBatchScope(ExecutionBatchSelection selection, SharedHostRoute[] routes, ExecutionBatchChoice choice)
    {
        this.selection = selection;
        Choice = choice;
        AllRoutes = routes;
        Targets = choice == ExecutionBatchChoice.Visible ? selection.Visible : selection.All;
        Routes = routes.Where(route => Targets.Contains(route.Host.Name, StringComparer.Ordinal))
            .Select(route => route.Expectation).ToArray();
    }

    internal static ExecutionBatchScope? Create(ExecutionBatchSelection selection, SharedHostRoute[] routes,
        ExecutionBatchChoice choice)
    {
        if (choice == ExecutionBatchChoice.Cancel || selection.All.Length == 0 ||
            choice == ExecutionBatchChoice.Visible && selection.Visible.Length == 0 ||
            !selection.All.SequenceEqual(routes.Select(route => route.Host.Name), StringComparer.Ordinal)) return null;
        return new(selection, routes, choice);
    }

    internal bool IsCurrent(ExecutionBatchSelection selected, HostEntry[] hosts, HostProxy[] proxies) =>
        selection.SameAs(selected) && AllRoutes.All(route => route.Matches(hosts, proxies));

    internal ExecMultiRequest Request(string command, bool force, int? timeout) =>
        new(Targets, command, force, timeout) { ExpectedRoutes = Routes };

    internal object Preview(string command, int? timeout) => ExecutionModel.PreviewRequest(command, Targets, null, [], timeout);
}
