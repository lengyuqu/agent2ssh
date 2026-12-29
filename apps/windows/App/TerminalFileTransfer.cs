using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;

namespace Agent2SSHNative;

/// <summary>Per-file state of a terminal SFTP batch. Mirrors the macOS TransferFile.State
/// vocabulary so both native clients mean the same thing by "resumable" and "unknown".</summary>
internal enum TransferFileState
{
    Waiting,
    Transferring,
    Resuming,
    Cancelling,
    Done,
    Failed,
    Cancelled,
    Resumable,
    RestartRequired,
    Unconfirmed,
    Skipped
}

/// <summary>A directory tree step. It has no transfer_id: only an actual regular file
/// owns one, so a directory can never be mistaken for a file that is "still waiting".</summary>
internal enum TransferDirectoryState
{
    Waiting,
    Planning,
    Creating,
    Created,
    Reused,
    Skipped,
    Failed,
    Cancelled
}

internal enum TransferTaskState
{
    Running,
    Cancelling,
    Cancelled,
    Failed,
    Resumable,
    RestartRequired,
    Unconfirmed,
    Finished
}

/// A local shell owns the UI. Only a borrowed SSH pane owns an SFTP attachment.
/// A configured independent route has no terminal id and uses the managed queue.
internal sealed record ShellFilePeer(Guid Instance, Guid Revision, int OwnerView, Guid OwnerTerminal,
    string EnvironmentId, SharedHostRoute Route, int? SshView = null, Guid? SshTerminal = null)
{
    internal bool Borrowed => SshTerminal != null;

    internal bool OwnerMatches(Guid? instance, Guid revision, int view, Guid? terminal, string environmentId) =>
        Instance != Guid.Empty && Instance == instance && Revision == revision && OwnerView == view &&
        OwnerTerminal != Guid.Empty && OwnerTerminal == terminal && EnvironmentId == environmentId;

    internal bool AttachmentMatches(int view, Guid? terminal, SharedHostRoute? route) =>
        Borrowed && SshView == view && SshTerminal == terminal && terminal != OwnerTerminal &&
        terminal != Guid.Empty && route != null && IndependentFileHostTarget.SameRoute(Route, route);

    internal FileTransferBinding Borrow(string endpoint, int pid)
    {
        if (SshTerminal is not Guid id || id == Guid.Empty || id == OwnerTerminal ||
            SshView == null || SshView == OwnerView)
            throw new InvalidOperationException("缺少有效的 SSH 窗格连接");
        return new(OwnerView, id, Route.Host.Name, endpoint, pid, this);
    }
}

/// The panel must still display the same confirmed paths, selection and endpoint when
/// the user confirms. Replacing a listing, even for the same path, expires a preview.
internal sealed record ShellFileSelection(ShellFilePeer Peer, bool Upload,
    TerminalFileListing Local, TerminalFileListing Remote, long LocalDraft, long RemoteDraft,
    long SelectionRevision, long ListingRevision, long RemoteRevision, TerminalFileEntry[] Entries)
{
    internal bool Current(ShellFilePeer? peer, TerminalFileBrowser local, TerminalFileBrowser remote,
        long selection, long listing, long remoteRevision, TerminalFileEntry[] selected) =>
        ReferenceEquals(peer, Peer) && local.Settled && remote.Settled &&
        LocalDraft == local.Revision && RemoteDraft == remote.Revision &&
        Local.Path == local.Path && Remote.Path == remote.Path &&
        ReferenceEquals(Local.Entries, local.Entries) && ReferenceEquals(Remote.Entries, remote.Entries) &&
        SelectionRevision == selection && ListingRevision == listing && RemoteRevision == remoteRevision &&
        Entries.Length > 0 && Entries.SequenceEqual(selected);

    internal bool Unchanged(TerminalFileListing local, TerminalFileListing remote)
    {
        if (Local.Path != local.Path || Remote.Path != remote.Path) return false;
        var from = Upload ? local : remote;
        var before = Upload ? Remote : Local;
        var after = Upload ? remote : local;
        var names = Entries.Select(e => e.Name).ToHashSet(FileDragSnapshot.NameComparer(Upload));
        return Entries.All(from.Entries.Contains) && names.Count == Entries.Length &&
            before.Entries.Where(e => names.Contains(e.Name)).ToHashSet()
                .SetEquals(after.Entries.Where(e => names.Contains(e.Name)));
    }
}

