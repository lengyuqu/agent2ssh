using System;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// One AI harness the daemon knows how to install the agent2ssh skill into. The three states the
/// UI has to distinguish are all derivable from this record: not detected, installed, and
/// installed-but-outdated.
/// </summary>
internal sealed record SkillIntegration(
    [property: JsonPropertyName("harness_id")] string HarnessId,
    string Name,
    bool Detected,
    [property: JsonPropertyName("installed_version")] string? InstalledVersion,
    [property: JsonPropertyName("bundled_version")] string BundledVersion,
    bool Updatable,
    [property: JsonPropertyName("install_path")] string? InstallPath)
{
    internal bool Installed => InstalledVersion != null;

    /// <summary>Not detected / detected not installed / installed / can update — matches MCP wording.</summary>
    public string StateLabel => State + (!Detected && Installed ? " · 未检测到安装" : "");
    internal string State => Installed
        ? (Updatable ? "已安装，可更新" : "已是最新")
        : (Detected ? "已检测，未安装" : "未检测到安装");

    internal string Version => InstalledVersion is { } installed
        ? $"{installed}{(Updatable ? $" → {BundledVersion}" : "")}"
        : BundledVersion;

    public override string ToString() => $"{Name} · {State}";
}

/// <summary>
/// PW13 / F45. Installing writes the whole embedded skill — `SKILL.md` plus its references — so
/// the harness gets a working skill rather than a lone entry file.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<SkillIntegration[]> Skills(CancellationToken ct) =>
        ReadReview<SkillIntegration[]>("integrations/skills", ct);

    internal Task<SkillIntegration> InstallSkill(string harnessId, CancellationToken ct) =>
        Manage<SkillIntegration>(HttpMethod.Post, "integrations/skills/install",
            new { harness_id = harnessId }, ct);

    internal Task<SkillIntegration> UninstallSkill(string harnessId, CancellationToken ct) =>
        Manage<SkillIntegration>(HttpMethod.Delete,
            $"integrations/skills/{Uri.EscapeDataString(harnessId)}", null, ct);
}
