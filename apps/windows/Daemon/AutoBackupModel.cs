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
    internal void Configure(bool enabled)
    {
        if (enabled) periodicDue ??= Now + Interval;
        else
        {
            periodicDue = changeDue = null;
            change = null;
        }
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
        if (cycle <= now) periodicDue = now + Interval;
        return reason;
    }
}

internal enum AutoBackupPause { None, TargetChanged, OutcomeUnknown }

internal sealed record AutoBackupPreference(string? Target, bool Enabled, AutoBackupPause Pause,
    string? PendingTarget = null, string? PreviousStatusAt = null,
    Guid? Dataset = null, string[]? Scope = null, string? DatasetService = null)
{
    internal static AutoBackupPreference Off { get; } = new(null, false, AutoBackupPause.None);
    internal bool Scheduled => Enabled && Pause == AutoBackupPause.None;
}

internal sealed class AutoBackupProfile(string directory)
{
    private string PreferencePath => Path.Combine(directory, "windows-webdav-auto-backup.v1.json");

    internal static string Fingerprint(WebDavTarget target) =>
        Convert.ToHexString(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(target)));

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
            return preference;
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

internal sealed class AutoBackupWrite : IDisposable
{
    private readonly AutoBackupProfile.Lease lease;
    private readonly AutoBackupPreference previous;
    private readonly AutoBackupPreference pending;
    private bool completed;

    internal AutoBackupWrite(AutoBackupProfile.Lease lease, DesktopWebDavConfigView view)
    {
        this.lease = lease;
        previous = lease.Read();
        if (previous.Pause == AutoBackupPause.OutcomeUnknown)
            throw new InvalidOperationException("请先回查上次 WebDAV 写入结果。");
        pending = previous with
        {
            Pause = AutoBackupPause.OutcomeUnknown,
            PendingTarget = AutoBackupProfile.Fingerprint(view.Target),
            PreviousStatusAt = view.Status.LastSyncAt
        };
        lease.Save(pending);
    }

    internal AutoBackupPreference Resolve(bool definitive, bool targetChanged = false)
    {
        var next = !definitive ? pending : targetChanged && previous.Scheduled
            ? previous with { Pause = AutoBackupPause.TargetChanged }
            : previous;
        if (definitive) lease.Save(next);
        completed = true;
        return next;
    }

    // A lost response or interruption keeps the marker on disk even if the owning window exits.
    public void Dispose() => lease.Dispose();

    internal bool Completed => completed;

    internal static bool Refused(Exception? error) => error is DaemonApiException { Code: "webdav_check_failed" } || error is HttpRequestException
    {
        StatusCode: HttpStatusCode.BadRequest or HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or
            HttpStatusCode.NotFound or HttpStatusCode.Conflict or HttpStatusCode.PreconditionFailed or
            HttpStatusCode.RequestEntityTooLarge or HttpStatusCode.TooManyRequests
    };
}
