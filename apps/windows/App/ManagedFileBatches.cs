using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>Where one side of a managed file batch lives. Local is this machine; remote is a
/// frozen host chain (profile, jump hosts and proxy profiles) captured before any planning.</summary>
internal sealed record ManagedFileEndpoint(bool IsRemote, SharedHostRoute? Route)
{
    internal static readonly ManagedFileEndpoint Local = new(false, null);
    internal static ManagedFileEndpoint Remote(SharedHostRoute route) => new(true, route);
    internal string Title => IsRemote ? $"{Route!.Host.Name} · {Route.Host.Address}" : "本机";
}

/// <summary>The frozen selection a batch starts from: both endpoints, the source directory and
/// the exact entries the user selected. Nothing here is re-read from the panel later.</summary>
internal sealed record ManagedFileBatchSource(ManagedFileEndpoint Endpoint, string Directory,
    TerminalFileEntry[] Entries, Guid Revision, string DaemonInstance);

/// <summary>One regular file of a managed batch: its own durable transfer_id, direction and
/// frozen paths. Its request is built once and sent verbatim; a resumed row reuses the id.</summary>
internal sealed record ManagedFileUnit(ManagedTransferRequest Request, string RelativePath, ulong? Size)
{
    internal Guid Id => Request.TransferId;
}

internal sealed class ManagedFileBatchPlan
{
    internal ManagedFileBatchPlan(ManagedFileEndpoint source, string sourceDirectory,
        ManagedFileEndpoint destination, string destinationDirectory, Guid revision, string daemonInstance,
        string[] directories, ManagedFileUnit[] files)
    {
        Source = source;
        SourceDirectory = sourceDirectory;
        Destination = destination;
        DestinationDirectory = destinationDirectory;
        Revision = revision;
        DaemonInstance = daemonInstance;
        Directories = directories;
        Files = files;
    }

    internal Guid Id { get; } = Guid.NewGuid();
    internal ManagedFileEndpoint Source { get; }
    internal string SourceDirectory { get; }
    internal ManagedFileEndpoint Destination { get; }
    internal string DestinationDirectory { get; }
    internal Guid Revision { get; }
    /// <summary>The daemon instance the plan was frozen against (endpoint + process id).</summary>
    internal string DaemonInstance { get; }
    /// <summary>Destination-side directories to create exclusively, parents before children.</summary>
    internal string[] Directories { get; }
    internal ManagedFileUnit[] Files { get; }
    internal SharedHostRoute[] Routes => new[] { Source.Route, Destination.Route }
        .Where(route => route != null).Select(route => route!).ToArray();
    internal ManagedFileUnit[] Replacements => Files.Where(file => file.Request.Replace).ToArray();
    internal bool IsExchange => Source.IsRemote && Destination.IsRemote;
    internal int ItemCount => Directories.Length + Files.Length;
    internal string Title => IsExchange ? "跨主机复制" : "并行传输";

    internal ManagedFileBatchPlan WithReplacements(IReadOnlySet<Guid> approved)
    {
        var selected = Files.Where(file => !file.Request.Replace || approved.Contains(file.Id)).ToArray();
        if (selected.Length == 0 && Directories.Length == 0)
            throw new IOException("已跳过所有文件。请勾选要覆盖的文件，或取消批次。");
        return selected.Length == Files.Length ? this : new ManagedFileBatchPlan(Source, SourceDirectory,
            Destination, DestinationDirectory, Revision, DaemonInstance, Directories, selected);
    }
}

/// <summary>One row of a managed batch. The vocabulary mirrors the macOS ManagedFileState so
/// both native clients mean the same thing by paused, unknown and cancelled.</summary>
internal enum ManagedFileState
{
    Waiting,
    Submitting,
    Running,
    Paused,
    Succeeded,
    Failed,
    Unknown,
    Cancelled
}

internal sealed class ManagedFileRow(ManagedFileUnit unit)
{
    internal ManagedFileUnit Unit { get; } = unit;
    internal ManagedFileState State { get; set; } = ManagedFileState.Waiting;
    /// <summary>The last daemon-owned snapshot of this transfer. Null before the first reply.</summary>
    internal ManagedTransfer? Transfer { get; set; }
    internal string? Error { get; set; }
    internal Guid Id => Unit.Id;

