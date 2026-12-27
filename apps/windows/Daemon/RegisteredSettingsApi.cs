using System;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    private sealed record RegisteredSettingsBindReply([property: JsonRequired] MonitorHealth Health,
        bool? ServiceSettings, bool TrustedServiceManagement);
    private sealed record RegisteredRecordingConfig([property: JsonRequired] bool Enabled);
    private sealed record RegisteredSnapshotDelete([property: JsonRequired] bool Deleted);

    internal async Task<RegisteredSettingsBinding> BindRegisteredSettings(string alias, CancellationToken ct)
    {
        if (!Endpoint.IsLoopback) throw new MonitorReadException(MonitorIssue.Refused);
        var local = await ReadLocalMonitorHealth(ct).ConfigureAwait(false);
        if (local.InstanceId is not { } localId || localId == Guid.Empty ||
            local.Capabilities?.Contains(RegisteredSettingsBinding.Capability) != true)
            throw new MonitorReadException(MonitorIssue.Unsupported);
        var registry = await ReadMonitorRegistry(ct).ConfigureAwait(false);
        if (!registry.Entries.Any(entry => entry.Alias == alias))
            throw new MonitorReadException(MonitorIssue.Changed);
        var response = await Manage<RegisteredSettingsBindReply>(HttpMethod.Post, "remote-workflow/bind",
            new { alias, registry = registry.Revision }, ct, readOnly: true, workflowInstance: localId)
            .ConfigureAwait(false);
        ValidateMonitorHealth(response.Health);
        if (response.Health.InstanceId is not { } peer || peer == Guid.Empty || peer == localId)
            throw new DaemonInstanceChangedException();
        if (response.ServiceSettings == null) throw new MonitorReadException(MonitorIssue.Unsupported);
        await ReadLocalMonitorHealth(ct, local).ConfigureAwait(false);
        return new(alias, registry.Revision, local, response.Health, response.ServiceSettings.Value,
            response.TrustedServiceManagement);
    }

    internal async Task<RegisteredSettingsData> ReadRegisteredSettings(RegisteredSettingsBinding target,
        bool recordings, CancellationToken ct)
    {
        target.RequireScope(recordings);
        if (!recordings)
        {
            var snapshots = await Read<ConfigSnapshotInfo[]>("config/snapshots").ConfigureAwait(false);
            foreach (var entry in snapshots) RegisteredSettingsChange.CheckSnapshot(entry);
            if (snapshots.Select(row => row.Id).Distinct(StringComparer.Ordinal).Count() != snapshots.Length)
                throw new InvalidDataException("登记服务返回了重复的快照 ID。");
            return new(snapshots, null, []);
        }
        var config = Read<RegisteredRecordingConfig>("recordings/config");
        var list = Read<RecordingInfo[]>("recordings");
        await Task.WhenAll(config, list).ConfigureAwait(false);
        var rows = list.Result;
        foreach (var entry in rows) RegisteredSettingsChange.CheckRecording(entry);
        if (rows.Select(row => row.Id).Distinct().Count() != rows.Length)
            throw new InvalidDataException("登记服务返回了重复的录制 ID。");
        return new([], new(config.Result.Enabled), rows);

        Task<T> Read<T>(string path) => SendRegisteredSettings<T>(target, HttpMethod.Get, path, null, ct);
    }

    internal async Task<RecordingContent> ReadRegisteredRecording(RegisteredSettingsBinding target,
        RecordingInfo selected, CancellationToken ct)
    {
        target.RequireScope(recording: true);
        var result = await SendRegisteredSettings<RecordingContent>(target, HttpMethod.Get,
            $"recordings/{selected.Id:D}", null, ct).ConfigureAwait(false);
        RegisteredSettingsChange.CheckRecording(result.Info);
        if (result.Info != selected || result.Content == null)
            throw new MonitorReadException(MonitorIssue.Changed);
        return result;
    }

    internal async Task<string> ChangeRegisteredSettings(RegisteredSettingsBinding target,
        RegisteredSettingsChange change, CancellationToken ct, Action sending)
    {
        target.RequireScope(change.IsRecording);
        switch (change.Action)
        {
            case RegisteredSettingsAction.CreateSnapshot:
                var created = await Write<ConfigSnapshotInfo>(HttpMethod.Post, "config/snapshots", new { label = change.Label });
                RegisteredSettingsChange.CheckSnapshot(created);
                return $"已创建快照 {created.Id} · {created.Label}";
            case RegisteredSettingsAction.RestoreSnapshot:
                var restored = await Write<ConfigSnapshotRestoreResponse>(HttpMethod.Post,
                    SnapshotPath(change.Snapshot!) + "/restore", new { });
                RegisteredSettingsChange.CheckSnapshot(restored.Restored);
                RegisteredSettingsChange.CheckSnapshot(restored.RollbackSnapshot);
                if (!RegisteredSettingsChange.SameSnapshot(restored.Restored, change.Snapshot!) ||
                    restored.RollbackSnapshot.Id != restored.RollbackSnapshotId)
                    throw new InvalidDataException("快照恢复回执与目标不符。");
                return $"已恢复快照 {restored.Restored.Id}。回滚快照 {restored.RollbackSnapshotId}";
            case RegisteredSettingsAction.DeleteSnapshot:
                var deleted = await Write<RegisteredSnapshotDelete>(HttpMethod.Delete, SnapshotPath(change.Snapshot!), new { });
                return deleted.Deleted ? $"已删除快照 {change.Snapshot!.Id}" : $"该快照已不在服务上 {change.Snapshot!.Id}";
            case RegisteredSettingsAction.SetRecording:
                var config = await Write<RegisteredRecordingConfig>(HttpMethod.Put, "recordings/config", new { enabled = change.Enabled });
                if (config.Enabled != change.Enabled) throw new InvalidDataException("录制开关回执与目标不符。");
                return config.Enabled ? "已开启录制" : "已关闭录制";
            case RegisteredSettingsAction.DeleteRecording:
                var entry = await Write<RecordingInfo>(HttpMethod.Delete, $"recordings/{change.Recording!.Id:D}?confirm=delete", new { });
                RegisteredSettingsChange.CheckRecording(entry);
                if (entry.Id != change.Recording.Id) throw new InvalidDataException("录制删除回执与目标不符。");
                return $"已删除录制 {entry.Id:D}";
            default: throw new ArgumentOutOfRangeException(nameof(change));
        }

        Task<T> Write<T>(HttpMethod method, string path, object body) =>
            SendRegisteredSettings<T>(target, method, path, body, ct, sending);
        static string SnapshotPath(ConfigSnapshotInfo item) => $"config/snapshots/{Uri.EscapeDataString(item.Id)}";
    }

    private Task<T> SendRegisteredSettings<T>(RegisteredSettingsBinding target, HttpMethod method, string path,
        object? body, CancellationToken ct, Action? sending = null) =>
        Manage<T>(method, target.Prefix + path, body, ct, readOnly: sending == null, transport: filesHttp,
            workflowInstance: target.Local.InstanceId, sending: sending);
}
