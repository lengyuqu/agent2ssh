using System;
using System.IO;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record RegisteredSettingsBinding(string Alias, string Registry, MonitorHealth Local,
    MonitorHealth Remote, bool CanManage, bool Trusted)
{
    internal const string Capability = "remote.workflow.service_settings";
    internal string Prefix => $"remote-workflow/{Uri.EscapeDataString(Alias)}/{Registry}/{Remote.InstanceId:D}/";
    internal string DisplayTarget => $"登记服务「{Alias}」 · {Remote.ConfigDir}";
    internal bool SupportsSettings => Remote.Capabilities?.Contains(Capability) == true;
    internal bool SupportsRecordings => SupportsSettings && CanManage && Trusted;

    internal bool SameTarget(RegisteredSettingsBinding current) =>
        Alias == current.Alias && Registry == current.Registry &&
        !current.Local.RestartedSince(Local) && !current.Remote.RestartedSince(Remote);

    internal void RequireScope(bool recording)
    {
        if (!SupportsSettings) throw new MonitorReadException(MonitorIssue.Unsupported);
        if (!CanManage) throw new MonitorReadException(MonitorIssue.Refused);
        if (recording && !Trusted)
            throw new InvalidOperationException("终端录制需要登记 HTTPS 或回环地址。");
    }
}

internal sealed record RegisteredSettingsData(ConfigSnapshotInfo[] Snapshots, RecordingConfig? Config,
    RecordingInfo[] Recordings)
{
    internal static RegisteredSettingsData Empty { get; } = new([], null, []);
}

internal enum RegisteredSettingsAction { CreateSnapshot, RestoreSnapshot, DeleteSnapshot, SetRecording, DeleteRecording }

internal sealed record RegisteredSettingsChange(RegisteredSettingsAction Action, string? Label = null,
    ConfigSnapshotInfo? Snapshot = null, bool? Enabled = null, RecordingInfo? Recording = null)
{
    internal bool IsRecording => Action is RegisteredSettingsAction.SetRecording or RegisteredSettingsAction.DeleteRecording;

    internal string Caption => Action switch
    {
        RegisteredSettingsAction.CreateSnapshot => "创建快照",
        RegisteredSettingsAction.RestoreSnapshot => "恢复快照",
        RegisteredSettingsAction.DeleteSnapshot => "删除快照",
        RegisteredSettingsAction.SetRecording => Enabled == true ? "开启录制" : "关闭录制",
        _ => "删除录制"
    };

    internal string Describe(RegisteredSettingsBinding binding) => $"{binding.DisplayTarget}\n\n" + (Action switch
    {
        RegisteredSettingsAction.CreateSnapshot => $"快照标签：{Label ?? "manual"}",
        RegisteredSettingsAction.RestoreSnapshot => $"{Snapshot}\n\n将替换该服务的便携配置文件，并先保存回滚快照。",
        RegisteredSettingsAction.DeleteSnapshot => $"{Snapshot}\n\n将永久删除此快照。",
        RegisteredSettingsAction.SetRecording => Enabled == true
            ? "新终端会话将录制输出，录制内容可能含敏感信息。"
            : "新终端会话将停止录制。",
        _ => $"{Recording!.Detail}\n录制 ID：{Recording.Id:D}\n\n将永久删除此录制。"
    });

    internal bool TargetMatches(RegisteredSettingsData before, RegisteredSettingsData current) => Action switch
    {
        RegisteredSettingsAction.CreateSnapshot => true,
        RegisteredSettingsAction.RestoreSnapshot or RegisteredSettingsAction.DeleteSnapshot =>
            current.Snapshots.Any(row => Snapshot != null && SameSnapshot(row, Snapshot)),
        RegisteredSettingsAction.SetRecording => before.Config != null && current.Config == before.Config,
        _ => current.Recordings.Any(row => row == Recording)
    };

    internal static bool SameSnapshot(ConfigSnapshotInfo first, ConfigSnapshotInfo second) =>
        first.Id == second.Id && first.Label == second.Label && first.CreatedAt == second.CreatedAt &&
        first.Files.SequenceEqual(second.Files, StringComparer.Ordinal);

    internal string Observe(RegisteredSettingsData before, RegisteredSettingsData after)
    {
        var newSnapshots = after.Snapshots.Where(row => !before.Snapshots.Any(old => old.Id == row.Id)).ToArray();
        return Action switch
        {
            RegisteredSettingsAction.CreateSnapshot => SnapshotObservation(newSnapshots, Label ?? "manual", "同标签的新快照"),
            RegisteredSettingsAction.RestoreSnapshot => SnapshotObservation(newSnapshots, "pre-restore", "新的回滚快照") +
                "。快照列表无法确认配置文件是否完成恢复，请在该服务上核对",
            RegisteredSettingsAction.DeleteSnapshot => after.Snapshots.Any(row => row.Id == Snapshot!.Id)
                ? "该快照仍在列表中" : "当前列表中已无该快照",
            RegisteredSettingsAction.SetRecording => after.Config?.Enabled == true ? "该服务当前已开启录制" : "该服务当前已关闭录制",
            _ => after.Recordings.Any(row => row.Id == Recording!.Id) ? "该录制仍在列表中" : "当前列表中已无该录制"
        };
    }

    private static string SnapshotObservation(ConfigSnapshotInfo[] snapshots, string label, string description)
    {
        var ids = snapshots.Where(row => row.Label == label).Select(row => row.Id).ToArray();
        return ids.Length == 0 ? $"未发现{description}" : $"发现{description} {string.Join("、", ids)}";
    }

    internal static void CheckSnapshot(ConfigSnapshotInfo? snapshot)
    {
        if (snapshot == null || string.IsNullOrWhiteSpace(snapshot.Id) || snapshot.Files == null ||
            snapshot.Files.Any(string.IsNullOrEmpty))
            throw new InvalidDataException("登记服务返回的快照信息无效。");
    }

    internal static void CheckRecording(RecordingInfo? recording)
    {
        if (recording == null || recording.Id == Guid.Empty || string.IsNullOrWhiteSpace(recording.Host) ||
            recording.CreatedAt == default || !double.IsFinite(recording.DurationSeconds))
            throw new InvalidDataException("登记服务返回的录制信息无效。");
    }
}