    internal string StateLabel(bool pauseRequested, bool running) => State switch
    {
        ManagedFileState.Waiting => pauseRequested && !running ? "等待继续" : "排队中",
        ManagedFileState.Submitting => "派发中",
        ManagedFileState.Running => "运行中",
        ManagedFileState.Paused => "已暂停",
        ManagedFileState.Succeeded => "已完成",
        ManagedFileState.Failed => "失败",
        ManagedFileState.Unknown => "结果未知",
        ManagedFileState.Cancelled => "已取消",
        _ => "未知"
    };
}

/// <summary>The read-only exit-protection view of the queue. Agent C consumes this through
/// MainWindow.GetManagedBatchExitState(). Only confirmed running work is labelled Accepted.</summary>
internal enum ManagedBatchExitState
{
    Queued,
    Dispatching,
    Accepted,
    Unknown,
    Paused,
    Failed
}

internal sealed record ManagedBatchExitItem(string TaskId, string BatchId, string DaemonInstance,
    ManagedBatchExitState State, string? DirectoryPath = null);

internal sealed record ManagedBatchExitSnapshot(long Version, ManagedBatchExitItem[] Items);

/// <summary>What a batch run needs from the window/daemon. Kept as an interface so the queue
/// rules (concurrency cap, pause, cancel-unstarted, 429 backoff, unknown handling) are pinned
/// by model tests without a window or real daemon.</summary>
internal interface IManagedFileBatchHost
{
    bool Available { get; }
    bool IsRevisionCurrent(Guid revision);
    Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid revision, CancellationToken ct);
    Task<ManagedTransfer> StartTransferAsync(ManagedTransferRequest request, Guid revision, CancellationToken ct);
    Task<ManagedTransfer> ResumeTransferAsync(Guid id, Guid revision, CancellationToken ct);
    Task<ManagedTransfer> PauseTransferAsync(Guid id, Guid revision, CancellationToken ct);
    Task<ManagedTransfer> GetTransferAsync(Guid id, Guid revision, CancellationToken ct);
    Task CreateDirectoryAsync(ManagedFileEndpoint endpoint, string path, Guid revision, CancellationToken ct);
    /// <summary>Called when a run stops scheduling. Only refreshes panes that still point at the
    /// frozen destination directory, never writes a path draft, selection or focus.</summary>
    void RefreshBatchDestination(ManagedFileBatchPlan plan);
    /// <summary>Lets the UI observe state/progress changes; may be called from any await
    /// continuation carrying that context.</summary>
    void OnBatchChanged();
}

/// <summary>What planning needs from the daemon: capability checks, route verification and
/// remote directory pages. Local directories are read directly.</summary>
internal interface IManagedFilePlannerApi
{
    bool Supports(string capability);
    Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid revision, CancellationToken ct);
    Task<TerminalFileListing> ListRemoteDirectoryAsync(string host, string path, Guid revision, CancellationToken ct);
}

/// <summary>Read-only preview planning. Each planned regular file gets its own durable transfer
/// id, parents are ordered before children, and no directory is merged implicitly: an existing
/// same-named destination directory (or any non-regular conflict) refuses the whole plan.</summary>
internal static class ManagedFilePlanner
{
    internal static async Task<TerminalFileListing> ListAsync(IManagedFilePlannerApi api,
        ManagedFileEndpoint endpoint, string path, Guid revision, CancellationToken ct)
    {
        if (!endpoint.IsRemote) return WindowsTerminalFiles.List(WindowsTerminalFiles.Absolute(path));
        var route = endpoint.Route ?? throw new IOException("缺少目标主机路由。");
        return await api.ListRemoteDirectoryAsync(route.Host.Name, path, revision, ct).ConfigureAwait(false);
    }

