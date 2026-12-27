using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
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
    TerminalFileEntry[] Entries, Guid Revision, string DaemonInstance, ManagedFileSourceGroup[]? PickedGroups = null);

internal sealed record ManagedFileSourceGroup(string Directory, TerminalFileEntry[] Entries);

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
        string[] directories, ManagedFileUnit[] files, ManagedCopyPreview? preview = null,
        ManagedFileSourceGroup[]? pickedGroups = null)
    {
        Source = source;
        SourceDirectory = sourceDirectory;
        Destination = destination;
        DestinationDirectory = destinationDirectory;
        Revision = revision;
        DaemonInstance = daemonInstance;
        Directories = directories;
        Files = files;
        Preview = preview;
        PickedGroups = pickedGroups;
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
    internal ManagedCopyPreview? Preview { get; }
    internal ManagedFileSourceGroup[]? PickedGroups { get; }
    internal SharedHostRoute[] Routes => ManagedFilePlanner.Routes(Source, Destination);
    internal bool IsExchange => Source.IsRemote && Destination.IsRemote;
    internal bool IsSameHost => ManagedFilePlanner.SameHost(Source, Destination);
    internal int ItemCount => Directories.Length + Files.Length;
    internal string Title => IsSameHost ? "同主机复制" : IsExchange ? "跨主机复制" : "并行传输";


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

/// <summary>What read-only planning and confirmation need from the daemon.</summary>
internal interface IManagedFilePlannerApi
{
    bool Supports(string capability);
    Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid revision, CancellationToken ct);
    Task<TerminalFileListing> ListRemoteDirectoryAsync(string host, string path, Guid revision, CancellationToken ct);
    Task<TerminalFileListing> ListRemoteDirectoryAsync(SharedHostRoute route, string path, Guid revision,
        CancellationToken ct) => ListRemoteDirectoryAsync(route.Host.Name, path, revision, ct);
    Task<string> FingerprintAsync(SharedHostRoute route, string path, Guid revision, CancellationToken ct) =>
        Task.FromException<string>(new IOException("当前服务无法读取目标文件摘要。"));
}

internal enum ManagedConflictChoice { Skip, KeepBoth, Replace }

internal sealed record ManagedCopyConflict(string RelativePath, string Alternate, bool CanReplace);

internal sealed record ManagedCopyStep(Guid Id, TerminalFileEntry Entry, string RelativePath, string SourcePath,
    string TargetPath, bool ReusedDirectory, int? Conflict, string? ReplacementPath = null,
    ManagedFileVersion? SourceVersion = null, ManagedFileVersion? TargetVersion = null, string? TargetHash = null);

internal sealed record ManagedCopyPreview(bool BindsVersions, ManagedCopyStep[] Steps, ManagedCopyConflict[] Conflicts);

/// <summary>Read-only planning. The preview stores both destinations for a regular-file conflict;
/// an unmatched directory gets its own preallocated sibling and a single decision for its subtree.</summary>
internal static class ManagedFilePlanner
{
    internal const string SameHostCapability = "sftp.managed_exchange_same_host";
    internal const string PreviewCapability = "sftp.managed_batch_preview";
    private const int ItemLimit = 10_000;

    internal static bool SameHost(ManagedFileEndpoint source, ManagedFileEndpoint destination) =>
        source.Route is { } from && destination.Route is { } to && from.Host.Name == to.Host.Name;

    internal static SharedHostRoute[] Routes(ManagedFileEndpoint source, ManagedFileEndpoint destination)
    {
        if (!SameHost(source, destination))
            return new[] { source.Route, destination.Route }.OfType<SharedHostRoute>().ToArray();
        var from = source.Route!;
        var to = destination.Route!;
        if (!from.Matches(to.Profiles, to.Proxies))
            throw new IOException("同一主机的连接路由不一致，请重新选择目标。");
        return [from];
    }

