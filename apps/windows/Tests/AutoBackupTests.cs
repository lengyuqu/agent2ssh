using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using Agent2SSHNative;

internal static class AutoBackupTests
{
    internal static void Verify()
    {
        var target = new WebDavTarget("https://example.invalid", "fixture", "backup.a2s", true);
        Check(!target.Request().ContainsKey("sync_context"), "manual backup stays explicit");
        var automatic = target.Request(syncContext: true);
        Check(automatic["sync_context"]?.GetValue<bool>() == true && automatic.ContainsKey("expected_target"),
            "automatic requests include the checked destination and merge intent");
        Check(AutoBackupWrite.Refused(new DaemonApiException("unreachable before PUT", HttpStatusCode.FailedDependency, "webdav_check_failed")),
            "read-only failures can be retried on the next tick");
        VerifySchedule();
        VerifyProfile();
        VerifyMutationRoutes();
        Console.WriteLine("PASS WebDAV auto backup clock, change merging, durable result, target and mutation routes");
    }

    private static void VerifySchedule()
    {
        var clock = new TestClock();
        var schedule = new AutoBackupSchedule(clock);
        schedule.Note("主机");
        clock.Advance(TimeSpan.FromHours(1));
        Check(schedule.Take() == null, "disabled by default");

        schedule.Configure(true);
        clock.Advance(TimeSpan.FromMinutes(10) - TimeSpan.FromTicks(1));
        Check(schedule.Take() == null, "period may not fire early");
        clock.Advance(TimeSpan.FromTicks(1));
        Check(schedule.Take() == "十分钟周期" && schedule.Take() == null, "one backup at the ten-minute deadline");

        schedule.Note("主机");
        clock.Advance(TimeSpan.FromSeconds(1.9));
        schedule.Note("代理");
        clock.Advance(TimeSpan.FromSeconds(0.1));
        Check(schedule.Take() == null, "second change restarts the debounce");
        clock.Advance(TimeSpan.FromSeconds(1.9));
        Check(schedule.Take() == "多项配置变更" && !schedule.Queued, "changes combine into one upload");

        schedule.Note("密钥");
        schedule.Note("密钥");
        clock.Advance(TimeSpan.FromMinutes(11)); // Window was busy or disconnected.
        Check(schedule.Take() == "密钥" && schedule.Take() == null, "missed periodic deadline joins one deferred change");
        clock.Advance(TimeSpan.FromMinutes(10));
        Check(schedule.Take() == "十分钟周期", "period re-arms");

        schedule.Note("隧道");
        schedule.Configure(false);
        schedule.Configure(true);
        clock.Advance(TimeSpan.FromSeconds(2));
        Check(schedule.Take() == null, "changing the session discards the stale queued trigger");
    }

    private static void VerifyProfile()
    {
        string directory = Directory.CreateTempSubdirectory("a2s-b17-auto-model-").FullName;
        try
        {
            var first = new AutoBackupProfile(Directory.CreateDirectory(Path.Combine(directory, "first")).FullName);
            var other = new AutoBackupProfile(Directory.CreateDirectory(Path.Combine(directory, "other")).FullName);
            var timestamp = "2026-12-27T10:00:00Z";
            var view = new DesktopWebDavConfigView(true, true, "http://127.0.0.1:48111/dav", "fixture-account",
                "fixture/backup.json", true, true, new(true, true, "upload", true, null, timestamp,
                    1000, "fixture/backup.json", null, null, null));
            var target = view.Target;
            string hash = AutoBackupProfile.Fingerprint(target);
            foreach (var changed in new[]
            {
                target with { Url = "http://127.0.0.1:48112/dav" },
                target with { Username = "another-account" },
                target with { RemotePath = "fixture/other.json" },
                target with { Enabled = false }
            })
                Check(AutoBackupProfile.Fingerprint(changed) != hash, "consent binds all target fields");

            Check(first.Read() == AutoBackupPreference.Off && other.Read() == AutoBackupPreference.Off, "fresh profiles are off");
            var enabled = new AutoBackupPreference(hash, true, AutoBackupPause.None);
            using (var lease = first.Lock()) lease.Save(enabled);
            Check(first.Read() == enabled && other.Read() == AutoBackupPreference.Off, "consent is per configuration directory");

            using (var write = new AutoBackupWrite(first.Lock(), view))
            {
                var inFlight = first.Read();
                Check(!inFlight.Scheduled && inFlight.Pause == AutoBackupPause.OutcomeUnknown &&
                    inFlight.PendingTarget == hash && inFlight.PreviousStatusAt == timestamp, "mark uncertain before sending");
                bool blocked = false;
                try { using var competing = first.Lock(); }
                catch (IOException) { blocked = true; }
                Check(blocked, "a second writer cannot acquire a competing lock");
            }
            Check(first.Read().Pause == AutoBackupPause.OutcomeUnknown, "closing without a receipt preserves pause");
            using (var lease = first.Lock())
            {
                bool blocked = false;
                try { using var repeated = new AutoBackupWrite(lease, view); }
                catch (InvalidOperationException) { blocked = true; }
                Check(blocked, "a lost reply blocks replay across app sessions");
                lease.Save(enabled); // Simulate explicit recovery following readback.
            }
            using (var write = new AutoBackupWrite(first.Lock(), view))
                Check(write.Resolve(definitive: true) == enabled && first.Read() == enabled,
                    "a definitive response releases the durable pause");
            using (var write = new AutoBackupWrite(first.Lock(), view))
                Check(write.Resolve(definitive: true, targetChanged: true).Pause == AutoBackupPause.TargetChanged,
                    "HTTP 412 pauses the original consent");
            Check(!first.Read().Scheduled, "the changed target cannot schedule itself");
            string saved = File.ReadAllText(Path.Combine(directory, "first", "windows-webdav-auto-backup.v1.json"));
            Check(!saved.Contains(target.Url) && !saved.Contains(target.Username) && !saved.Contains(target.RemotePath),
                "persist only a fingerprint, not the target fields");
            using (var lease = first.Lock()) lease.Save(AutoBackupPreference.Off);
            Check(first.Read() == AutoBackupPreference.Off, "explicit disable clears consent");

            Check(AutoBackupWrite.Refused(new HttpRequestException(null, null, HttpStatusCode.PreconditionFailed)),
                "daemon precondition failure is definitive");
            Check(!AutoBackupWrite.Refused(new HttpRequestException(null, null, HttpStatusCode.BadGateway)) &&
                !AutoBackupWrite.Refused(new HttpRequestException(null, null, HttpStatusCode.RequestTimeout)) &&
                !AutoBackupWrite.Refused(new OperationCanceledException()), "lost or ambiguous response is never definitive");
        }
        finally { Directory.Delete(directory, recursive: true); }
    }