    internal static async Task<ManagedFileBatchPlan> BuildAsync(IManagedFilePlannerApi api,
        ManagedFileBatchSource source, ManagedFileEndpoint destination, string destinationPath,
        CancellationToken ct)
    {
        if (source.Entries.Length == 0 || source.Entries.Any(entry => !entry.Transferable))
            throw new IOException("请选择普通文件或目录。符号链接与特殊文件不参与传输。");
        if (!source.Endpoint.IsRemote && !destination.IsRemote)
            throw new IOException("请选择远端传输目标。");
        SharedHostRoute[] routes = new[] { source.Endpoint.Route, destination.Route }
            .Where(route => route != null).Select(route => route!).ToArray();
        await api.VerifyRoutesAsync(routes, source.Revision, ct).ConfigureAwait(false);
        var from = await ListAsync(api, source.Endpoint, source.Directory, source.Revision, ct).ConfigureAwait(false);
        var to = await ListAsync(api, destination, destinationPath, source.Revision, ct).ConfigureAwait(false);
        // Windows local names are compared without case; remote names are exact.
        var destinationNames = destination.IsRemote ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase;
        // Reserve files and directories together, including descendants. Two distinct
        // SFTP names may refer to the very same local path, even in an empty directory.
        var destinations = new Dictionary<string, string>(destinationNames);
        void Reserve(string relative)
        {
            string path = JoinRelative(destination.IsRemote, to.Path, relative);
            if (!destinations.TryAdd(path, relative))
                throw new IOException($"目标路径冲突：「{destinations[path]}」和「{relative}」指向同一位置。请更名或分开传输。");
        }
        var directories = new List<string>();
        var files = new List<ManagedFileUnit>();
        var selectedNames = new HashSet<string>(StringComparer.Ordinal);
        foreach (var chosen in source.Entries)
        {
            ct.ThrowIfCancellationRequested();
            var entry = from.Entries.FirstOrDefault(item => item.Name == chosen.Name && item.Kind == chosen.Kind);
            if (!selectedNames.Add(chosen.Name) || entry == null)
                throw new IOException("目录内容已变化，请重新预览。");
            Reserve(entry.Name);
            var existing = to.Entries.FirstOrDefault(item => destinationNames.Equals(item.Name, entry.Name));
            if (existing != null && !(entry.Regular && existing.Regular))
                throw new IOException($"目标已有同名项目「{entry.Name}」。请先另选目录或更名。");
            if (entry.Directory)
            {
                if (destination.IsRemote && !api.Supports("sftp.mkdir_exclusive"))
                    throw new IOException("当前服务不支持并行创建目录。");
                var pending = new Queue<(string Relative, int Depth)>();
                pending.Enqueue((entry.Name, 0));
                while (pending.Count > 0)
                {
                    ct.ThrowIfCancellationRequested();
                    var (relative, depth) = pending.Dequeue();
                    if (depth >= 64) throw new IOException("目录深度超过 64 层。");
                    directories.Add(JoinRelative(destination.IsRemote, to.Path, relative));
                    string childrenDirectory = JoinRelative(source.Endpoint.IsRemote, from.Path, relative);
                    var children = await ListAsync(api, source.Endpoint, childrenDirectory, source.Revision, ct)
                        .ConfigureAwait(false);
                    foreach (var child in children.Entries)
                    {
                        if (!child.Transferable || !WindowsTerminalFiles.IsRemoteName(child.Name))
                            throw new IOException($"目录包含符号链接或特殊文件「{child.Name}」。");
                        string next = relative + "/" + child.Name;
                        Reserve(next);
                        if (child.Directory) pending.Enqueue((next, depth + 1));
                        else files.Add(Unit(source.Endpoint, from.Path, destination, to.Path, next, child.Size,
                            replace: false));
                        if (pending.Count + files.Count > 10_000)
                            throw new IOException("单个目录最多传输 10,000 项。");
                    }
                }
            }
            else
            {
                files.Add(Unit(source.Endpoint, from.Path, destination, to.Path, entry.Name, entry.Size,
                    replace: existing != null));
            }
            if (directories.Count + files.Count > 10_000)
                throw new IOException("单个批次最多传输 10,000 项。");
        }
        await api.VerifyRoutesAsync(routes, source.Revision, ct).ConfigureAwait(false);
        return new ManagedFileBatchPlan(source.Endpoint, from.Path, destination, to.Path, source.Revision,
            source.DaemonInstance, directories.ToArray(), files.ToArray());
    }

    internal static string JoinRelative(bool remote, string directory, string relative)
    {
        string path = directory;
        foreach (string part in relative.Split('/', StringSplitOptions.RemoveEmptyEntries))
            path = WindowsTerminalFiles.Join(remote, path, part);
        return path;
    }

