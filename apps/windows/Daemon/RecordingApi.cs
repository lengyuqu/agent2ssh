using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// The opt-in recording switch. Recording stays off until it is turned on, because terminal output
/// can contain secrets.
/// </summary>
internal sealed record RecordingConfig(bool Enabled);

/// <summary>
/// One asciicast v2 recording. The struct is `rename_all = "camelCase"` on the wire, so the
/// property names here are the wire names, not the Rust field names.
/// </summary>
internal sealed record RecordingInfo(
    [property: JsonPropertyName("id")] Guid Id,
    string Host,
    [property: JsonPropertyName("createdAt")] DateTimeOffset CreatedAt,
    [property: JsonPropertyName("durationSeconds")] double DurationSeconds,
    int Width,
    int Height,
    [property: JsonPropertyName("sizeBytes")] long SizeBytes,
    [property: JsonPropertyName("localShell")] string? LocalShell = null)
{
    public string Target => !string.IsNullOrWhiteSpace(LocalShell) &&
        (Host == "local" || Host.StartsWith("local:", StringComparison.Ordinal) && Host.Length > 6)
        ? LocalTerminalCatalog.LocalTargetLabel(Host, LocalShell) : Host;

    public string DisplayMeta =>
        $"{CreatedAt.ToLocalTime():MM-dd HH:mm} · {FormatDuration(DurationSeconds)} · " +
        $"{Width}×{Height} · {ForwardStatus.Bytes(SizeBytes)}";

    internal string Detail =>
        $"{Target} · {DisplayMeta}";

    internal static string FormatDuration(double seconds) => seconds < 60
        ? $"{seconds:N1}s"
        : $"{(int)(seconds / 60)}m{seconds % 60:00}s";

    public override string ToString() => Detail;
}

/// <summary>A recording read back whole: metadata plus the verbatim asciicast body.</summary>
internal sealed record RecordingContent(RecordingInfo Info, string Content);

/// <summary>One asciicast v2 frame: the time offset in seconds and the bytes written then.</summary>
internal sealed record CastFrame(double Time, string Data);

/// <summary>
/// PW20 / F66. Parses and replays asciicast v2 JSONL without touching the daemon.
///
/// The format is one JSON object per line: a header with `version`/`width`/`height`, then
/// `[time, "o", data]` output frames. Only output frames are replayed; input frames (`"i"`) are
/// skipped because replaying them would type into nothing.
/// </summary>
internal static class CastModel
{
    /// <summary>Parses the header and the output frames. A malformed line is skipped, not fatal.</summary>
    internal static (int Width, int Height, List<CastFrame> Frames) Parse(string body)
    {
        int width = 0, height = 0;
        var frames = new List<CastFrame>();
        foreach (var line in body.Split('\n', StringSplitOptions.RemoveEmptyEntries))
        {
            var text = line.Trim();
            if (text.Length == 0) continue;
            try
            {
                using var document = JsonDocument.Parse(text);
                var root = document.RootElement;
                if (root.ValueKind == JsonValueKind.Object)
                {
                    // The header line.
                    if (root.TryGetProperty("width", out var w) && w.TryGetInt32(out var parsedWidth)) width = parsedWidth;
                    if (root.TryGetProperty("height", out var h) && h.TryGetInt32(out var parsedHeight)) height = parsedHeight;
                    continue;
                }
                if (root.ValueKind != JsonValueKind.Array || root.GetArrayLength() < 3) continue;
                if (!root[0].TryGetDouble(out double time)) continue;
                if (root[1].ValueKind != JsonValueKind.String) continue;
                // Only "o" (output) is replayed; "i" is input and "r" is a resize marker.
                if (root[1].GetString() != "o") continue;
                if (root[2].ValueKind != JsonValueKind.String) continue;
                frames.Add(new CastFrame(time, root[2].GetString() ?? ""));
            }
            catch (JsonException)
            {
                // A truncated final line is expected when a recording was cut short.
            }
        }
        frames.Sort((left, right) => left.Time.CompareTo(right.Time));
        return (width, height, frames);
    }

    /// <summary>The frames whose offset is at or before <paramref name="position"/>.</summary>
    internal static IEnumerable<CastFrame> UpTo(List<CastFrame> frames, double position) =>
        frames.Where(frame => frame.Time <= position + 0.0001);