    internal static async Task<TerminalFileListing> ListAsync(IManagedFilePlannerApi api,
        ManagedFileEndpoint endpoint, string path, Guid revision, CancellationToken ct)
    {
        if (!endpoint.IsRemote)
        {
            string directory = CheckedLocalDirectory(path);
            var local = WindowsTerminalFiles.List(directory) with { Path = directory };
            if (CheckedLocalDirectory(directory) != directory) throw DirectoryMergePlan.Changed(directory);
            return local;
        }
        var route = endpoint.Route ?? throw new IOException("缺少目标主机路由。");
        var listing = await api.ListRemoteDirectoryAsync(route, path, revision, ct);
        if (!listing.Path.StartsWith('/') || listing.Path.Contains('\\') || listing.Path.Any(char.IsControl) ||
            (listing.Path != "/" && listing.Path[1..].Split('/').Any(part => !WindowsTerminalFiles.IsRemoteName(part))))
            throw new IOException("远端目录路径无效。");
        return listing;
    }

    internal static string JoinRelative(bool remote, string directory, string relative)
    {
        foreach (string part in relative.Split('/', StringSplitOptions.RemoveEmptyEntries))
            directory = WindowsTerminalFiles.Join(remote, directory, part);
        return directory;
    }

    internal static string CheckedLocalDirectory(string path)
    {
        if (!OperatingSystem.IsWindows()) return WindowsTerminalFiles.Absolute(path);
        string canonical = DirectoryMergeLocal.CanonicalDirectory(path);
        if (canonical.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase))
            return @"\\" + canonical[8..];
        return canonical.StartsWith(@"\\?\", StringComparison.Ordinal) ? canonical[4..] : canonical;
    }