    private static ManagedFileUnit Unit(ManagedFileEndpoint source, string sourceDirectory,
        ManagedFileEndpoint destination, string destinationDirectory, string relative, ulong? size, bool replace)
    {
        string sourcePath = JoinRelative(source.IsRemote, sourceDirectory, relative);
        string destinationPath = JoinRelative(destination.IsRemote, destinationDirectory, relative);
        ManagedTransferRequest request;
        if (!source.IsRemote && destination.IsRemote)
        {
            request = new(destination.Route!.Host.Name, "upload", destinationPath, sourcePath,
                Guid.NewGuid(), replace);
        }
        else if (source.IsRemote && !destination.IsRemote)
        {
            request = new(source.Route!.Host.Name, "download", sourcePath, destinationPath,
                Guid.NewGuid(), replace);
        }
        else if (source.IsRemote && destination.IsRemote)
        {
            string fromHost = source.Route!.Host.Name;
            string toHost = destination.Route!.Host.Name;
            if (fromHost == toHost) throw new IOException("请选择另一台主机作为复制目标。");
            // One transfer_id carries both phases in the daemon's private staging: source
            // download, then destination upload. The client never sees or writes the staging.
            request = new(fromHost, "exchange", sourcePath, null, Guid.NewGuid(), replace,
                DestinationHost: toHost, DestinationPath: destinationPath);
        }
        else throw new IOException("请选择远端传输目标。");
        return new(request, relative, size);
    }
}

/// <summary>One managed batch: the local scheduler for not-yet-dispatched files plus the
/// daemon-owned transfers it started. Only the daemon owns dispatched files; this run keeps
/// their ids and states and never re-sends a row whose outcome is unknown.</summary>
internal sealed class ManagedFileBatchRun
{
    private readonly ManagedFileRow[] rows;
    private readonly HashSet<Guid> pausingFiles = [];
    private readonly object claimLock = new();
    private Task? execution;
    private bool creatingDirectory;
    internal string? UnconfirmedDirectory { get; private set; }
    internal string? DirectoryCheck { get; private set; }

    /// <summary>Atomically takes the next queued row and marks it dispatching, so two workers can
    /// never pick the same unit even when continuations run concurrently.</summary>
    private int ClaimWaiting()
    {
        lock (claimLock)
        {
            for (int index = 0; index < rows.Length; index++)
            {
                if (rows[index].State != ManagedFileState.Waiting) continue;
                rows[index].State = ManagedFileState.Submitting;
                return index;
            }
            return -1;
        }
    }

    internal ManagedFileBatchRun(ManagedFileBatchPlan plan, int concurrency)
    {
        Plan = plan;
        Concurrency = Math.Max(1, Math.Min(3, concurrency));
        rows = plan.Files.Select(file => new ManagedFileRow(file)).ToArray();
    }

    internal ManagedFileBatchPlan Plan { get; }
    internal int Concurrency { get; }
    /// <summary>The window/daemon binding that launched this run; null before the first start.</summary>
    internal IManagedFileBatchHost? Host { get; private set; }
    internal IReadOnlyList<ManagedFileRow> Rows => rows;
    internal int CreatedDirectories { get; private set; }
    internal bool Running { get; private set; }
    internal bool PauseRequested { get; private set; }
    internal bool CancelRequested { get; private set; }
    internal bool Abandoned { get; private set; }
    internal bool Reconciling { get; private set; }
    internal string? Error { get; private set; }
    internal IReadOnlySet<Guid> PausingFiles => pausingFiles;
    internal Task Execution => execution ?? Task.CompletedTask;

    internal int Completed => rows.Count(row => row.State == ManagedFileState.Succeeded) + CreatedDirectories;
    internal int ActiveCount => rows.Count(row => row.State is ManagedFileState.Submitting or ManagedFileState.Running);
    internal bool HasUnknown => UnconfirmedDirectory != null || rows.Any(row => row.State == ManagedFileState.Unknown);
    internal bool HasPending => (!CancelRequested && CreatedDirectories < Plan.Directories.Length) ||
        rows.Any(row => row.State is ManagedFileState.Waiting or ManagedFileState.Failed or ManagedFileState.Paused);
    internal bool CanContinue => !Running && !Reconciling && HasPending && !HasUnknown && !Abandoned;

    /// <summary>Resumes unfinished rows. Only explicit rows in paused/failed state are put back in
    /// the queue; unknown rows are never auto-continued (they must be reconciled first).</summary>
    internal void Start(IManagedFileBatchHost host)
    {
        if (Running || Reconciling || Abandoned || HasUnknown || !HasPending ||
            !host.Available || !host.IsRevisionCurrent(Plan.Revision)) return;
        foreach (var row in rows)
        {
            if (row.State is ManagedFileState.Paused or ManagedFileState.Failed)
            {
                row.State = ManagedFileState.Waiting;
                row.Error = null;
            }
        }
        pausingFiles.Clear();
        Launch(host);
    }

    private void Launch(IManagedFileBatchHost host)
    {
        Host = host;
        PauseRequested = false;
        CancelRequested = false;
        Error = null;
        Running = true;
        execution = Execute(host);
        host.OnBatchChanged();
    }