/// <summary>Everything a file copy belongs to: the original pane, the terminal attachment on
/// the daemon, the host alias, the daemon endpoint and its PID. A continue checks all of it,
/// so switching tabs, splitting panes or opening another host never redirects a retry.</summary>
internal sealed record FileTransferBinding(int PaneId, Guid TerminalId, string Host, string Endpoint, int DaemonPid,
    ShellFilePeer? Peer = null)
{
    internal bool Matches(FileTransferBinding other) =>
        PaneId == other.PaneId && TerminalId == other.TerminalId &&
        string.Equals(Host, other.Host, StringComparison.Ordinal) &&
        string.Equals(Endpoint, other.Endpoint, StringComparison.Ordinal) &&
        DaemonPid == other.DaemonPid && ReferenceEquals(Peer, other.Peer);
}

/// <summary>One item discovered by planning a directory tree. The root itself is not included;
/// Relative is the path inside the selected directory, with '/' separators.</summary>
internal sealed record PlannedTransferEntry(string LocalPath, string RemotePath, bool Directory,
    string Relative, ulong? Size);

/// <summary>Thrown when the pane or terminal connection a batch was frozen on is gone. The
/// connection cannot be recreated here, so a continue has to become an explicit restart.</summary>
internal sealed class TransferConnectionLostException(string message) : IOException(message);

internal abstract class TransferItem
{
    protected TransferItem(FileTransferBinding binding, int topLevel, string topLevelName)
    {
        Binding = binding;
        TopLevel = topLevel;
        TopLevelName = topLevelName;
    }

    internal FileTransferBinding Binding { get; }
    internal int TopLevel { get; }
    internal string TopLevelName { get; }
}

/// <summary>One regular file inside a batch, and the only thing that owns a transfer_id.
/// Direction, both full paths, the overwrite decision, resume capability, binding and known
/// size are frozen at creation so a continue can never be rebuilt from the current panel.</summary>
internal sealed class TransferFile : TransferItem
{
    internal TransferFile(Guid id, FileTransferBinding binding, bool upload, string localPath,
        string remotePath, string name, bool replace, bool resumeCapable, ulong? knownSize,
        int topLevel, string topLevelName, bool directoryChild)
        : base(binding, topLevel, topLevelName)
    {
        Id = id;
        Upload = upload;
        LocalPath = localPath;
        RemotePath = remotePath;
        Name = name;
        Replace = replace;
        ResumeCapable = resumeCapable;
        KnownSize = knownSize;
        DirectoryChild = directoryChild;
    }

    /// <summary>The daemon transfer_id. A continue reuses it; an explicit restart replaces it.</summary>
    internal Guid Id { get; set; }
    internal bool Upload { get; }
    internal string LocalPath { get; }
    internal string RemotePath { get; }
    internal string Name { get; }
    internal bool Replace { get; }
    internal bool ResumeCapable { get; }
    internal ulong? KnownSize { get; }
    internal bool DirectoryChild { get; }

    internal TransferFileState State { get; set; } = TransferFileState.Waiting;
    internal ulong? ResumedFrom { get; set; }
    internal ulong? Bytes { get; set; }
    internal ulong? Total { get; set; }
    internal string? Reason { get; set; }
    internal string? Sha256 { get; set; }
    internal int Attempts { get; set; }
    internal bool DaemonObserved { get; set; }

    internal string Source => Upload ? LocalPath : RemotePath;
    internal string Destination => Upload ? RemotePath : LocalPath;
    internal bool IsDone => State is TransferFileState.Done or TransferFileState.Skipped;