    private static string LocalWirePath(string path)
    {
        // Rust canonicalizes Windows paths to their verbatim form before comparing parents.
        if (!OperatingSystem.IsWindows() || path.StartsWith(@"\\?\", StringComparison.Ordinal)) return path;
        return path.StartsWith(@"\\", StringComparison.Ordinal)
            ? @"\\?\UNC\" + path[2..] : @"\\?\" + path;
    }

    internal static async Task<ManagedFileBatchPlan> BuildAsync(IManagedFilePlannerApi api,
        ManagedFileBatchSource source, ManagedFileEndpoint destination, string destinationPath, CancellationToken ct)
    {
        if (source.Entries.Length == 0 || source.Entries.Any(entry => !entry.Transferable))
            throw new IOException("请选择普通文件或目录。符号链接与特殊文件不参与传输。");
        if (!source.Endpoint.IsRemote && !destination.IsRemote)
            throw new IOException("请选择远端传输目标。");
        if (source.Endpoint.IsRemote && destination.IsRemote && !api.Supports("sftp.managed_exchange"))
            throw new IOException("当前服务不支持 SSH 主机间托管复制。");

        bool sameHost = SameHost(source.Endpoint, destination);
        if (sameHost && !api.Supports(SameHostCapability))
            throw new IOException("请更新 daemon 以支持同主机复制。");
        bool bindsVersions = api.Supports(PreviewCapability);
        var routes = Routes(source.Endpoint, destination);
        await api.VerifyRoutesAsync(routes, source.Revision, ct);
        var groups = source.PickedGroups ?? [new(source.Directory, source.Entries)];
        if (source.PickedGroups != null && (source.Endpoint.IsRemote || groups.Length == 0 ||
            groups.Any(group => group.Entries.Length == 0 || group.Entries.Any(entry => !entry.Regular)) ||
            !groups.SelectMany(group => group.Entries).SequenceEqual(source.Entries)))
            throw new IOException("本机文件选择已变化，请重新选择。");
        var to = await ListAsync(api, destination, destinationPath, source.Revision, ct);
        var roots = new Dictionary<string, string>(StringComparer.Ordinal);
        var selections = new List<TerminalFileEntry>();
        var verifiedGroups = new List<ManagedFileSourceGroup>();
        foreach (var group in groups)
        {
            var from = source.PickedGroups == null
                ? await ListAsync(api, source.Endpoint, group.Directory, source.Revision, ct)
                : await ExactList(api, source.Endpoint, group.Directory, source.Revision, ct);
            if (sameHost)
            {
                if (from.Path == to.Path) throw new IOException("源和目标是同一个目录。");
                foreach (var choice in group.Entries.Where(item => item.Directory))
                {
                    string root = WindowsTerminalFiles.Join(true, from.Path, choice.Name);
                    if (to.Path == root || to.Path.StartsWith(root + "/", StringComparison.Ordinal))
                        throw new IOException("不能将目录复制到自身或其子目录。");
                }
            }
            var sourceEntries = from.Entries.ToDictionary(item => item.Name, StringComparer.Ordinal);
            foreach (var chosen in group.Entries)
            {
                if (!roots.TryAdd(chosen.Name, from.Path))
                    throw new IOException($"所选项目重名，请分开选择：{chosen.Name}");
                // Terminal listings carry the directory's stat size. Paged SFTP
                // entries omit it. Only regular-file byte sizes can be compared.
                if (!sourceEntries.TryGetValue(chosen.Name, out var entry) ||
                    chosen.Kind != entry.Kind || (chosen.Regular && chosen.Size != null && chosen.Size != entry.Size) ||
                    (chosen.ModifiedUnix != null && chosen.ModifiedUnix != entry.ModifiedUnix))
                    throw new IOException("源目录内容已变化，请刷新后重新选择。");
                selections.Add(entry);
            }
            verifiedGroups.Add(new(from.Path, group.Entries));
        }

        var compare = destination.IsRemote ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase;
        var steps = new List<ManagedCopyStep>();
        var conflicts = new List<ManagedCopyConflict>();

        async Task Walk(TerminalFileEntry[] entries, string sourceParent, string targetParent,
            TerminalFileEntry[] existing, string relativeParent, int? parentConflict, int depth)
        {
            if (depth >= 64) throw new IOException("目录深度超过 64 层。");
            var reserved = new HashSet<string>(compare);
            foreach (var item in entries)
            {
                if (!reserved.Add(item.Name))
                    throw new IOException($"目标路径冲突：「{item.Name}」与源目录的其他名称指向同一位置。");
            }
            var targetEntries = existing.ToDictionary(item => item.Name, compare);
            reserved.UnionWith(targetEntries.Keys);
            foreach (var item in entries)
            {
                ct.ThrowIfCancellationRequested();
                if (steps.Count >= ItemLimit) throw new IOException($"单个批次最多传输 {ItemLimit:N0} 项。");
                if (OperatingSystem.IsWindows() && item.Name.Contains('\\'))
                    throw new IOException($"文件名无法用于托管传输：{item.Name}");
                if (!item.Transferable)
                    throw new IOException($"目录包含符号链接或特殊文件「{item.Name}」。");
                string relative = relativeParent.Length == 0 ? item.Name : relativeParent + "/" + item.Name;
                string origin = WindowsTerminalFiles.Join(source.Endpoint.IsRemote,
                    depth == 0 ? roots[item.Name] : sourceParent, item.Name);
                targetEntries.TryGetValue(item.Name, out var target);
                if (target != null && !target.Transferable)
                    throw new IOException($"目标已有同名项目「{relative}」，该项目是链接或特殊文件。");
                string targetPath = WindowsTerminalFiles.Join(destination.IsRemote, targetParent, target?.Name ?? item.Name);
                bool reuse = item.Directory && target?.Directory == true;
                int? conflict = parentConflict;
                string? replacement = null;
                ManagedFileVersion? targetVersion = null;
                string? hash = null;
                ManagedFileVersion? sourceVersion = bindsVersions && item.Regular
                    ? Version(source.Endpoint, origin, item) : null;
                if (target != null && !reuse)
                {
                    if (item.Regular && target.Regular && HasVersion(sourceVersion))
                    {
                        var candidate = Version(destination, targetPath, target);
                        if (HasVersion(candidate))
                        {
                            try
                            {
                                hash = await Fingerprint(api, destination, targetPath, source.Revision, ct);
                                targetVersion = candidate;
                                replacement = targetPath;
                            }
                            catch (IOException error) when (error is not DaemonInstanceChangedException) { }
                            catch (HttpRequestException) { }
                        }
                    }
                    conflict = conflicts.Count;
                    string alternate = DirectoryMergePlan.AvailableCopy(item, reserved, destination.IsRemote);
                    reserved.Add(alternate);
                    targetPath = WindowsTerminalFiles.Join(destination.IsRemote, targetParent, alternate);
                    conflicts.Add(new(relative, targetPath, replacement != null));
                }
                steps.Add(new(Guid.NewGuid(), item, relative, origin, targetPath, reuse, conflict, replacement,
                    sourceVersion, targetVersion, hash));
                if (!item.Directory) continue;

                var children = await ExactList(api, source.Endpoint, origin, source.Revision, ct);
                var targetChildren = reuse
                    ? (await ExactList(api, destination, targetPath, source.Revision, ct)).Entries : [];
                await Walk(children.Entries, origin, targetPath, targetChildren, relative, conflict, depth + 1);
            }
        }

        string sourceDirectory = verifiedGroups[0].Directory;
        await Walk(selections.ToArray(), sourceDirectory, to.Path, to.Entries, "", null, 0);
        var preview = new ManagedCopyPreview(bindsVersions, steps.ToArray(), conflicts.ToArray());
        var plan = new ManagedFileBatchPlan(source.Endpoint, sourceDirectory, destination, to.Path, source.Revision,
            source.DaemonInstance, [], [], preview, source.PickedGroups != null ? verifiedGroups.ToArray() : null);
        await api.VerifyRoutesAsync(routes, source.Revision, ct);
        return Resolve(api, plan, new Dictionary<int, ManagedConflictChoice>(), keepPreview: true);
    }

    private static async Task<TerminalFileListing> ExactList(IManagedFilePlannerApi api, ManagedFileEndpoint endpoint,
        string path, Guid revision, CancellationToken ct)
    {
        var listing = await ListAsync(api, endpoint, path, revision, ct);
        if (!string.Equals(listing.Path, path, endpoint.IsRemote ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase))
            throw new IOException($"目录位置已变化：{path}");
        return listing;
    }

    private static bool HasVersion(ManagedFileVersion? version) =>
        version is { Size: not null, ModifiedUnix: not null };

    private static ManagedFileVersion Version(ManagedFileEndpoint endpoint, string path, TerminalFileEntry entry)
    {
        if (endpoint.IsRemote) return new(entry.Size, entry.ModifiedUnix);
        var version = DirectoryMergeLocal.Version(LocalWirePath(path));
        return new(version.Size, version.ModifiedUnix);
    }

    private static async Task<string> Fingerprint(IManagedFilePlannerApi api, ManagedFileEndpoint endpoint, string path,
        Guid revision, CancellationToken ct)
    {
        string digest;
        if (endpoint.Route is { } route) digest = await api.FingerprintAsync(route, path, revision, ct);
        else digest = await Task.Run(() => DirectoryMergeLocal.Fingerprint(LocalWirePath(path)), ct);
        if (digest.Length != 64 || !digest.All(Uri.IsHexDigit))
            throw new IOException("目标文件缺少有效的 SHA-256 摘要。");
        return digest;
    }

    private static IEnumerable<(ManagedCopyStep Step, bool Replace)> Selected(ManagedCopyPreview preview,
        IReadOnlyDictionary<int, ManagedConflictChoice> choices)
    {
        foreach (var step in preview.Steps)
        {
            if (step.Conflict is not int index) yield return (step, false);
            else if (choices.TryGetValue(index, out var choice))
            {
                if (choice == ManagedConflictChoice.KeepBoth) yield return (step, false);
                if (choice == ManagedConflictChoice.Replace)
                {
                    if (step.ReplacementPath == null || step.TargetHash == null ||
                        !HasVersion(step.SourceVersion) || !HasVersion(step.TargetVersion))
                        throw new IOException("当前服务无法绑定文件版本和内容摘要，不能覆盖。");
                    yield return (step, true);
                }
            }
        }
    }

    internal static async Task<ManagedFileBatchPlan> ConfirmAsync(IManagedFilePlannerApi api, ManagedFileBatchPlan plan,
        IReadOnlyDictionary<int, ManagedConflictChoice> choices, CancellationToken ct)
    {
        var preview = plan.Preview ?? throw new IOException("缺少目录预览。");
        if ((preview.BindsVersions && !api.Supports(PreviewCapability)) ||
            (plan.IsSameHost && !api.Supports(SameHostCapability)))
            throw new IOException("服务能力已变化，请重新预览。");
        var resolved = Resolve(api, plan, choices, keepPreview: false);
        if (resolved.ItemCount == 0) return resolved;
        await api.VerifyRoutesAsync(plan.Routes, plan.Revision, ct);
        var sources = new Dictionary<string, TerminalFileListing>(StringComparer.Ordinal);
        var targets = new Dictionary<string, TerminalFileListing>(StringComparer.Ordinal);
        var pendingDirs = new HashSet<string>(StringComparer.Ordinal);

        async Task<TerminalFileEntry?> Find(ManagedFileEndpoint endpoint, string path,
            Dictionary<string, TerminalFileListing> cache)
        {
            string parent = WindowsTerminalFiles.Parent(endpoint.IsRemote, path);
            if (!cache.TryGetValue(parent, out var listing))
            {
                listing = await ExactList(api, endpoint, parent, plan.Revision, ct);
                cache.Add(parent, listing);
            }
            var comparison = endpoint.IsRemote ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase;
            string name = endpoint.IsRemote ? path[(path.LastIndexOf('/') + 1)..] : Path.GetFileName(path);
            return listing.Entries.SingleOrDefault(item => string.Equals(item.Name, name, comparison));
        }

        foreach (var (step, replace) in Selected(preview, choices))
        {
            ct.ThrowIfCancellationRequested();
            var current = await Find(plan.Source, step.SourcePath, sources);
            if (current == null || current.Kind != step.Entry.Kind || current.Size != step.Entry.Size ||
                current.ModifiedUnix != step.Entry.ModifiedUnix ||
                (step.SourceVersion != null && step.SourceVersion != Version(plan.Source, step.SourcePath, current)))
                throw new IOException($"源项目已变化，请刷新后重新预览：{step.SourcePath}");
            string path = replace ? step.ReplacementPath! : step.TargetPath;
            string parent = WindowsTerminalFiles.Parent(plan.Destination.IsRemote, path);
            var target = pendingDirs.Contains(parent) ? null : await Find(plan.Destination, path, targets);
            bool unchanged = replace
                ? target?.Regular == true && Version(plan.Destination, path, target) == step.TargetVersion &&
                    await Fingerprint(api, plan.Destination, path, plan.Revision, ct) == step.TargetHash
                : step.ReusedDirectory ? target?.Directory == true : target == null;
            if (!unchanged) throw new IOException($"目标已变化，请刷新后重新预览：{path}");
            if (step.Entry.Directory && !step.ReusedDirectory) pendingDirs.Add(path);
        }
        await api.VerifyRoutesAsync(plan.Routes, plan.Revision, ct);
        ct.ThrowIfCancellationRequested();
        return resolved;
    }

    private static ManagedFileBatchPlan Resolve(IManagedFilePlannerApi api, ManagedFileBatchPlan plan,
        IReadOnlyDictionary<int, ManagedConflictChoice> choices, bool keepPreview)
    {
        var preview = plan.Preview!;
        var directories = new List<string>();
        var files = new List<ManagedFileUnit>();
        var routes = preview.BindsVersions || plan.IsSameHost
            ? plan.Routes.Select(route => route.Expectation).ToArray() : null;
        foreach (var (step, replace) in Selected(preview, choices))
        {
            if (step.Entry.Directory)
            {
                if (!step.ReusedDirectory) directories.Add(step.TargetPath);
                continue;
            }
            string from = step.SourcePath;
            string to = replace ? step.ReplacementPath! : step.TargetPath;
            var condition = preview.BindsVersions
                ? new ManagedDirectoryCopy(step.SourceVersion!, replace ? step.TargetHash : null,
                    replace ? step.TargetVersion : null) : null;
            Guid id = step.Id;
            ManagedTransferRequest request;
            if (plan.IsExchange)
                request = new(plan.Source.Route!.Host.Name, "exchange", from, null, id, replace,
                    DestinationHost: plan.Destination.Route!.Host.Name, DestinationPath: to,
                    ExpectedRoutes: routes, DirectoryCopy: condition);
            else
            {
                bool upload = plan.Destination.IsRemote;
                string local = upload ? from : to;
                request = new((upload ? plan.Destination : plan.Source).Route!.Host.Name,
                    upload ? "upload" : "download", upload ? to : from,
                    preview.BindsVersions ? LocalWirePath(local) : local, id, replace,
                    ExpectedRoutes: routes, DirectoryCopy: condition);
            }
            files.Add(new(request, step.RelativePath, step.Entry.Size));
        }
        if (plan.Destination.IsRemote && directories.Count > 0 && !api.Supports("sftp.mkdir_exclusive"))
            throw new IOException("当前服务不支持并行创建目录。");
        return new(plan.Source, plan.SourceDirectory, plan.Destination, plan.DestinationDirectory,
            plan.Revision, plan.DaemonInstance, directories.ToArray(), files.ToArray(), keepPreview ? preview : null,
            plan.PickedGroups);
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
