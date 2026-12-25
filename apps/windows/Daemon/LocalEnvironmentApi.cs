using System;
using System.Linq;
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
    string? Problem)
{
    internal bool Builtin => string.Equals(Source, "builtin", StringComparison.OrdinalIgnoreCase);

    /// <summary>The label shown in the target picker.</summary>
    internal string Label => Builtin
        ? $"本机 · {Id}{(Description.Length == 0 ? "" : $"（{Description}）")}"
        : $"本机 · {Id}{(Description.Length == 0 ? "" : $"（{Description}）")}{(Valid ? "" : " · 不可用")}";

    /// <summary>Why a definition cannot be used, or an empty string when it can.</summary>
    internal string Unusable => Valid ? "" : Problem ?? "定义无效";

    public override string ToString() => Label;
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