    /// <summary>Whether a continue may reuse this record's original id now. Deliberately narrow:
    /// a cancel in flight, an unknown outcome and a refused partial all fail it.</summary>
    internal bool CanContinue => ResumeCapable &&
        (State is TransferFileState.Resumable or TransferFileState.Cancelled or TransferFileState.Failed);

    internal bool CanRestart =>
        State is TransferFileState.RestartRequired or TransferFileState.Failed
            or TransferFileState.Cancelled or TransferFileState.Resumable;

    internal bool NeedsWork => State == TransferFileState.Waiting || CanContinue;

    internal string StateLabel => State switch
    {
        TransferFileState.Waiting => "等待",
        TransferFileState.Transferring => "传输中",
        TransferFileState.Resuming => "继续传输",
        TransferFileState.Cancelling => "正在取消",
        TransferFileState.Done => "已完成",
        TransferFileState.Failed => "失败",
        TransferFileState.Cancelled => "已取消",
        TransferFileState.Resumable => "可继续",
        TransferFileState.RestartRequired => "需重新开始",
        TransferFileState.Unconfirmed => "结果待确认",
        TransferFileState.Skipped => "已跳过",
        _ => "未知"
    };

    /// <summary>The one wire request for this record. `resume` is omitted entirely on daemons
    /// that never declared sftp.terminal.resume: an older daemon answers 422 for a field it
    /// does not know, and a full copy must not claim to be a continuation.</summary>
    internal TerminalFileRequest CopyRequest(DirectoryCopyCondition? directoryCopy = null) =>
        new(Upload ? "upload" : "download", RemotePath, LocalPath: LocalPath,
            TransferId: Id, Replace: Replace, Resume: ResumeCapable ? true : (bool?)null, DirectoryCopy: directoryCopy);

    internal void BeginAttempt(bool resuming)
    {
        State = resuming ? TransferFileState.Resuming : TransferFileState.Transferring;
        Reason = null;
        Attempts++;
    }

    internal void Complete(ulong? resumedFrom, ulong? copiedBytes)
    {
        State = TransferFileState.Done;
        DaemonObserved = true;
        Reason = null;
        if (resumedFrom is { } offset) ResumedFrom = offset;
        ulong start = ResumedFrom ?? 0;
        ulong copied = copiedBytes ?? (KnownSize is { } size && size >= start ? size - start : Bytes ?? 0);
        Bytes = start + copied;
        Total = Bytes;
    }

    /// <summary>Start this file over with a fresh id. Everything frozen at creation survives;
    /// the daemon keeps the old partial and the client must not guess its cleanup.</summary>
    internal void Restart()
    {
        Id = Guid.NewGuid();
        State = TransferFileState.Waiting;
        ResumedFrom = null;
        Bytes = null;
        Total = null;
        Reason = null;
        Sha256 = null;
        Attempts = 0;
        DaemonObserved = false;
    }

    internal bool SameEndpoint(bool upload, string localPath, string remotePath) =>
        Upload == upload && string.Equals(LocalPath, localPath, StringComparison.Ordinal) &&
        string.Equals(RemotePath, remotePath, StringComparison.Ordinal);
}

internal sealed class TransferDirectory : TransferItem
{
    internal TransferDirectory(FileTransferBinding binding, int topLevel, string topLevelName,
        string localPath, string remotePath, string name, bool expanded, bool isTopLevelRoot)
        : base(binding, topLevel, topLevelName)
    {
        LocalPath = localPath;
        RemotePath = remotePath;
        Name = name;
        Expanded = expanded;
        IsTopLevelRoot = isTopLevelRoot;
    }

    internal string LocalPath { get; }
    internal string RemotePath { get; }
    internal string Name { get; }
    internal bool IsTopLevelRoot { get; }
    /// <summary>True once the whole subtree below this directory is known. A top-level
    /// directory starts unexpanded so listing can fail and be retried without fake files.</summary>
    internal bool Expanded { get; set; }
    internal TransferDirectoryState State { get; set; } = TransferDirectoryState.Waiting;
    internal string? Reason { get; set; }

