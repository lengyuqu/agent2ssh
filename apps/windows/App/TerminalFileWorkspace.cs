using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;

namespace Agent2SSHNative;

internal sealed class TerminalFileBrowser(string path, bool remote)
{
    internal string Path { get; private set; } = path;
    internal string Draft { get; private set; } = path;
    internal readonly bool Remote = remote;
    internal TerminalFileEntry[] Entries = [];
    internal readonly HashSet<string> Selection = new(FileDragSnapshot.NameComparer(remote));
    internal CancellationTokenSource? Reading = null;
    internal string? Error = null;
    internal bool HasListing = false;
    internal FileBrowserSort Sort { get; set; }
    private FileBrowserSort orderedSort;
    private TerminalFileEntry[]? orderedFrom;
    private TerminalFileEntry[] ordered = [];
    private readonly List<string> back = [];
    internal long Revision { get; private set; }
    internal long SelectionRevision { get; private set; }
    internal long ListingRevision { get; private set; }
    internal bool Settled => HasListing && Reading == null && Error == null && Path == Draft;
    internal string? BackPath => HasListing && (Path != Draft || Error != null) ? Path : back.LastOrDefault();

    internal void SetDraft(string draft)
    {
        if (Draft == draft) return;
        Draft = draft;
        Revision++;
    }

    internal void SetListing(TerminalFileListing listing, bool preserveDraft, bool goingBack = false)
    {
        // Do not consume history when the requested directory could not be read.
        var comparer = FileDragSnapshot.NameComparer(Remote);
        int selectionCount = Selection.Count;
        if (!comparer.Equals(Path, listing.Path))
        {
            if (!Remote && HasListing)
            {
                if (goingBack && comparer.Equals(back.LastOrDefault(), listing.Path))
                    back.RemoveAt(back.Count - 1);
                else
                {
                    if (back.Count >= 64) back.RemoveAt(0);
                    back.Add(Path);
                }
            }
            Selection.Clear();
        }
        if (Path != listing.Path) Revision++;
        Path = listing.Path;
        if (!preserveDraft) SetDraft(listing.Path);
        Entries = listing.Entries;
        ListingRevision++;
        Selection.IntersectWith(Entries.Select(entry => entry.Name));
        if (Selection.Count != selectionCount) SelectionRevision++;
        HasListing = true;
        Error = null;
    }

    internal TerminalFileEntry[] Visible(string filter, bool showHidden)
    {
        if (orderedFrom != Entries || orderedSort != Sort)
        {
            ordered = Entries.Order(Sort.Comparer()).ToArray();
            orderedFrom = Entries;
            orderedSort = Sort;
        }
        return ordered.Where(item => (showHidden || (!item.Hidden && !item.Name.StartsWith('.'))) &&
            item.Name.Contains(filter, StringComparison.OrdinalIgnoreCase)).ToArray();
    }

    internal void ChangeSelection(IEnumerable<TerminalFileEntry> removed, IEnumerable<TerminalFileEntry> added)
    {
        bool changed = false;
        foreach (var entry in removed) changed |= Selection.Remove(entry.Name);
        foreach (var entry in added) changed |= Selection.Add(entry.Name);
        if (changed) SelectionRevision++;
    }
}

internal sealed class TerminalFileWorkspace
{
    internal readonly TerminalFileBrowser Local = new(WindowsTerminalFiles.Home(), false);
    internal readonly TerminalFileBrowser Remote = new(".", true);
    internal bool Closed = false, Working = false, ShowHidden = false, LastSelectionRemote = false;
    internal string Filter = "";
    internal string? Status = null;
    internal FileTransferJob? Transfer = null;
    internal CancellationTokenSource? MergePreparation = null;

    /// <summary>The batch this pane last ran or is running. It outlives the job, because the
    /// job only covers one attempt while the per-file records (and their ids) have to survive
    /// for a later continue, restart or unknown-result check.</summary>
    internal TransferTask? Task { get; set; }

