using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;

namespace Agent2SSHNative;

internal sealed class AutoBackupSchedule(TimeProvider clock)
{
    private static readonly TimeSpan Interval = TimeSpan.FromMinutes(10);
    private static readonly TimeSpan Debounce = TimeSpan.FromSeconds(2);
    private TimeSpan? periodicDue, changeDue;
    private string? change;
    private readonly long started = clock.GetTimestamp();
    private TimeSpan Now => clock.GetElapsedTime(started);

    internal bool Queued => changeDue.HasValue;

    // Keep ordinary UI refreshes inexpensive, but align the last tick with the
    // earlier of the next refresh and the effective sync deadline.
    internal TimeSpan NextTick
    {
        get
        {
            var refresh = TimeSpan.FromMilliseconds(350);
            if ((changeDue ?? periodicDue) is not { } deadline) return refresh;
            var remaining = deadline - Now;
            if (remaining <= TimeSpan.Zero || remaining >= refresh) return refresh;
            return remaining < TimeSpan.FromMilliseconds(16) ? TimeSpan.FromMilliseconds(16) : remaining;
        }
    }
    internal void Configure(bool enabled)
    {
        if (enabled) periodicDue ??= Now + Interval;
        else
        {
            periodicDue = changeDue = null;
            change = null;
        }
    }

    internal const string ChangeCapability = "webdav.local_changes.v1";

    internal void NoteLocalChange(DaemonEvent evt, AutoBackupPreference preference)
    {
        if (evt.EventType != "webdav_local_changed" || !preference.Scheduled ||
            preference.Scope is not { } scope || evt.Data.ValueKind != JsonValueKind.Object ||
            !evt.Data.TryGetProperty("kinds", out var kinds) || kinds.ValueKind != JsonValueKind.Array) return;
        if (kinds.EnumerateArray().Any(kind => kind.ValueKind == JsonValueKind.String &&
            scope.Contains(kind.GetString(), StringComparer.Ordinal)))
            Note("本机同步内容变更");
    }

    internal void Note(string reason)
    {
        if (!periodicDue.HasValue) return;
        change = change == null || change == reason ? reason : "多项配置变更";
        changeDue = Now + Debounce;
    }

    internal string? Take()
    {
        var now = Now;
        if (periodicDue is not { } cycle || (changeDue ?? cycle) > now) return null;

        string reason = change ?? "十分钟周期";
        changeDue = null;
        change = null;
        if (cycle <= now)
            periodicDue = cycle + Interval * (1 + (long)((now - cycle) / Interval));
        return reason;
    }
}

internal enum AutoBackupPause { None, TargetChanged, OutcomeUnknown }

internal sealed record AutoBackupPreference(string? Target, bool Enabled, AutoBackupPause Pause,
    string? PendingTarget = null, string? PreviousStatusAt = null,
    Guid? Dataset = null, string[]? Scope = null, string? DatasetService = null)
{
    internal static AutoBackupPreference Off { get; } = new(null, false, AutoBackupPause.None);
    internal bool Scheduled => Dataset.HasValue && Enabled && Pause == AutoBackupPause.None;
}

internal sealed class AutoBackupProfile(string directory)
{
    private string PreferencePath => Path.Combine(directory, "windows-webdav-auto-backup.v1.json");

    internal AutoBackupPreference Read()
    {
        try
        {
            using var stream = new FileStream(PreferencePath, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
            var preference = JsonSerializer.Deserialize<AutoBackupPreference>(stream);
            if (preference == null || !Enum.IsDefined(preference.Pause) ||
                (preference.Enabled && !ValidDigest(preference.Target)) ||
                (preference.Dataset.HasValue && (preference.Dataset == Guid.Empty ||
                    !DatasetModel.ValidScope(preference.Scope) || !ValidDigest(preference.DatasetService))) ||
                (preference.Pause == AutoBackupPause.OutcomeUnknown && !ValidDigest(preference.PendingTarget)))
                throw new InvalidDataException("自动备份偏好无效。");
            return preference.Dataset.HasValue ? preference : AutoBackupPreference.Off;
        }
        catch (FileNotFoundException) { return AutoBackupPreference.Off; }
        catch (JsonException ex) { throw new InvalidDataException("自动备份偏好无效。", ex); }
    }

    private static bool ValidDigest(string? value) => value is { Length: 64 } && value.All(Uri.IsHexDigit);

    internal Lease Lock() => new(this, new FileStream(PreferencePath + ".lock",
        FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None));

    internal sealed class Lease(AutoBackupProfile profile, FileStream ownership) : IDisposable
    {
        internal AutoBackupPreference Read() => profile.Read();

        internal void Save(AutoBackupPreference preference)
        {
            string temporary = profile.PreferencePath + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    JsonSerializer.Serialize(stream, preference);
                    stream.Flush(flushToDisk: true);
                }
                File.Move(temporary, profile.PreferencePath, overwrite: true);
            }
            finally { File.Delete(temporary); }
        }

        public void Dispose() => ownership.Dispose();
    }
}