    /// <summary>
    /// The bytes to feed for a jump from <paramref name="from"/> to <paramref name="to"/>. A
    /// forward jump replays everything in between; a backward jump needs the screen rebuilt from
    /// the start, which the caller does by clearing and replaying from zero.
    /// </summary>
    /// <summary>
    /// The frames in (from, to], plus the frame at exactly `from` when `includeStart` is set.
    /// A recording's first frame usually sits at time 0, and both the first play and every
    /// backward rebuild start feeding from 0 — so that boundary frame has to be included there,
    /// while a normal forward step must not replay the frame it already consumed.
    /// </summary>
    internal static string Between(List<CastFrame> frames, double from, double to, bool includeStart = false) =>
        string.Concat(frames
            .Where(frame => (includeStart ? frame.Time >= from - 0.0001 : frame.Time > from + 0.0001)
                            && frame.Time <= to + 0.0001)
            .Select(frame => frame.Data));

    internal static double Total(List<CastFrame> frames) => frames.Count == 0 ? 0 : frames[^1].Time;

    /// <summary>One feed of a replay: whether to rebuild first, the bytes to write, and the new cursor.</summary>
    internal sealed record FeedStep(bool Rebuild, string Chunk, double NextFed);

    /// <summary>
    /// The decision the replay window makes for one step, kept here so a test can drive the real
    /// path instead of a hand-built call. A backward seek rebuilds from zero, and both the first
    /// play and that rebuild start at zero — so the frame at time 0 must be included there, while
    /// a normal forward step must not replay the frame it already consumed.
    /// </summary>
    internal static FeedStep Step(List<CastFrame> frames, double lastFed, double target)
    {
        // A target at or before the cursor means the screen has to be rebuilt: a VT cannot
        // rewind, and landing exactly on the cursor still means "show me this moment again".
        bool rebuild = target <= lastFed;
        double from = rebuild ? 0 : lastFed;
        string chunk = Between(frames, from, target, includeStart: rebuild || lastFed == 0);
        return new FeedStep(rebuild, chunk, target);
    }
}

/// <summary>
/// The daemon's own health snapshot. `capabilities` is what decides whether a P1/P2 entry is
/// shown at all, so this record is also the source of truth for capability gating.
/// </summary>
internal sealed record DaemonHealth(
    bool Ok, string Version, int Pid, long UptimeSecs, string ConfigDir,
    [property: JsonPropertyName("ssh_available")] bool SshAvailable,
    [property: JsonPropertyName("embedded_ssh_available")] bool EmbeddedSshAvailable,
    [property: JsonPropertyName("config_dir_available")] bool ConfigDirAvailable,
    string[] Capabilities)
{
    internal bool SecretsAvailable => Capabilities.Contains("secrets.unlock");
}

/// <summary>PW20: the recording routes. All of them require the unrestricted admin token.</summary>
internal sealed partial class DaemonClient
{
    /// <summary>The health snapshot, including the capability list the UI gates on.</summary>
    internal Task<DaemonHealth> Health(CancellationToken ct) => ReadReview<DaemonHealth>("health", ct);

    internal Task<RecordingConfig> RecordingConfig(CancellationToken ct) =>
        ReadReview<RecordingConfig>("recordings/config", ct);

    internal Task<RecordingConfig> SetRecording(bool enabled, CancellationToken ct) =>
        Manage<RecordingConfig>(HttpMethod.Put, "recordings/config", new { enabled }, ct);

    internal Task<RecordingInfo[]> Recordings(CancellationToken ct) =>
        ReadReview<RecordingInfo[]>("recordings", ct);

    internal Task<RecordingContent> Recording(Guid id, CancellationToken ct) =>
        ReadReview<RecordingContent>($"recordings/{id:D}", ct);

    /// <summary>
    /// Deletes one recording. The route requires the literal `confirm=delete`, which is its own
    /// guard against an accidental call — so this is only reached from a confirmed action.
    /// </summary>
    internal Task<RecordingInfo> DeleteRecording(Guid id, CancellationToken ct) =>
        Manage<RecordingInfo>(HttpMethod.Delete, $"recordings/{id:D}?confirm=delete", null, ct);
}