    /// <summary>Pauses one row: a queued row is simply taken out of the local queue without a
    /// daemon request; a dispatching/running row gets a single pause request while it is
    /// observed and keeps its original transfer id.</summary>
    internal void PauseFile(Guid id)
    {
        var row = rows.FirstOrDefault(item => item.Id == id);
        if (row == null) return;
        if (row.State == ManagedFileState.Waiting)
        {
            row.State = ManagedFileState.Paused;
            return;
        }
        if (Running && row.State is ManagedFileState.Submitting or ManagedFileState.Running)
            pausingFiles.Add(id);
    }

    /// <summary>Resumes one paused/failed row with the same frozen unit (and the same id).</summary>
    internal void ResumeFile(Guid id, IManagedFileBatchHost host)
    {
        if (Abandoned || HasUnknown || Reconciling || PauseRequested || CancelRequested ||
            !host.Available || !host.IsRevisionCurrent(Plan.Revision)) return;
        var row = rows.FirstOrDefault(item => item.Id == id && item.State is ManagedFileState.Paused or ManagedFileState.Failed);
        if (row == null) return;
        pausingFiles.Remove(id);
        row.State = ManagedFileState.Waiting;
        row.Error = null;
        if (!Running) Launch(host);
        else host.OnBatchChanged();
    }

    /// <summary>Stops the scheduler from dispatching anything new and requests a pause on rows
    /// already running in the daemon. Queued rows stay queued for a later explicit continue.</summary>
    internal void Pause()
    {
        if (!Running) return;
        PauseRequested = true;
    }

    /// <summary>Cancels only rows that were never dispatched. Files the daemon already accepted
    /// keep their own ids and continue to be observed.</summary>
    internal void CancelRemaining()
    {
        CancelRequested = true;
        foreach (var row in rows)
            if (row.State == ManagedFileState.Waiting) row.State = ManagedFileState.Cancelled;
    }

    private bool stopped;
    internal void StopScheduling() => stopped = Abandoned = true;

    // A failed route check invalidates the entire preview, even if the mapping later
    // changes back. Keep observing transfers already accepted by the original daemon.
    private async Task<bool> VerifyDispatchRoutes(IManagedFileBatchHost host)
    {
        try
        {
            await host.VerifyRoutesAsync(Plan.Routes, Plan.Revision, CancellationToken.None);
            return CanKeepScheduling(host);
        }
        catch (Exception ex)
        {
            Abandoned = true;
            Error ??= $"路由核对失败，已停止派发，请重新预览。{ex.Message}";
            return false;
        }
    }

    private bool CanKeepScheduling(IManagedFileBatchHost host) =>
        !PauseRequested && !CancelRequested && !Abandoned && host.Available &&
        host.IsRevisionCurrent(Plan.Revision) && !HasUnknown;

    private async Task Execute(IManagedFileBatchHost host)
    {
        try
        {
            await host.VerifyRoutesAsync(Plan.Routes, Plan.Revision, CancellationToken.None);
            // Parents are created exclusively in order before any file is dispatched. An
            // uncertain directory reply is never retried as a second exclusive mkdir.
            while (CanKeepScheduling(host) && CreatedDirectories < Plan.Directories.Length)
            {
                if (!await CreateNextDirectory(host)) return;
                CreatedDirectories++;
                host.OnBatchChanged();
            }
            if (!CanKeepScheduling(host)) return;
            do
            {
                var workers = new List<Task>();
                for (int index = 0; index < Math.Min(Concurrency, rows.Length); index++)
                    workers.Add(Worker(host));
                await Task.WhenAll(workers);
            }
            while (CanKeepScheduling(host) && rows.Any(row => row.State == ManagedFileState.Waiting));
            if (!host.Available || !host.IsRevisionCurrent(Plan.Revision))
                Error ??= "服务实例或配置已变化，未派发项已停止。";
        }
        catch (Exception error)
        {
            Error = error.Message;
            // A marked 429 was refused before the daemon reserved anything; the backoff loop
            // handles it. Every other failure invalidates the frozen plan's assumptions.
            if (error is not TerminalFileRateLimitException) Abandoned = true;
        }
        finally
        {
            Running = false;
            // Refreshes only panes still pointing at the frozen destination directory.
            host.RefreshBatchDestination(Plan);
            host.OnBatchChanged();
        }
    }

