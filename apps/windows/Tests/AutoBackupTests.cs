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
        VerifySchedule();
        VerifyMutationRoutes();
        Console.WriteLine("PASS WebDAV auto backup clock, change merging, target and mutation routes");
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
        Check(schedule.NextTick == TimeSpan.FromMilliseconds(100), "last tick lands on the change deadline");
        schedule.Note("代理");
        Check(schedule.NextTick == TimeSpan.FromMilliseconds(350), "a new edit moves the deadline");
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

        var enabled = new AutoBackupPreference("local", true, AutoBackupPause.None,
            Dataset: Guid.NewGuid(), Scope: ["snippet"]);
        DaemonEvent Changed(params string[] kinds) => new(Guid.NewGuid(), "webdav_local_changed",
            DateTimeOffset.UtcNow, JsonSerializer.SerializeToElement(new { kinds }));
        schedule.NoteLocalChange(Changed("credential"), enabled);
        schedule.NoteLocalChange(Changed("snippet"), AutoBackupPreference.Off);
        schedule.NoteLocalChange(Changed("snippet"), enabled with { Pause = AutoBackupPause.OutcomeUnknown });
        Check(!schedule.Queued, "ignore disabled, paused and excluded scopes");
        schedule.NoteLocalChange(Changed("snippet"), enabled);
        clock.Advance(TimeSpan.FromMilliseconds(1900));
        schedule.NoteLocalChange(Changed("credential", "snippet"), enabled);
        clock.Advance(TimeSpan.FromMilliseconds(1999));
        Check(schedule.Queued && schedule.Take() == null, "debounce from the last in-scope event");
        clock.Advance(TimeSpan.FromMilliseconds(1));
        Check(schedule.Take() != null && !schedule.Queued, "one automatic check per burst");

        schedule.Note("隧道");
        schedule.Configure(false);
        schedule.Configure(true);
        clock.Advance(TimeSpan.FromSeconds(2));
        Check(schedule.Take() == null, "changing the session discards the stale queued trigger");

        clock.Advance(TimeSpan.FromSeconds(597));
        schedule.NoteLocalChange(Changed("snippet"), enabled);
        clock.Advance(TimeSpan.FromSeconds(1));
        Check(schedule.Take() == null, "a periodic check cannot shorten the debounce");
        clock.Advance(TimeSpan.FromSeconds(1));
        Check(schedule.Take() != null && schedule.Take() == null, "only one check when the clocks overlap");
        clock.Advance(TimeSpan.FromSeconds(599));
        Check(schedule.Take() == "十分钟周期", "the next periodic deadline stays on its original cadence");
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
            (HttpMethod.Post, "forwards/fixture/start"),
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
