using System;
using System.IO;
using System.Linq;
using System.Text;

namespace Agent2SSHNative;

internal static class AdvancedSftpModel
{
    internal const int SelectionLimit = 20;

    internal static uint? ParseMode(string text)
    {
        if (text.Length is < 3 or > 4) return null;
        uint mode = 0;
        foreach (char digit in text)
        {
            if (digit is < '0' or > '7') return null;
            mode = mode * 8 + (uint)(digit - '0');
        }
        return mode;
    }

    internal static string ModeText(uint mode) => Convert.ToString(mode, 8).PadLeft(4, '0');

    internal static bool ValidPattern(string pattern) => !string.IsNullOrWhiteSpace(pattern) &&
        !pattern.Contains('/') && Encoding.UTF8.GetByteCount(pattern) <= 255;

    internal static (string Directory, string Name)? Locate(AdvancedSftpMetadata entry)
    {
        if (!entry.Path.StartsWith('/') || !WindowsTerminalFiles.IsRemoteName(entry.Name)) return null;
        string directory = WindowsTerminalFiles.Parent(true, entry.Path);
        return WindowsTerminalFiles.Join(true, directory, entry.Name) == entry.Path ? (directory, entry.Name) : null;
    }

    internal static AdvancedSftpStat[] MatchStat(AdvancedSftpStatReply reply, string[] paths)
    {
        if (reply.Entries == null || reply.Entries.Length != paths.Length ||
            !reply.Entries.Select(item => item?.Metadata?.Path).SequenceEqual(paths))
            throw new InvalidDataException("返回的路径与所选文件不一致。");
        return reply.Entries;
    }

    internal static AdvancedSftpTarget[]? Targets(AdvancedSftpStat[] stats)
    {
        if (stats.Length is < 1 or > SelectionLimit) return null;
        var targets = stats.Select(item => item.Target).OfType<AdvancedSftpTarget>().ToArray();
        return targets.Length == stats.Length && targets.Zip(stats).All(pair =>
            pair.First.Path == pair.Second.Metadata.Path && pair.First.Mode == pair.Second.Metadata.Mode &&
            pair.First.FileType == pair.Second.Metadata.FileType && pair.First.FileType is "file" or "directory" &&
            pair.First.CanonicalPath.StartsWith('/') && pair.First.CanonicalPath != "/" && pair.First.Mode <= 4095) &&
            targets.Select(target => target.CanonicalPath).Distinct(StringComparer.Ordinal).Count() == stats.Length
            ? targets : null;
    }

    internal static AdvancedSftpVerification[] Verify(AdvancedSftpCommitReply reply, AdvancedSftpTarget[] targets, uint mode)
    {
        if (reply.Items == null || reply.Items.Length > targets.Length)
            throw new InvalidDataException("无法识别权限提交回执中的文件项。");
        return targets.Select((target, index) =>
        {
            if (index >= reply.Items.Length) return new AdvancedSftpVerification(target.Path, false, "未返回逐项结果");
            var item = reply.Items[index];
            bool verified = item is { Verified: true } && item.Path == target.Path && item.Metadata?.Mode == mode &&
                item.Metadata.Path == target.CanonicalPath && item.Metadata.FileType == target.FileType;
            return new AdvancedSftpVerification(target.Path, verified, verified ? null : item?.Problem ?? "回执未验证该项");
        }).ToArray();
    }
}

internal sealed record AdvancedSftpVerification(string Path, bool Verified, string? Problem);

internal sealed record AdvancedSftpScope(FileTransferBinding Binding, long PanelRevision, string Directory,
    long DirectoryRevision, string[] Paths)
{
    internal bool Matches(FileTransferBinding binding, long panelRevision, string directory, long directoryRevision, string[] paths) =>
        Binding.Matches(binding) && PanelRevision == panelRevision && Directory == directory &&
        DirectoryRevision == directoryRevision && Paths.SequenceEqual(paths);
}

/// <summary>A preview belongs to one exact stat read. Taking it consumes both the preview and stat.</summary>
internal sealed class AdvancedSftpModeDraft
{
    internal AdvancedSftpStat[] Stats { get; private set; } = [];
    internal AdvancedSftpModePlan? Preview { get; private set; }

    internal void Load(AdvancedSftpStat[] stats)
    {
        Stats = stats;
        Preview = null;
    }

    internal void CancelPreview() => Preview = null;

    internal bool CanPreview(string text) => AdvancedSftpModel.ParseMode(text) is uint mode &&
        AdvancedSftpModel.Targets(Stats) is { } targets && targets.Any(target => target.Mode != mode);

    internal void Stage(string text)
    {
        Preview = AdvancedSftpModel.ParseMode(text) is uint mode && AdvancedSftpModel.Targets(Stats) is { } targets &&
            targets.Any(target => target.Mode != mode) ? new(targets, mode) : null;
    }

    internal AdvancedSftpModePlan? Take()
    {
        var plan = Preview;
        if (plan != null) Load([]);
        return plan;
    }
}

internal sealed record AdvancedSftpModePlan(AdvancedSftpTarget[] Targets, uint Mode);