    internal TerminalFileBrowser Browser(bool remote) => remote ? Remote : Local;

    internal void Close()
    {
        Closed = true;
        Local.Reading?.Cancel();
        Remote.Reading?.Cancel();
        Transfer?.Stop.Cancel();
        MergePreparation?.Cancel();
    }
}

internal sealed record FileTransferPlan(bool Upload, string Local, string Remote,
    TerminalFileEntry[] Entries, HashSet<string> Replacements)
{
    internal FileTransferPlan WithReplacements(HashSet<string> approved) => this with
    {
        Entries = Entries.Where(entry => !Replacements.Contains(entry.Name) || approved.Contains(entry.Name)).ToArray(),
        Replacements = approved
    };
}

/// <summary>One running attempt over a frozen TransferTask: cancel source, progress refresh
/// scheduling and the currently active row. Disposing it never discards the task rows.</summary>
internal sealed class FileTransferJob(TransferTask task) : IDisposable
{
    internal readonly TransferTask Task = task;
    internal readonly CancellationTokenSource Stop = new();
    internal DateTime RefreshAfter = default;
    internal TransferFile? ActiveFile = null;
    internal TransferDirectory? ActiveDirectory = null;
    internal int StartedCount = 0;
    internal TransferFile? LastResumedFile = null;
    internal ulong? LastResumedFrom = null;

    public void Dispose() => Stop.Dispose();
}

internal static class WindowsTerminalFiles
{
    internal static string Home()
    {
        var home = Environment.GetEnvironmentVariable("HOME");
        return home != null && Path.IsPathFullyQualified(home) && Directory.Exists(home)
            ? home : Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    }

    internal static TerminalFileListing List(string path)
    {
        var directory = new DirectoryInfo(Absolute(path));
        var entries = directory.EnumerateFileSystemInfos().Select(item =>
        {
            var attributes = item.Attributes;
            string kind = attributes.HasFlag(FileAttributes.ReparsePoint) ? "symlink" :
                attributes.HasFlag(FileAttributes.Directory) ? "directory" :
                attributes.HasFlag(FileAttributes.Device) ? "other" : "regular";
            ulong? size = kind == "regular" && item is FileInfo file ? (ulong)file.Length : null;
            return new TerminalFileEntry(item.Name, kind, size,
                new DateTimeOffset(item.LastWriteTimeUtc).ToUnixTimeSeconds(),
                attributes.HasFlag(FileAttributes.Hidden));
        }).ToArray();
        return new(directory.FullName, entries);
    }

    internal static string Absolute(string path)
    {
        if (!Path.IsPathFullyQualified(path)) throw new ArgumentException("请输入本机绝对路径");
        return Path.GetFullPath(path);
    }

    internal static bool IsRemoteName(string name) => ManagedFileNames.IsRemoteName(name);

    internal static bool IsWindowsName(string name)
    {
        if (!IsRemoteName(name) || name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 ||
            name.EndsWith('.') || name.EndsWith(' ')) return false;
        string stem = name.Split('.')[0].TrimEnd().ToUpperInvariant();
        return stem is not ("CON" or "PRN" or "AUX" or "NUL" or "CONIN$" or "CONOUT$") &&
            !(stem.Length == 4 && (stem.StartsWith("COM", StringComparison.Ordinal) || stem.StartsWith("LPT", StringComparison.Ordinal))
                && "0123456789¹²³".Contains(stem[3]));
    }

    internal static string Join(bool remote, string directory, string name)
    {
        if (remote ? !IsRemoteName(name) : !IsWindowsName(name))
            throw new ArgumentException($"文件名无法用于{(remote ? "远端" : "本机")}目录 · {name}");
        return remote ? directory.TrimEnd('/') + "/" + name : Path.Combine(Absolute(directory), name);
    }

