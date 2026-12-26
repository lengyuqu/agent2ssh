using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;

namespace Agent2SSHNative;

internal enum FileSortKey { Name, Size, Modified }

internal readonly record struct FileBrowserSort(FileSortKey Key, bool Descending)
{
    internal FileBrowserSort Toggle(FileSortKey key) => new(key, Key == key && !Descending);

    internal IComparer<TerminalFileEntry> Comparer()
    {
        var culture = CultureInfo.CurrentCulture.CompareInfo;
        var key = Key;
        var descending = Descending;
        return System.Collections.Generic.Comparer<TerminalFileEntry>.Create((a, b) =>
        {
            if (a.Directory != b.Directory) return a.Directory ? -1 : 1;
            bool aMissing = Missing(a, key), bMissing = Missing(b, key);
            if (aMissing != bMissing) return aMissing ? 1 : -1;
            int natural = culture.Compare(a.Name, b.Name,
                CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace | CompareOptions.NumericOrdering);
            int primary = key switch
            {
                FileSortKey.Size => Nullable.Compare(a.Size, b.Size),
                FileSortKey.Modified => Nullable.Compare(a.ModifiedUnix, b.ModifiedUnix),
                _ => natural
            };
            if (primary != 0) return descending ? -Math.Sign(primary) : primary;
            if (natural != 0 || a.Name == b.Name) return natural;
            return Encoding.UTF8.GetBytes(a.Name).AsSpan().SequenceCompareTo(Encoding.UTF8.GetBytes(b.Name));
        });
    }

    private static bool Missing(TerminalFileEntry entry, FileSortKey key) =>
        key == FileSortKey.Size && entry.Size == null || key == FileSortKey.Modified && entry.ModifiedUnix == null;
}

/// <summary>A drag's paths, entries and attachment are tied to one active file panel.</summary>
internal sealed record FileDragSnapshot(FileTransferBinding Binding, long PanelRevision, bool Upload,
    string LocalPath, string RemotePath, long LocalRevision, long RemoteRevision, TerminalFileEntry[] Entries)
{
    internal static bool CrossedThreshold(double originX, double currentX) => Math.Abs(currentX - originX) >= 8;

    internal static TerminalFileEntry[] PickRows(TerminalFileEntry row, TerminalFileEntry[] selected,
        bool remote) => selected.Any(item => NameComparer(remote).Equals(item.Name, row.Name)) ? selected : [row];

    internal static StringComparer NameComparer(bool remote) =>
        remote ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase;

    internal string? Rejection(bool targetRemote, long panelRevision, FileTransferBinding? binding,
        TerminalFileWorkspace files)
    {
        if (binding == null || !Binding.Matches(binding) || panelRevision != PanelRevision)
            return "拖放已失效：文件窗格或终端连接已变更，未发送传输。";
        if (targetRemote != Upload)
            return "只能在同一文件面板的本机和远端之间拖放。";
        if (files.Closed || files.Working || !files.Local.Settled || !files.Remote.Settled)
            return "拖放已失效：目录尚未就绪或正在传输，未发送传输。";
        if (files.Local.Path != LocalPath || files.Local.Revision != LocalRevision ||
            files.Remote.Path != RemotePath || files.Remote.Revision != RemoteRevision)
            return "拖放已失效：源目录或目标目录已变更，未发送传输。";
        var source = files.Browser(!Upload);
        if (Entries.Length == 0 || Entries.Any(entry => !entry.Transferable || !source.Entries.Contains(entry)))
            return "拖放已失效：源项目已变更或无法传输，未发送传输。";
        return null;
    }
}