    internal bool IsCreated => State is TransferDirectoryState.Created or TransferDirectoryState.Reused;
    internal bool Retryable => State is TransferDirectoryState.Waiting or TransferDirectoryState.Failed
        or TransferDirectoryState.Cancelled;

    internal string DestinationPath(bool upload) => upload ? RemotePath : LocalPath;

    internal string StateLabel => State switch
    {
        TransferDirectoryState.Waiting => "等待",
        TransferDirectoryState.Planning => "读取目录",
        TransferDirectoryState.Creating => "创建目录",
        TransferDirectoryState.Created => "已创建",
        TransferDirectoryState.Reused => "沿用目标目录",
        TransferDirectoryState.Skipped => "已跳过",
        TransferDirectoryState.Failed => "失败",
        TransferDirectoryState.Cancelled => "已取消",
        _ => "未知"
    };
}

/// <summary>One batch, frozen at start: pane/connection binding, direction, both roots and the
/// per-file records. Its state is always derived from the rows beneath it, so the summary
/// cannot disagree with the files it is showing.</summary>
internal sealed class TransferTask
{
    internal TransferTask(FileTransferBinding binding, string paneLabel, bool upload,
        string localRoot, string remoteRoot, int topLevelCount, bool resumeCapable)
    {
        Binding = binding;
        PaneLabel = paneLabel;
        Upload = upload;
        LocalRoot = localRoot;
        RemoteRoot = remoteRoot;
        TopLevelCount = topLevelCount;
        ResumeCapable = resumeCapable;
    }

    internal Guid Id { get; } = Guid.NewGuid();
    internal FileTransferBinding Binding { get; }
    internal string PaneLabel { get; }
    internal bool Upload { get; }
    internal string LocalRoot { get; }
    internal string RemoteRoot { get; }
    internal int TopLevelCount { get; }
    internal bool ResumeCapable { get; }
    internal bool IsDirectoryMerge { get; init; }
    internal string Action => (IsDirectoryMerge ? "合并" : "") + (Upload ? "上传" : "下载");
    internal List<TransferItem> Items { get; } = [];
    internal string? BatchFailure { get; set; }
    internal bool BatchCancelled { get; set; }
    internal bool BatchUnconfirmed { get; set; }

    internal IEnumerable<TransferFile> Files => Items.OfType<TransferFile>();
    internal IEnumerable<TransferDirectory> Directories => Items.OfType<TransferDirectory>();

    internal static TransferTask Create(FileTransferBinding binding, string paneLabel, bool upload,
        string localRoot, string remoteRoot, TerminalFileEntry[] entries,
        HashSet<string> replacements, bool resumeCapable)
    {
        var task = new TransferTask(binding, paneLabel, upload, localRoot, remoteRoot,
            entries.Length, resumeCapable);
        for (int index = 0; index < entries.Length; index++)
        {
            var entry = entries[index];
            string local = WindowsTerminalFiles.Join(false, localRoot, entry.Name);
            string remote = WindowsTerminalFiles.Join(true, remoteRoot, entry.Name);
            if (entry.Directory)
            {
                task.Items.Add(new TransferDirectory(binding, index, entry.Name, local, remote,
                    entry.Name, expanded: false, isTopLevelRoot: true));
            }
            else
            {
                task.AddFile(index, entry.Name, local, remote, entry.Name,
                    replacements.Contains(entry.Name), entry.Size, directoryChild: false);
            }
        }
        return task;
    }

    private TransferFile AddFile(int topLevel, string topLevelName, string local, string remote,
        string name, bool replace, ulong? knownSize, bool directoryChild)
    {
        var existing = Files.FirstOrDefault(file => file.SameEndpoint(Upload, local, remote));
        if (existing != null) return existing;
        var created = new TransferFile(Guid.NewGuid(), Binding, Upload, local, remote, name,
            replace, ResumeCapable, knownSize, topLevel, topLevelName, directoryChild);
        Items.Add(created);
        return created;
    }

