using System;
using System.Linq;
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
}