    private async Task<bool> CreateNextDirectory(IManagedFileBatchHost host)
    {
        int waits = 0;
        while (CanKeepScheduling(host))
        {
            try
            {
                await host.VerifyRoutesAsync(Plan.Routes, Plan.Revision, CancellationToken.None);
                if (!CanKeepScheduling(host)) return false;
                string path = Plan.Directories[CreatedDirectories];
                creatingDirectory = true;
                host.OnBatchChanged();
                try
                {
                    await host.CreateDirectoryAsync(Plan.Destination, path, Plan.Revision, CancellationToken.None);
                    return true;
                }
                catch (Exception ex) when (ex is ManagementResultUnknownException or DaemonInstanceChangedException
                    or OperationCanceledException)
                {
                    // No receipt ID for mkdir. A listing can show presence, never who created it.
                    UnconfirmedDirectory = path;
                    Abandoned = true;
                    Error = $"目录创建结果未知：{path}。请核对目标，原批次不会再次创建目录。";
                    return false;
                }
                finally
                {
                    creatingDirectory = false;
                }
            }
            catch (TerminalFileRateLimitException failure)
            {
                if (waits >= 3 || failure.Seconds is < 1 or > 300) throw;
                waits++;
                if (!await WaitForRateLimit(host, failure.Seconds, null)) return false;
            }
        }
        return false;
    }

    private async Task<bool> WaitForRateLimit(IManagedFileBatchHost host, int seconds, Guid? fileId)
    {
        var deadline = DateTime.UtcNow.AddSeconds(seconds);
        while (DateTime.UtcNow < deadline)
        {
            if (!CanKeepScheduling(host) || (fileId is { } id && pausingFiles.Contains(id))) return false;
            await Task.Delay(250);
        }
        if (!CanKeepScheduling(host)) return false;
        if (fileId is { } current && pausingFiles.Contains(current)) return false;
        return true;
    }

    private async Task Worker(IManagedFileBatchHost host)
    {
        while (CanKeepScheduling(host))
        {
            int index = ClaimWaiting();
            if (index < 0) return;
            var row = rows[index];
            var previous = row.Transfer;
            var unit = row.Unit;
            host.OnBatchChanged();
            try
            {
                if (!await VerifyDispatchRoutes(host))
                {
                    row.State = CancelRequested ? ManagedFileState.Cancelled : ManagedFileState.Waiting;
                    return;
                }
                if (pausingFiles.Remove(unit.Id))
                {
                    row.State = ManagedFileState.Paused;
                    continue;
                }
                ManagedTransfer transfer;
                try { transfer = await Dispatch(host, unit, previous); }
                catch (DaemonInstanceChangedException error)
                {
                    // The binding can change after the POST succeeded but before its
                    // result reached the window. Retain the id and never replay it.
                    MarkUnknown(row, error.Message);
                    host.OnBatchChanged();
                    return;
                }
                Apply(transfer, row);
                host.OnBatchChanged();
                await Observe(host, row);
            }
            catch (OperationCanceledException) when (!CanKeepScheduling(host) || pausingFiles.Contains(unit.Id))
            {
                bool individualPause = pausingFiles.Remove(unit.Id);
                row.State = CancelRequested ? ManagedFileState.Cancelled
                    : individualPause || previous != null ? ManagedFileState.Paused : ManagedFileState.Waiting;
            }
            catch (Exception error) when (error is ManagementResultUnknownException ||
                (previous != null && error is DaemonApiException { StatusCode: HttpStatusCode.Conflict }))
            {
                // Each unresolved receipt independently blocks new writes. Resolving one
                // row must never clear another worker's outstanding reservation.
                MarkUnknown(row, error.Message);
                host.OnBatchChanged();
                var recovered = await Recover(host, unit.Id);
                if (recovered != null)
                {
                    Apply(recovered, row);
                    host.OnBatchChanged();
                    await Observe(host, row);
                }
            }
            catch (Exception error)
            {
                row.State = ManagedFileState.Failed;
                row.Error = error.Message;
            }
            host.OnBatchChanged();
        }
    }