    internal static string Parent(bool remote, string path)
    {
        if (!remote) return Directory.GetParent(path)?.FullName ?? path;
        int slash = path.TrimEnd('/').LastIndexOf('/');
        return slash <= 0 ? "/" : path[..slash];
    }

    internal static string? ShellQuote(string? path)
    {
        if (path == null || !path.StartsWith('/') || path.Any(char.IsControl)) return null;
        return "'" + path.Replace("'", "'\\''", StringComparison.Ordinal) + "'";
    }

    internal static string? ShellDirectory(string? report)
    {
        if (report == null) return null;
        if (report.StartsWith("file://", StringComparison.Ordinal))
        {
            if (!Uri.TryCreate(report, UriKind.Absolute, out var url) || !url.IsFile ||
                url.UserInfo.Length != 0 || !url.IsDefaultPort || url.Query.Length != 0 || url.Fragment.Length != 0)
                return null;
            report = Uri.UnescapeDataString(url.AbsolutePath);
        }
        return ShellQuote(report) == null ? null : report;
    }

    // A directory report is a hint, never a navigation command. Decode the URL
    // once, while its authority is still available. Do not translate POSIX paths.
    internal static string? LocalShellDirectory(string? shell, string? report)
    {
        if (shell?.ToLowerInvariant() is not ("pwsh.exe" or "pwsh-preview.exe" or "powershell.exe" or "cmd.exe") ||
            string.IsNullOrWhiteSpace(report) || report.Any(char.IsControl)) return null;
        if (report.StartsWith("file://", StringComparison.OrdinalIgnoreCase))
        {
            if (!Uri.TryCreate(report, UriKind.Absolute, out var uri) || !uri.IsFile ||
                uri.UserInfo.Length != 0 || !uri.IsDefaultPort || uri.Query.Length != 0 || uri.Fragment.Length != 0)
                return null;
            // Windows URI normalization may treat a host as a UNC share or
            // rewrite some non-canonical drive forms. Check the original host.
            int slash = report.IndexOf('/', "file://".Length);
            if (slash < 0) return null;
            var authority = report["file://".Length..slash];
            if (authority.Length > 0 && !authority.Equals("localhost", StringComparison.OrdinalIgnoreCase) &&
                !authority.Equals(Environment.MachineName, StringComparison.OrdinalIgnoreCase)) return null;
            report = Uri.UnescapeDataString(report[(slash + 1)..]);
        }
        if (report.Length < 3 || !char.IsAsciiLetter(report[0]) || report[1] != ':' ||
            report[2] is not ('/' or '\\') || report.AsSpan(2).Contains(':') ||
            report.Any(char.IsControl) || report.IndexOfAny(Path.GetInvalidPathChars()) >= 0) return null;
        try { return Path.GetFullPath(report); }
        catch (Exception e) when (e is ArgumentException or NotSupportedException or PathTooLongException) { return null; }
    }

    internal static void Change(TerminalFileRequest request)
    {
        switch (request.Operation)
        {
            case "mkdir":
                // Directory.CreateDirectory can merge with an existing directory.
                // A same-parent move publishes a new empty directory without merging.
                var parent = Path.GetDirectoryName(request.Path) ?? throw new IOException("无效的本机目录");
                var stage = Path.Combine(parent, $".agent2ssh-{Guid.NewGuid():N}.dir");
                Directory.CreateDirectory(stage);
                try { Directory.Move(stage, request.Path); }
                finally { if (Directory.Exists(stage)) Directory.Delete(stage); }
                break;
            case "rename":
                if (request.Directory == true) Directory.Move(request.Path, request.To!);
                else File.Move(request.Path, request.To!);
                break;
            case "remove":
                var attributes = File.GetAttributes(request.Path);
                if (attributes.HasFlag(FileAttributes.Directory))
                    Directory.Delete(request.Path, request.Recursive == true && !attributes.HasFlag(FileAttributes.ReparsePoint));
                else File.Delete(request.Path);
                break;
            default: throw new ArgumentException("不支持此本机文件操作");
        }
    }
}
