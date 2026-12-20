using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;

namespace Agent2SSHNative;

internal sealed class TerminalFileBrowser(string path, bool remote)
{
    internal string Path = path, Draft = path;
    internal readonly bool Remote = remote;
    internal TerminalFileEntry[] Entries = [];
    internal readonly HashSet<string> Selection = new(remote ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase);
    internal CancellationTokenSource? Reading;
    internal string? Error;
    internal bool HasListing;
    internal bool Settled => HasListing && Reading == null && Error == null && Path == Draft;
}

internal sealed class TerminalFileWorkspace
{
    internal readonly TerminalFileBrowser Local = new(WindowsTerminalFiles.Home(), false);
    internal readonly TerminalFileBrowser Remote = new(".", true);
    internal bool Closed, Working, ShowHidden;
    internal string Filter = "";
    internal string? Status;
    internal FileTransferJob? Transfer;

    /// <summary>
    /// The file a failed transfer left resumable. It outlives the job that produced it, because
    /// the job is disposed when the transfer ends while the continue action has to remain
    /// available afterwards.
    /// </summary>
    internal ResumableTransfer? Pending { get; set; }

    internal TerminalFileBrowser Browser(bool remote) => remote ? Remote : Local;

    internal void Close()
    {
        Closed = true;
        Local.Reading?.Cancel();
        Remote.Reading?.Cancel();
        Transfer?.Stop.Cancel();
    }
}

/// <summary>Everything a continue needs, captured when the transfer failed.</summary>
internal sealed record ResumableTransfer(bool Upload, string File, string Local, string Remote,
    bool Replace, Guid? TransferId);

internal sealed record FileTransferPlan(bool Upload, string Local, string Remote,
    TerminalFileEntry[] Entries, HashSet<string> Replacements);

internal sealed class FileTransferJob(FileTransferPlan plan) : IDisposable
{
    internal readonly FileTransferPlan Plan = plan;
    internal readonly CancellationTokenSource Stop = new();
    internal int Completed;
    internal DateTime RefreshAfter;

    /// <summary>
    /// PW07: the one file a retry can continue, set when a transfer failed or was cancelled while
    /// the daemon was keeping a partial. Only a resumable failure sets this; a refused or
    /// completed transfer leaves it null so no "continue" is offered for work that cannot resume.
    /// </summary>
    internal string? ResumableFile { get; set; }

    /// <summary>The destination the partial belongs to, captured with the file so a retry cannot
    /// be pointed at a different path by a later selection.</summary>
    internal string? ResumableLocal { get; set; }
    internal string? ResumableRemote { get; set; }
    internal bool ResumableReplace { get; set; }

    /// <summary>
    /// The transfer id the daemon used for the partial. The daemon names the partial and its
    /// metadata after this id and rejects a retry that presents a different one, so a continue
    /// has to reuse it — a fresh id would silently restart from byte 0.
    /// </summary>
    internal Guid? ResumableTransferId { get; set; }

    /// <summary>The id of the transfer currently running, so a failed one can be continued.</summary>
    internal Guid? TransferId { get; set; }

    /// <summary>The offset the daemon reported for the last transfer; null when it started at 0.</summary>
    internal ulong? ResumedFrom { get; set; }

    internal bool CanResume => ResumableFile != null;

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

    internal static bool IsRemoteName(string name) =>
        name.Length > 0 && name is not ("." or "..") && !name.Contains('/') && !name.Any(char.IsControl);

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