    /// <summary>Registers the planned subtree under a top-level directory as its own ordered
    /// rows: directories become mkdir steps, regular files become records with their own full
    /// paths and their own transfer ids. Called once per successful listing.</summary>
    internal void ApplyDirectoryPlan(TransferDirectory root, IReadOnlyList<PlannedTransferEntry> planned)
    {
        int index = Items.IndexOf(root);
        if (index < 0 || root.Expanded) return;
        root.Expanded = true;
        var inserted = new List<TransferItem>();
        foreach (var entry in planned)
        {
            if (entry.Directory)
            {
                if (Directories.Any(dir => string.Equals(dir.LocalPath, entry.LocalPath, StringComparison.Ordinal) &&
                        string.Equals(dir.RemotePath, entry.RemotePath, StringComparison.Ordinal)))
                    continue;
                inserted.Add(new TransferDirectory(root.Binding, root.TopLevel, root.TopLevelName,
                    entry.LocalPath, entry.RemotePath, root.TopLevelName + "/" + entry.Relative,
                    expanded: true, isTopLevelRoot: false));
                continue;
            }
            var existing = Files.FirstOrDefault(file =>
                string.Equals(file.LocalPath, entry.LocalPath, StringComparison.Ordinal) &&
                string.Equals(file.RemotePath, entry.RemotePath, StringComparison.Ordinal));
            if (existing != null)
            {
                if (!Items.Contains(existing)) inserted.Add(existing);
                continue;
            }
            inserted.Add(new TransferFile(Guid.NewGuid(), root.Binding, Upload,
                entry.LocalPath, entry.RemotePath, root.TopLevelName + "/" + entry.Relative,
                replace: false, ResumeCapable, entry.Size, root.TopLevel, root.TopLevelName,
                directoryChild: true));
        }
        Items.InsertRange(index + 1, inserted);
    }

    internal IEnumerable<TransferItem> NextWork()
    {
        foreach (var item in Items.ToArray())
        {
            switch (item)
            {
                case TransferFile file when file.NeedsWork:
                    yield return file;
                    break;
                case TransferDirectory directory when directory.Retryable:
                    yield return directory;
                    break;
            }
        }
    }

    internal int CompletedFiles => Files.Count(file => file.State == TransferFileState.Done);

    internal int CompletedTopLevelCount => Items.GroupBy(item => item.TopLevel).Count(group => group.All(item => item switch
    {
        TransferFile file => file.IsDone,
        TransferDirectory directory => directory.IsCreated || directory.State == TransferDirectoryState.Skipped,
        _ => false
    }));

    internal int WaitingCount => Files.Count(file => file.State == TransferFileState.Waiting) +
        Directories.Count(directory => directory.Retryable && !directory.Expanded);

    internal int ContinuableCount =>
        Files.Count(file => file.CanContinue || file.State == TransferFileState.Waiting) +
        Directories.Count(directory => directory.Retryable);

    internal bool CanContinue => ContinuableCount > 0;
    internal bool CanRestart => !IsDirectoryMerge && Files.Any(file => file.State == TransferFileState.RestartRequired);
    internal bool CanVerify => (IsDirectoryMerge && BatchUnconfirmed) || Files.Any(file => file.State == TransferFileState.Unconfirmed);

    internal bool IsRunning => Items.Any(item => item switch
    {
        TransferFile file => file.State is TransferFileState.Transferring
            or TransferFileState.Resuming or TransferFileState.Cancelling,
        TransferDirectory directory => directory.State is TransferDirectoryState.Planning
            or TransferDirectoryState.Creating,
        _ => false
    });