    private async Task<ManagedTransfer> Dispatch(IManagedFileBatchHost host, ManagedFileUnit unit,
        ManagedTransfer? previous)
    {
        int waits = 0;
        while (true)
        {
            // Recheck after every await, including route verification after a 429.
            if (!CanKeepScheduling(host) || pausingFiles.Contains(unit.Id))
                throw new OperationCanceledException();
            try
            {
                if (previous != null && previous.TransferId == unit.Id && previous.CanResume)
                    return await host.ResumeTransferAsync(unit.Id, Plan.Revision, CancellationToken.None);
                return await host.StartTransferAsync(unit.Request, Plan.Revision, CancellationToken.None);
            }
            catch (TerminalFileRateLimitException failure)
            {
                // Only a marked 429, emitted before the daemon reserved anything, may back off
                // and retry using the delay the server returned.
                if (waits >= 3 || failure.Seconds is < 1 or > 300) throw;
                waits++;
                if (!await WaitForRateLimit(host, failure.Seconds, unit.Id))
                    throw new OperationCanceledException();
                if (!await VerifyDispatchRoutes(host)) throw new OperationCanceledException();
            }
        }
    }

    private async Task<ManagedTransfer?> Recover(IManagedFileBatchHost host, Guid id)
    {
        for (int attempt = 0; attempt < RecoverAttempts; attempt++)
        {
            if (!host.IsRevisionCurrent(Plan.Revision) || stopped) return null;
            try { return await host.GetTransferAsync(id, Plan.Revision, CancellationToken.None); }
            catch (DaemonInstanceChangedException) { return null; }
            catch (Exception) { }
            await Task.Delay(RecoverDelayMs);
        }
        return null;
    }

    // Bounded retry policy for reading the original id after a lost/uncertain reply. Defaults
    // match the macOS batch; model tests shrink them so recovery paths run quickly.
    internal static int RecoverAttempts = 8;
    internal static int RecoverDelayMs = 500;
    internal static int ObservePollMs = 350;

    private async Task Observe(IManagedFileBatchHost host, ManagedFileRow row, bool readOnly = false)
    {
        bool pauseSent = readOnly;
        while (row.State == ManagedFileState.Running && !stopped)
        {
            if (!host.IsRevisionCurrent(Plan.Revision) || !host.Available)
            {
                MarkUnknown(row, "服务实例已变化，结果待确认。");
                return;
            }
            try
            {
                if ((PauseRequested || pausingFiles.Contains(row.Id)) && !pauseSent)
                {
                    // Consume the intent before the write. A missing response permits
                    // only GETs, even when the user later reconciles this row.
                    pauseSent = true;
                    pausingFiles.Remove(row.Id);
                    Apply(await host.PauseTransferAsync(row.Id, Plan.Revision, CancellationToken.None), row);
                }
                else
                {
                    Apply(await host.GetTransferAsync(row.Id, Plan.Revision, CancellationToken.None), row);
                }
            }
            catch (Exception error)
            {
                // Do not release the slot or let another worker dispatch until a GET
                // resolves this row. In particular a lost pause response is not retried.
                MarkUnknown(row, error.Message);
                host.OnBatchChanged();
                if (error is DaemonInstanceChangedException) return;
                var recovered = await Recover(host, row.Id);
                if (recovered == null) return;
                Apply(recovered, row);
            }
            host.OnBatchChanged();
            if (row.State == ManagedFileState.Running) await Task.Delay(ObservePollMs);
        }
    }

    private void Apply(ManagedTransfer transfer, ManagedFileRow row)
    {
        row.Transfer = transfer;
        row.State = ParseStatus(transfer);
        row.Error = transfer.Error;
        if (row.State != ManagedFileState.Running) pausingFiles.Remove(row.Id);
    }

    private static ManagedFileState ParseStatus(ManagedTransfer transfer) => transfer.Status switch
    {
        "running" => ManagedFileState.Running,
        "paused" => ManagedFileState.Paused,
        "failed" => ManagedFileState.Failed,
        "succeeded" => ManagedFileState.Succeeded,
        "cancelled" or "canceled" => ManagedFileState.Cancelled,
        "unknown" => ManagedFileState.Unknown,
        _ => ManagedFileState.Unknown
    };

    private void MarkUnknown(ManagedFileRow row, string message)
    {
        row.State = ManagedFileState.Unknown;
        row.Error = message.Contains("结果待确认", StringComparison.Ordinal)
            ? message : $"结果待确认。{message}";
        // There may still be an active channel: the slot is not released to dispatch another
        // file, so the chosen concurrency is never exceeded.
    }

