using System;
using Agent2SSHNative;

internal static class RegisteredSettingsTests
{
    internal static void Verify()
    {
        var local = Health("C:/fixture/local", 1001);
        var remote = Health("D:/fixture/peer", 1002);
        var target = new RegisteredSettingsBinding("peer / west", new string('a', 64), local, remote, true, true);
        Check(target.Prefix == $"remote-workflow/peer%20%2F%20west/{target.Registry}/{remote.InstanceId:D}/", "bound path");
        Check(target.SameTarget(target with { Remote = remote with { UptimeSecs = 31 } }), "stable instance");
        Check(!target.SameTarget(target with { Alias = "other alias" }), "alias changed");
        Check(!target.SameTarget(target with { Registry = new('b', 64) }), "registry changed");
        Check(!target.SameTarget(target with { Local = local with { InstanceId = Guid.NewGuid() } }), "local instance changed");
        Check(!target.SameTarget(target with { Remote = remote with { InstanceId = Guid.NewGuid() } }), "peer instance changed");
        Check(!target.SameTarget(target with { Remote = remote with { ConfigDir = "D:/other" } }), "peer profile changed");

        var plain = target with { Trusted = false };
        plain.RequireScope(recording: false);
        Reject<InvalidOperationException>(() => plain.RequireScope(recording: true), "plain transport for recording");
        Reject<MonitorReadException>(() => (target with { CanManage = false }).RequireScope(recording: false), "scoped token");
        Reject<MonitorReadException>(() => (target with { Remote = remote with { Capabilities = ["remote.workflow"] } })
            .RequireScope(recording: false), "older peer");

        var stamp = new DateTimeOffset(2026, 12, 27, 8, 0, 0, TimeSpan.Zero);
        var item = new ConfigSnapshotInfo("sync-initial", "baseline", stamp, ["hosts.json"]);
        var rollback = new ConfigSnapshotInfo("sync-rollback", "pre-restore", stamp, ["hosts.json"]);
        var existing = new ConfigSnapshotInfo("sync-earlier", "pre-restore", stamp, []);
        var before = new RegisteredSettingsData([item, existing], null, []);
        var copied = before with { Snapshots = [item with { Files = ["hosts.json"] }] };
        var changed = before with { Snapshots = [item with { Files = ["policy.toml"] }] };
        var restore = new RegisteredSettingsChange(RegisteredSettingsAction.RestoreSnapshot, Snapshot: item);
        Check(restore.TargetMatches(before, copied) && !restore.TargetMatches(before, changed), "pin selected manifest");
        var confirmation = restore.Describe(target);
        Check(confirmation.Contains(target.Alias) && confirmation.Contains(remote.ConfigDir) && confirmation.Contains(item.Id),
            "confirm source, directory and object");
        var observation = restore.Observe(before, before with { Snapshots = [item, existing, rollback] });
        Check(observation.Contains(rollback.Id) && !observation.Contains(existing.Id) && observation.Contains("无法确认"),
            "qualify restore observation without a receipt");
        var delete = new RegisteredSettingsChange(RegisteredSettingsAction.DeleteSnapshot, Snapshot: item);
        Check(delete.Observe(before, before with { Snapshots = [existing] }).Contains("已无"), "deleted snapshot observation");
        var create = new RegisteredSettingsChange(RegisteredSettingsAction.CreateSnapshot);
        Check(create.Observe(before, before with { Snapshots = [existing, new("sync-manual", "manual", stamp, [])] })
            .Contains("sync-manual"), "discover default-labelled snapshot");

        var recording = new RecordingInfo(Guid.NewGuid(), "peer-host", stamp, 2, 80, 24, 140);
        var recorded = new RegisteredSettingsData([], new(false), [recording]);
        var newerRecording = recorded with { Recordings = [recording with { SizeBytes = 150 }] };
        var deleteRecording = new RegisteredSettingsChange(RegisteredSettingsAction.DeleteRecording, Recording: recording);
        Check(deleteRecording.TargetMatches(recorded, recorded) && !deleteRecording.TargetMatches(recorded, newerRecording),
            "pin recording metadata as well as its ID");
        Check(deleteRecording.Observe(recorded, recorded with { Recordings = [] }).Contains("已无"), "deleted recording observation");
        var enable = new RegisteredSettingsChange(RegisteredSettingsAction.SetRecording, Enabled: true);
        var enabled = recorded with { Config = new(true) };
        Check(enable.TargetMatches(recorded, recorded) && !enable.TargetMatches(recorded, enabled), "pin previous toggle value");
        Check(enable.Observe(recorded, enabled).Contains("已开启"), "observe enabled setting");
        Console.WriteLine("RegisteredSettingsTests PASS");
    }

    private static MonitorHealth Health(string dir, int pid) => new(true, "0.6.0", pid, dir,
        Guid.NewGuid(), 30, true, null, null, ["remote.workflow", RegisteredSettingsBinding.Capability]);

    private static void Reject<T>(Action action, string name) where T : Exception
    {
        try { action(); }
        catch (T) { return; }
        Check(false, name);
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Registered settings regression: {message}");
    }
}