    private static void VerifyMutationRoutes()
    {
        foreach (var (method, path) in new[]
        {
            (HttpMethod.Put, "hosts"), (HttpMethod.Delete, "hosts/fixture"),
            (HttpMethod.Post, "host-groups"),
            (HttpMethod.Post, "proxies"),
            (HttpMethod.Post, "keys/generate"), (HttpMethod.Post, "keys/import"),
            (HttpMethod.Post, "forwards?via=fixture"),
            (HttpMethod.Delete, "forwards/fixture")
        })
            Check(DaemonClient.BackupMutationKind(method, path) != null, $"local mutation receipt {method} {path}");

        foreach (string path in new[] { "host-groups/fixture", "proxies/fixture", "keys/by-name/fixture" })
        {
            var deleted = JsonSerializer.SerializeToElement(new { removed = true });
            var noChange = JsonSerializer.SerializeToElement(new { removed = false });
            Check(DaemonClient.BackupMutationKind(HttpMethod.Delete, path, result: deleted) != null &&
                DaemonClient.BackupMutationKind(HttpMethod.Delete, path, result: noChange) == null,
                $"deletion of {path} requires a positive receipt");
        }

        var rule = new ForwardRule(Guid.NewGuid(), "fixture", "local", 0, "127.0.0.1", 22, null, null, null);
        var save = new ForwardControlRequest("save_current", Rule: rule, AutoStart: true);
        Check(DaemonClient.BackupMutationKind(HttpMethod.Post, "forwards/control", save,
            new ForwardSaveResult(rule, true)) != null, "saving a current tunnel is a persisted change");
        Check(DaemonClient.BackupMutationKind(HttpMethod.Post, "forwards/control", save,
            new ForwardSaveResult(rule, false)) == null, "a mismatched tunnel receipt is inconclusive");
        Check(DaemonClient.BackupMutationKind(HttpMethod.Post, "hosts/import", result: new[] { new HostEntry("fixture", "127.0.0.1") }) != null
            && DaemonClient.BackupMutationKind(HttpMethod.Post, "hosts/import", result: Array.Empty<HostEntry>()) == null,
            "a host import must actually add hosts");

        foreach (var (method, path) in new[]
        {
            (HttpMethod.Get, "hosts"), (HttpMethod.Post, "hosts/fixture/fingerprint"),
            (HttpMethod.Post, "webdav/push"), (HttpMethod.Post, "forwards/fixture/start"),
            (HttpMethod.Post, "forwards/fixture/stop"), (HttpMethod.Post, "forwards/control"),
            (HttpMethod.Post, "remote-workflow/peer/revision/instance/proxies"),
            (HttpMethod.Delete, "remote-workflow/peer/revision/instance/keys/by-name/test")
        })
            Check(DaemonClient.BackupMutationKind(method, path) == null, $"unrelated operation {method} {path}");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException("WebDAV auto backup: " + message);
    }

    private sealed class TestClock : TimeProvider
    {
        private long ticks;
        public override long TimestampFrequency => TimeSpan.TicksPerSecond;
        public override long GetTimestamp() => ticks;
        internal void Advance(TimeSpan time) => ticks += time.Ticks;
    }
}