    internal TransferTaskState State
    {
        get
        {
            if (Items.Any(item => item switch
                {
                    TransferFile file => file.State is TransferFileState.Transferring
                        or TransferFileState.Resuming,
                    TransferDirectory directory => directory.State is TransferDirectoryState.Planning
                        or TransferDirectoryState.Creating,
                    _ => false
                }))
                return TransferTaskState.Running;
            if (Files.Any(file => file.State == TransferFileState.Cancelling))
                return TransferTaskState.Cancelling;
            if (Files.Any(file => file.State == TransferFileState.Unconfirmed) || BatchUnconfirmed)
                return TransferTaskState.Unconfirmed;
            if (Files.Any(file => file.State == TransferFileState.RestartRequired))
                return TransferTaskState.RestartRequired;
            if (Files.Any(file => file.CanContinue))
                return TransferTaskState.Resumable;
            if (Files.Any(file => file.State == TransferFileState.Failed) ||
                Directories.Any(directory => directory.State == TransferDirectoryState.Failed) ||
                BatchFailure != null)
                return TransferTaskState.Failed;
            if (Files.Any(file => file.State == TransferFileState.Cancelled) ||
                Directories.Any(directory => directory.State == TransferDirectoryState.Cancelled) ||
                BatchCancelled)
                return TransferTaskState.Cancelled;
            if (Files.Any(file => file.State == TransferFileState.Waiting) ||
                Directories.Any(directory => directory.Retryable))
                return TransferTaskState.Resumable;
            return TransferTaskState.Finished;
        }
    }

    internal string StateLabel => State switch
    {
        TransferTaskState.Running => TopLevelCount <= 1
            ? "进行中"
            : $"进行中 {Math.Min(CompletedTopLevelCount + 1, Math.Max(1, TopLevelCount))}/{TopLevelCount}",
        TransferTaskState.Cancelling => "正在取消…",
        TransferTaskState.Cancelled => "已取消",
        TransferTaskState.Failed => "已失败",
        TransferTaskState.Resumable => $"可继续 {ContinuableCount} 项",
        TransferTaskState.RestartRequired => "需重新开始",
        TransferTaskState.Unconfirmed => "结果待确认",
        TransferTaskState.Finished => "已完成",
        _ => "未知"
    };

    /// <summary>The original connection is gone. Unfinished file rows become explicit restarts
    /// with the reason shown; an unknown outcome is kept for checking instead of being guessed.</summary>
    internal void InvalidateConnection(string reason)
    {
        foreach (var file in Files)
        {
            if (file.IsDone || file.State == TransferFileState.Unconfirmed) continue;
            file.State = TransferFileState.RestartRequired;
            file.Reason = reason;
        }
        foreach (var directory in Directories)
        {
            if (directory.IsCreated || directory.State == TransferDirectoryState.Skipped) continue;
            directory.State = TransferDirectoryState.Failed;
            directory.Reason = reason;
        }
    }
}

/// <summary>Turns a failed attempt into exactly one state. Pure, so every rule is pinned
/// without a daemon and there is only one place that decides whether a partial can be
/// continued rather than several that might disagree.</summary>
internal static class FileTransferFailure
{
    internal static TransferFileState Classify(Exception error, bool resumeCapable, bool stopping)
    {
        if (error is ManagementResultUnknownException) return TransferFileState.Unconfirmed;
        if (error is DaemonInstanceChangedException or TransferConnectionLostException)
            return TransferFileState.RestartRequired;
        if (error is HttpRequestException http)
        {
            int status = http.StatusCode is { } code ? (int)code : 0;
            string message = http.Message.ToLowerInvariant();
            if (status == 0) return TransferFileState.Unconfirmed;
            if (status == 409)
            {
                if (message.Contains("resume_rejected", StringComparison.Ordinal))
                    return TransferFileState.RestartRequired;
                if (message.Contains("already running", StringComparison.Ordinal) ||
                    message.Contains("already completed", StringComparison.Ordinal) ||
                    message.Contains("outcome is unknown", StringComparison.Ordinal))
                    return TransferFileState.Unconfirmed;
                if (message.Contains("active", StringComparison.Ordinal) ||
                    message.Contains("in progress", StringComparison.Ordinal))
                    return resumeCapable ? TransferFileState.Resumable : TransferFileState.Failed;
                return TransferFileState.RestartRequired;
            }
            if (status == 410) return TransferFileState.Cancelled;
            if (status == 400)
                return resumeCapable ? TransferFileState.Resumable : TransferFileState.Failed;
        }
        if (stopping) return TransferFileState.Cancelled;
        return resumeCapable ? TransferFileState.Resumable : TransferFileState.Failed;
    }

