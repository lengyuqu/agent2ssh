using System;
using System.Linq;
using System.IO;
using System.Diagnostics;
using System.Text;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// One exec target on this machine. The daemon lists built-ins and the custom `local:<id>`
/// environments from `environments.toml` in one array, and a definition that failed validation
/// still appears — with `valid: false` and a reason — so the UI can show it disabled instead of
/// silently hiding a definition the user wrote.
/// </summary>
internal sealed record LocalEnvironment(
    string Id,
    string Base,
    string Description,
    [property: JsonPropertyName("env_count")] int EnvCount,
    string Source,
    bool Valid,
    string? Problem,
    bool? Available = null,
    [property: JsonPropertyName("availability_problem")] string? AvailabilityProblem = null,
    [property: JsonPropertyName("terminal_available")] bool? TerminalAvailable = null,
    [property: JsonPropertyName("terminal_problem")] string? TerminalProblem = null)
{
    // Exec validity and PTY availability are independent. Missing L2 fields
    // from an older daemon must never enable a named terminal.
    internal string? TerminalDisabledReason =>
        !Valid || Available != true || TerminalAvailable != true
            ? new[] { TerminalProblem, AvailabilityProblem, Problem }.FirstOrDefault(p => !string.IsNullOrWhiteSpace(p))
                ?? "当前服务未确认该环境可用于交互终端"
            : !LocalTerminalCatalog.IsNamedId(Id) ? "环境标识无效" : null;

    internal bool Builtin => string.Equals(Source, "builtin", StringComparison.OrdinalIgnoreCase);

    /// <summary>The label shown in the target picker.</summary>
    internal string Label => Builtin
        ? $"本机 · {Id}{(Description.Length == 0 ? "" : $"（{Description}）")}"
        : $"本机 · {Id}{(Description.Length == 0 ? "" : $"（{Description}）")}{(Valid ? "" : " · 不可用")}";

    /// <summary>Why a definition cannot be used, or an empty string when it can.</summary>
    internal string Unusable => Valid ? "" : Problem ?? "定义无效";

    public override string ToString() => Label;
}

// Deliberately stores neither input nor the shell's environment. A previous
// session is only an offline, explicit reopen action within the same service.
internal sealed record LocalShellBookmark(string ConfigDirectory, Guid Instance, string Id)
{
    internal bool SameDirectory(DaemonClient? source) => source != null && LocalTerminalCatalog.IsNamedId(Id) &&
        string.Equals(ConfigDirectory, source.BackupConfigDirectory, StringComparison.OrdinalIgnoreCase);

    internal bool Matches(DaemonClient? source) => SameDirectory(source) && Instance != Guid.Empty &&
        Instance == source?.DiscoveryInstanceId;
}

internal static class LocalTerminalCatalog
{
    internal static string LocalTargetLabel(string id, string? shell) => id == "local"
        ? $"本机 · {shell ?? "默认 Shell"}"
        : shell == null ? $"本机 · {id}" : $"本机 · {id} · {shell}";

    // Match Windows built-ins, user definition IDs and exact daemon-provided
    // WSL distribution IDs. Never turn an exec-only container into a shell.
    internal static bool IsNamedId(string? id)
    {
        if (id == null || !id.StartsWith("local:", StringComparison.Ordinal)) return false;
        string suffix = id[6..];
        if (suffix.StartsWith("wsl:", StringComparison.Ordinal))
        {
            string distro = suffix[4..];
            return distro.Length > 0 && distro.Trim() == distro && !distro.Contains(':') && !distro.Any(char.IsControl);
        }
        return suffix.Length is >= 1 and <= 32 && suffix[0] is not ('-' or '_') &&
            suffix.All(c => char.IsAsciiLetterLower(c) || char.IsAsciiDigit(c) || c is '-' or '_') &&
            suffix is not ("local" or "default" or "zsh" or "bash" or "sh" or "dash" or "powershell" or "vsdev"
                or "docker" or "apple" or "wslc" or "kubernetes");
    }

    internal static LocalEnvironment[] Choices(LocalEnvironment[] rows) => rows
        .Where(row => row.Id != "local")
        .GroupBy(row => row.Id, StringComparer.Ordinal)
        // The daemon keeps the first valid definition and may also return
        // diagnostics for that same id. Only two *valid* rows are ambiguous.
        .SelectMany(group => group.Count(row => row.Valid) > 1
            ? group.Select(row => row with { TerminalAvailable = false, TerminalProblem = "环境标识重复，请刷新或修正配置" })
            : group.AsEnumerable())
        .OrderByDescending(row => row.Builtin)
        .ThenBy(row => row.Id, StringComparer.Ordinal).ToArray();

    internal static LocalEnvironment Require(LocalEnvironment[] rows, string id)
    {
        var row = rows.FirstOrDefault(r => r.Id == id && r.Valid) ?? rows.FirstOrDefault(r => r.Id == id)
            ?? throw new InvalidDataException($"环境 {id} 已删除或更名，请重新选择。");
        if (row.TerminalDisabledReason is { } problem)
            throw new InvalidDataException($"环境 {id} 无法启动 · {problem}");
        return row;
    }
}

/// <summary>The route wraps the array in an object, so this is the envelope it returns.</summary>
internal sealed record LocalEnvironmentList(LocalEnvironment[] Environments);

/// <summary>
/// PW16 / F31. `POST /local-exec` already existed; this is the list that feeds its target picker.
/// </summary>
internal sealed partial class DaemonClient
{
    internal async Task<LocalEnvironment[]> LocalEnvironments(CancellationToken ct)
    {
        var list = await ReadReview<LocalEnvironmentList>("local-environments", ct).ConfigureAwait(false);
        return list.Environments ?? [];
    }
    /// <summary>Augment the daemon catalog with distributions confirmed by Windows itself.
    /// The daemon catalog lists local:wsl but does not enumerate local:wsl:&lt;distro&gt;.</summary>
    internal async Task<LocalEnvironment[]> ExecutionEnvironments(CancellationToken ct)
    {
        var catalog = await LocalEnvironments(ct).ConfigureAwait(false);
        try
        {
            using var process = new Process { StartInfo = new ProcessStartInfo
            {
                FileName = "wsl.exe", Arguments = "--list --quiet", UseShellExecute = false,
                CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = Encoding.Unicode, StandardErrorEncoding = Encoding.Unicode
            }};
            if (!process.Start()) return catalog;
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeout.CancelAfter(TimeSpan.FromSeconds(5));
            var output = process.StandardOutput.ReadToEndAsync(timeout.Token);
            var error = process.StandardError.ReadToEndAsync(timeout.Token);
            try { await process.WaitForExitAsync(timeout.Token).ConfigureAwait(false); }
            catch (OperationCanceledException)
            {
                try { process.Kill(entireProcessTree: true); } catch (InvalidOperationException) { }
                ct.ThrowIfCancellationRequested();
                return catalog;
            }
            var text = await output.ConfigureAwait(false);
            _ = await error.ConfigureAwait(false);
            if (process.ExitCode != 0) return catalog;
            var known = catalog.Select(item => item.Id).ToHashSet(StringComparer.Ordinal);
            var distros = text.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries)
                .Select(name => name.Trim().TrimStart('\ufeff'))
                .Where(name => name.Length > 0 && known.Add("local:wsl:" + name))
                .Select(name => new LocalEnvironment("local:wsl:" + name, "wsl", "WSL 发行版", 0,
                    "builtin", true, null));
            return catalog.Concat(distros).ToArray();
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception) { return catalog; }
    }

}