    /// <summary>Re-reads the daemon's transfer records for unknown rows. Never sends a start or
    /// resume request; only GET /transfers/{id}.</summary>
    internal async Task ReconcileAsync(IManagedFileBatchHost host, IManagedFilePlannerApi? planner = null)
    {
        if (!HasUnknown || Running || Reconciling || !host.IsRevisionCurrent(Plan.Revision) || !host.Available)
            return;
        Reconciling = true;
        host.OnBatchChanged();
        try
        {
            if (UnconfirmedDirectory is { } path && planner != null)
            {
                try
                {
                    await host.VerifyRoutesAsync(Plan.Routes, Plan.Revision, CancellationToken.None);
                    await ManagedFilePlanner.ListAsync(planner, Plan.Destination, path, Plan.Revision, CancellationToken.None);
                    DirectoryCheck = "目录当前可读，无法确认由本次创建。请核对内容后重新规划。";
                }
                catch (Exception ex) { DirectoryCheck = $"无法核实目录：{ex.Message}"; }
                return;
            }
            foreach (var row in rows.Where(row => row.State == ManagedFileState.Unknown).ToArray())
            {
                var recovered = await Recover(host, row.Id);
                if (recovered == null) continue;
                Apply(recovered, row);
                host.OnBatchChanged();
                if (row.State == ManagedFileState.Running)
                {
                    Running = true;
                    host.OnBatchChanged();
                    try { await Observe(host, row, readOnly: true); }
                    finally { Running = false; }
                }
            }
        }
        finally
        {
            Reconciling = false;
            host.OnBatchChanged();
        }
    }

    /// <summary>Read-only queue items for exit protection. Terminal rows (succeeded, cancelled,
    /// and locally rejected failures that never reached the daemon) are excluded so a closed
    /// or reopened window only sees real outstanding work.</summary>
    internal IEnumerable<ManagedBatchExitItem> ExitItems()
    {
        string batch = Plan.Id.ToString("D");
        for (int index = CreatedDirectories; index < Plan.Directories.Length; index++)
        {
            bool current = index == CreatedDirectories;
            if (current && (creatingDirectory || UnconfirmedDirectory != null))
                yield return new($"{batch}:dir:{index}", batch, Plan.DaemonInstance,
                    creatingDirectory ? ManagedBatchExitState.Dispatching : ManagedBatchExitState.Unknown,
                    Plan.Directories[index]);
            else if (!Abandoned && !CancelRequested)
                yield return new($"{batch}:dir:{index}", batch, Plan.DaemonInstance, ManagedBatchExitState.Queued);
        }
        foreach (var row in rows)
        {
            ManagedBatchExitState? state = row.State switch
            {
                ManagedFileState.Waiting => Abandoned ? null : ManagedBatchExitState.Queued,
                ManagedFileState.Submitting => ManagedBatchExitState.Dispatching,
                ManagedFileState.Running => ManagedBatchExitState.Accepted,
                ManagedFileState.Paused => row.Transfer != null ? ManagedBatchExitState.Paused : ManagedBatchExitState.Queued,
                ManagedFileState.Failed => row.Transfer != null ? ManagedBatchExitState.Failed : null,
                ManagedFileState.Unknown => ManagedBatchExitState.Unknown,
                _ => null
            };
            if (state is { } known)
                yield return new(row.Id.ToString("D"), batch, Plan.DaemonInstance, known);
        }
    }
}

/// <summary>Workspace-owned list of managed batches. The queue outlives every dialog and the
/// file panel; closing an observation view never stops scheduling or cancels a transfer.</summary>
internal sealed class ManagedFileBatches
{
    private readonly List<ManagedFileBatchRun> runs = [];

    internal IReadOnlyList<ManagedFileBatchRun> Runs => runs;

    internal ManagedFileBatchRun CreateAndStart(ManagedFileBatchPlan plan, int concurrency,
        IManagedFileBatchHost host)
    {
        var existing = runs.FirstOrDefault(run => run.Plan.Id == plan.Id);
        if (existing != null) return existing;
        var run = new ManagedFileBatchRun(plan, concurrency);
        runs.Insert(0, run);
        run.Start(host);
        return run;
    }

    internal void Remove(ManagedFileBatchRun run)
    {
        if (!run.Running && !run.Reconciling) runs.Remove(run);
    }

    internal void StopScheduling()
    {
        foreach (var run in runs) run.StopScheduling();
    }

    /// <summary>Builds one immutable, deduplicated snapshot of all outstanding queue items.
    /// Order: runs newest first, pending directory steps then rows in plan order.</summary>
    internal ManagedBatchExitItem[] ExitItems()
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var items = new List<ManagedBatchExitItem>();
        foreach (var run in runs)
            foreach (var item in run.ExitItems())
                if (seen.Add(item.TaskId)) items.Add(item);
        return items.ToArray();
    }
}