    internal static bool IsCancellation(Exception error)
    {
        if (error is OperationCanceledException) return true;
        if (error is HttpRequestException { StatusCode: System.Net.HttpStatusCode.Gone } gone &&
            gone.Message.Contains("cancel", StringComparison.OrdinalIgnoreCase)) return true;
        if (error is ManagementResultUnknownException inner &&
            inner.InnerException is HttpRequestException { StatusCode: System.Net.HttpStatusCode.Gone })
            return true;
        return false;
    }
}

/// <summary>Reconciles an "unknown" row with the daemon's transfer receipt or task status.
/// Nothing is re-sent until the real outcome is known.</summary>
internal static class TransferReconciliation
{
    internal static void Apply(TransferFile file, ManagedTransfer? transfer, string? previousStatus)
    {
        if (transfer != null)
        {
            file.DaemonObserved = true;
            file.ResumedFrom = transfer.ResumedFrom;
            file.Bytes = transfer.Bytes;
            if (transfer.Total is { } total) file.Total = total;
            if (!string.IsNullOrEmpty(transfer.Sha256)) file.Sha256 = transfer.Sha256;
            switch (transfer.Status)
            {
                case "succeeded":
                    file.State = TransferFileState.Done;
                    file.Reason = null;
                    file.Bytes = transfer.Bytes;
                    file.Total = transfer.Total ?? transfer.Bytes;
                    file.ResumedFrom = transfer.ResumedFrom;
                    break;
                case "paused":
                    file.State = TransferFileState.Cancelled;
                    file.Reason = string.IsNullOrEmpty(transfer.Error)
                        ? "传输已取消，可按原 transfer_id 继续"
                        : transfer.Error;
                    break;
                case "failed":
                    file.Reason = string.IsNullOrEmpty(transfer.Error) ? "daemon 报告传输失败" : transfer.Error;
                    file.State = ClassifyFailureText(transfer.Error, file.ResumeCapable);
                    break;
                case "running":
                    file.State = TransferFileState.Unconfirmed;
                    file.Reason = "原传输仍在 daemon 中运行，请稍后再次核对";
                    break;
                default:
                    file.State = TransferFileState.Unconfirmed;
                    file.Reason = string.IsNullOrEmpty(transfer.Error)
                        ? "daemon 未确认传输结果"
                        : transfer.Error;
                    break;
            }
            return;
        }
        if (previousStatus == null) return;
        file.DaemonObserved = true;
        switch (previousStatus)
        {
            case "succeeded":
                file.State = TransferFileState.Done;
                file.Reason = null;
                file.Bytes ??= file.KnownSize;
                file.Total ??= file.Bytes;
                break;
            case "paused":
            case "canceled":
            case "cancelled":
                file.State = TransferFileState.Cancelled;
                file.Reason = "传输回执显示已暂停，可按原 transfer_id 继续";
                break;
            case "failed":
                file.State = file.ResumeCapable ? TransferFileState.Resumable : TransferFileState.Failed;
                file.Reason = "传输回执显示已失败";
                break;
            default:
                file.State = TransferFileState.Unconfirmed;
                file.Reason = $"传输回执状态仍待确认：{previousStatus}";
                break;
        }
    }

    internal static TransferFileState ClassifyFailureText(string? error, bool resumeCapable)
    {
        string message = (error ?? "").ToLowerInvariant();
        if (message.Contains("resume_rejected", StringComparison.Ordinal) ||
            message.Contains("resume rejected", StringComparison.Ordinal) ||
            message.Contains("destination already exists", StringComparison.Ordinal) ||
            message.Contains("destination changed", StringComparison.Ordinal) ||
            message.Contains("no longer a regular file", StringComparison.Ordinal))
            return TransferFileState.RestartRequired;
        if (message.Contains("unknown", StringComparison.Ordinal) ||
            message.Contains("already running", StringComparison.Ordinal))
            return TransferFileState.Unconfirmed;
        return resumeCapable ? TransferFileState.Resumable : TransferFileState.Failed;
    }
}
