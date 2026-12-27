using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>F25/F29 model tests: managed batch planning (recursive trees, conflicts, exchange),
/// request shape, concurrency cap, per-file/batch pause and resume, cancel-unstarted, 429
/// backoff, lost-reply/unknown reconciliation and the exit-state snapshot rules.</summary>
internal static class ManagedFileBatchTests
{
    private static void Check(bool condition, string name)
    {
        if (!condition) throw new InvalidDataException(name);
    }

    private static void Equal<T>(string name, T expected, T actual)
    {
        if (!Equals(expected, actual))
            throw new InvalidDataException($"{name} expected=[{expected}] actual=[{actual}]");
    }

    private static SharedHostRoute Route(string name, string address = "10.0.0.10")
    {
        var hosts = new[]
        {
            new HostEntry(name, address, "tester", 22, Tags: ["live"], KeyPath: @"C:\keys\id"),
            new HostEntry(name + "-jump", "10.0.0.99", "jump", 22)
        };
        return SharedHostRoute.Create(name, hosts, []) ??
            throw new InvalidDataException("route fixture failed");
    }

    private static TerminalFileEntry File(string name, ulong? size = 10) => new(name, "regular", size, 1700000000);

    private static TerminalFileEntry Dir(string name) => new(name, "directory", null, 1700000000);

    private static string NewTempDir()
    {
        string path = Path.Combine(Path.GetTempPath(), "a2s-mfb-" + Guid.NewGuid().ToString("N")[..10]);
        Directory.CreateDirectory(path);
        return path;
    }

    private sealed class FakePlannerApi : IManagedFilePlannerApi
    {
        internal readonly Dictionary<string, TerminalFileListing> Remote = new(StringComparer.Ordinal);
        internal bool MkdirCapable = true;
        internal int VerifyCalls;
        internal readonly List<string> Listed = [];

        internal void Seed(string host, string path, params TerminalFileEntry[] entries) =>
            Remote[$"{host}|{path}"] = new TerminalFileListing(path, entries);

        public bool Supports(string capability) =>
            capability is not (ManagedFilePlanner.PreviewCapability or ManagedFilePlanner.SameHostCapability) &&
            (capability != "sftp.mkdir_exclusive" || MkdirCapable);

        public Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid revision, CancellationToken ct)
        {
            VerifyCalls++;
            return Task.CompletedTask;
        }

        public Task<TerminalFileListing> ListRemoteDirectoryAsync(string host, string path, Guid revision,
            CancellationToken ct)
        {
            Listed.Add($"{host}|{path}");
            return Remote.TryGetValue($"{host}|{path}", out var listing)
                ? Task.FromResult(listing)
                : Task.FromException<TerminalFileListing>(new IOException($"no remote fixture {host}|{path}"));
        }
    }

    private static async Task PlannerUploadsRecursiveTrees()
    {
        string root = NewTempDir();
        try
        {
            Directory.CreateDirectory(Path.Combine(root, "树", "sub", "deep"));
            Directory.CreateDirectory(Path.Combine(root, "树", "empty"));
            await System.IO.File.WriteAllBytesAsync(Path.Combine(root, "alpha.txt"), [1, 2, 3, 4, 5]);
            await System.IO.File.WriteAllBytesAsync(Path.Combine(root, "空 格.txt"), [9]);
            await System.IO.File.WriteAllBytesAsync(Path.Combine(root, "zero.bin"), []);
            await System.IO.File.WriteAllBytesAsync(Path.Combine(root, "树", "a.txt"), [1]);
            await System.IO.File.WriteAllBytesAsync(Path.Combine(root, "树", "sub", "同名.txt"), [2]);
            await System.IO.File.WriteAllBytesAsync(Path.Combine(root, "树", "sub", "deep", "同名.txt"), [3]);
            var selected = WindowsTerminalFiles.List(root).Entries
                .Where(entry => entry.Name is "alpha.txt" or "树" or "空 格.txt" or "zero.bin").ToArray();
            Equal("selected fixture entries", 4, selected.Length);

            var api = new FakePlannerApi();
            api.Seed("host-a", "/remote", File("alpha.txt", 5), Dir("existing"));
            var route = Route("host-a");
            var revision = Guid.NewGuid();
            var source = new ManagedFileBatchSource(ManagedFileEndpoint.Local, root, selected, revision,
                "http://127.0.0.1:1/#pid=1");
            var plan = await ManagedFilePlanner.BuildAsync(api, source, ManagedFileEndpoint.Remote(route), "/remote",
                CancellationToken.None);

            Equal("upload plan action", false, plan.IsExchange);
            Equal("plan keeps frozen revision", revision, plan.Revision);
            Equal("plan keeps resolved source directory", ManagedFilePlanner.CheckedLocalDirectory(root), plan.SourceDirectory);
            Equal("plan keeps destination directory", "/remote", plan.DestinationDirectory);
            Check(api.VerifyCalls >= 2, "routes are verified before and after planning");
            Check(plan.Preview!.Conflicts.Single().RelativePath == "alpha.txt" && plan.Files.Length == 5,
                "existing regular file is shown and skipped by default");
            plan = await ManagedFilePlanner.ConfirmAsync(api, plan,
                new Dictionary<int, ManagedConflictChoice> { [0] = ManagedConflictChoice.KeepBoth }, CancellationToken.None);
            var dirs = plan.Directories;
            Check(dirs.Length == 4 && dirs.ToHashSet().SetEquals(
                ["/remote/树", "/remote/树/sub", "/remote/树/empty", "/remote/树/sub/deep"]),
                "recursive tree includes nested and empty directories: " + string.Join(",", dirs));
            int rootIndex = Array.IndexOf(dirs, "/remote/树");
            Check(rootIndex >= 0 &&
                rootIndex < Array.IndexOf(dirs, "/remote/树/sub") &&
                rootIndex < Array.IndexOf(dirs, "/remote/树/empty") &&
                Array.IndexOf(dirs, "/remote/树/sub") < Array.IndexOf(dirs, "/remote/树/sub/deep"),
                "directories are ordered parents before children: " + string.Join(",", dirs));
            var files = plan.Files;
            Equal("recursive file count", 6, files.Length);
            Equal("all transfer ids unique", files.Length, files.Select(file => file.Id).Distinct().Count());
            Check(files.All(file => file.Id != Guid.Empty && file.Id != plan.Id), "each file owns a fresh transfer id");
            Check(files.All(file => file.Request.Operation == "upload" && file.Request.Host == "host-a"),
                "files are uploads bound to the frozen host");
            var alpha = files.Single(file => file.RelativePath == "alpha.txt");
            Check(!alpha.Request.Replace, "keep both never overwrites");
            Equal("alpha remote path", "/remote/alpha (1).txt", alpha.Request.Path);
            Equal("alpha local path", Path.Combine(plan.SourceDirectory, "alpha.txt"), alpha.Request.LocalPath);
            Check(!files.Single(file => file.RelativePath == "空 格.txt").Request.Replace,
                "non-existing Chinese/space file is not a replacement");
            Equal("zero byte known size", 0UL, files.Single(file => file.RelativePath == "zero.bin").Size ?? 1);
            var nestedSame = files.Where(file => file.RelativePath.EndsWith("同名.txt", StringComparison.Ordinal))
                .ToDictionary(file => file.RelativePath, file => file);
            Equal("nested entries with the same name are distinct rows", 2, nestedSame.Count);
            Equal("nested same name distinct ids", 2, nestedSame.Values.Select(file => file.Id).Distinct().Count());
            Equal("nested file remote path", "/remote/树/sub/deep/同名.txt",
                nestedSame["树/sub/deep/同名.txt"].Request.Path);
            Equal("nested file local path", Path.Combine(plan.SourceDirectory, "树", "sub", "deep", "同名.txt"),
                nestedSame["树/sub/deep/同名.txt"].Request.LocalPath);
            Equal("plan item count", 10, plan.ItemCount);
            Equal("preassigned upload request JSON has no destination fields", false,
                JsonSerializer.Serialize(alpha.Request, DaemonClient.ReviewJson).Contains("destination_host", StringComparison.Ordinal));
        }
        finally { Directory.Delete(root, true); }
    }

    private static async Task PlannerConflictsAndSymlinks()
    {
        string root = NewTempDir();
        try
        {
            Directory.CreateDirectory(Path.Combine(root, "tree"));
            await System.IO.File.WriteAllBytesAsync(Path.Combine(root, "file.txt"), [1]);
            await System.IO.File.WriteAllBytesAsync(Path.Combine(root, "tree", "child.txt"), [2]);
            var entries = WindowsTerminalFiles.List(root).Entries.ToArray();
            var route = Route("host-a");
            var revision = Guid.NewGuid();
            var source = new ManagedFileBatchSource(ManagedFileEndpoint.Local, root, entries, revision, "daemon#1");

            var api = new FakePlannerApi();
            api.Seed("host-a", "/dest", Dir("tree"), File("file.txt"));
            api.Seed("host-a", "/dest/tree");
            var merged = await ManagedFilePlanner.BuildAsync(api, source, ManagedFileEndpoint.Remote(route),
                "/dest", CancellationToken.None);
            Check(merged.Directories.Length == 0 && merged.Files.Single().Request.Path == "/dest/tree/child.txt",
                "existing directory is reused and its source children are still planned");

            api.Seed("host-a", "/dest", new TerminalFileEntry("file.txt", "symlink", null, 0), Dir("tree"));
            var error = await Throws<IOException>(() => ManagedFilePlanner.BuildAsync(api, source,
                ManagedFileEndpoint.Remote(route), "/dest", CancellationToken.None));
            Check(error.Message.Contains("目标已有同名项目") && error.Message.Contains("file.txt"),
                "non-regular target conflicts: " + error.Message);
            // A selected symlink / special entry is refused before any listing request.
            var badSelected = new ManagedFileBatchSource(ManagedFileEndpoint.Local, root,
                [new TerminalFileEntry("link", "symlink", 1, 0)], revision, "daemon#1");
            error = await Throws<IOException>(() => ManagedFilePlanner.BuildAsync(api, badSelected,
                ManagedFileEndpoint.Remote(route), "/dest", CancellationToken.None));
            Check(error.Message.Contains("符号链接与特殊文件"), "selected symlink refused: " + error.Message);

            // A directory containing a symlink/other child is refused with the child name.
            api = new FakePlannerApi();
            api.Seed("host-b", "/dest2");
            api.Seed("host-a", "/src", Dir("tree"));
            api.Seed("host-a", "/src/tree", new TerminalFileEntry("bad-link", "symlink", null, 0));
            var remoteSource = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(Route("host-a")), "/src",
                [Dir("tree")], revision, "daemon#1");
            error = await Throws<IOException>(() => ManagedFilePlanner.BuildAsync(api, remoteSource,
                ManagedFileEndpoint.Remote(Route("host-b", "10.0.0.20")), "/dest2", CancellationToken.None));
            Check(error.Message.Contains("bad-link"), "nested symlink named: " + error.Message);

            // A destination directory requires the exclusive-mkdir capability; a file does not.
            api = new FakePlannerApi { MkdirCapable = false };
            api.Seed("host-a", "/dest3", File("file.txt"));
            error = await Throws<IOException>(() => ManagedFilePlanner.BuildAsync(api, source,
                ManagedFileEndpoint.Remote(route), "/dest3", CancellationToken.None));
            Check(error.Message.Contains("并行创建目录"), "missing mkdir capability refuses directories: " + error.Message);
            var fileOnly = new ManagedFileBatchSource(ManagedFileEndpoint.Local, root,
                [entries.Single(item => item.Name == "file.txt")], revision, "daemon#1");
            var filePlan = await ManagedFilePlanner.BuildAsync(api, fileOnly, ManagedFileEndpoint.Remote(route),
                "/dest3", CancellationToken.None);
            var approved = await ManagedFilePlanner.ConfirmAsync(api, filePlan,
                new Dictionary<int, ManagedConflictChoice> { [0] = ManagedConflictChoice.KeepBoth }, CancellationToken.None);
            Check(!approved.Files.Single().Request.Replace && approved.Directories.Length == 0,
                "single file upload works without mkdir capability");
        }
        finally { Directory.Delete(root, true); }
    }

    private static async Task DestinationCollisionsAndChoices()
    {
        var target = NewTempDir();
        try
        {
            var api = new FakePlannerApi();
            var source = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(Route("host-a")), "/src",
                [File("Sample.txt"), File("sample.txt")], Guid.NewGuid(), "daemon#1");
            api.Seed("host-a", "/src", source.Entries);
            async Task Reject(ManagedFileBatchSource selection)
            {
                var error = await Throws<IOException>(() => ManagedFilePlanner.BuildAsync(api, selection,
                    ManagedFileEndpoint.Local, target, CancellationToken.None));
                Check(error.Message.Contains("目标路径冲突"), "case collision refused before dispatch");
            }
            await Reject(source);
            System.IO.File.WriteAllText(Path.Combine(target, "SAMPLE.txt"), "original");
            await Reject(source);
            api.Seed("host-b", "/dest");
            var remote = await ManagedFilePlanner.BuildAsync(api, source, ManagedFileEndpoint.Remote(Route("host-b")),
                "/dest", CancellationToken.None);
            Equal("remote names stay case sensitive", 2, remote.Files.Length);
            api.Seed("host-a", "/src", Dir("tree"));
            api.Seed("host-a", "/src/tree", File("log"), Dir("LOG"));
            await Reject(source with { Entries = [Dir("tree")] });
            api.Seed("host-a", "/src/tree", Dir("LOG"), Dir("log"));
            await Reject(source with { Entries = [Dir("tree")] });
            var files = Enumerable.Range(0, 42).Select(index => File($"f{index}")).ToArray();
            api.Seed("host-a", "/src", files);
            foreach (var file in files.Take(41)) System.IO.File.WriteAllText(Path.Combine(target, file.Name), "old");
            var plan = await ManagedFilePlanner.BuildAsync(api, source with { Entries = files },
                ManagedFileEndpoint.Local, target, CancellationToken.None);
            Equal("all conflicts reachable", 41, plan.Preview!.Conflicts.Length);
            var filtered = await ManagedFilePlanner.ConfirmAsync(api, plan,
                new Dictionary<int, ManagedConflictChoice> { [40] = ManagedConflictChoice.KeepBoth }, CancellationToken.None);
            Check(filtered.Files.Select(file => file.RelativePath).SequenceEqual(["f40", "f41"]) &&
                filtered.Files.All(file => !file.Request.Replace), "choices preserve order and non-conflicting units");
            var host = new FakeBatchHost();
            var run = new ManagedFileBatchRun(filtered, 2);
            run.Start(host);
            await run.Execution;
            Check(host.Started.Select(r => r.TransferId).SequenceEqual(filtered.Files.Select(f => f.Id)),
                "no skipped file is submitted");
            var only = await ManagedFilePlanner.BuildAsync(api, source with { Entries = [files[0]] },
                ManagedFileEndpoint.Local, target, CancellationToken.None);
            var empty = await ManagedFilePlanner.ConfirmAsync(api, only,
                new Dictionary<int, ManagedConflictChoice>(), CancellationToken.None);
            Check(empty.ItemCount == 0, "all skipped produces no empty run");
        }
        finally { Directory.Delete(target, true); }
    }

    private static async Task PlannerDownloadsAndExchange()
    {
        string localDest = NewTempDir();
        try
        {
            Directory.CreateDirectory(Path.Combine(localDest, "sub"));
            await System.IO.File.WriteAllBytesAsync(Path.Combine(localDest, "报告 1.TXT"), [1]);
            var api = new FakePlannerApi();
            api.Seed("host-a", "/src", File("报告 1.txt", 4), Dir("sub"));
            // Local destination listings are read from disk: "报告 1.TXT" differs only by case.
            var revision = Guid.NewGuid();
            var downloadSource = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(Route("host-a")), "/src",
                [File("报告 1.txt", 4), Dir("sub")], revision, "daemon#1");
            api.Seed("host-a", "/src/sub");
            var download = await ManagedFilePlanner.BuildAsync(api, downloadSource, ManagedFileEndpoint.Local,
                localDest, CancellationToken.None);
            Check(download.Preview!.Steps.Any(step => step.ReusedDirectory), "existing local directory is reused");
            var confirmed = await ManagedFilePlanner.ConfirmAsync(api, download,
                new Dictionary<int, ManagedConflictChoice> { [0] = ManagedConflictChoice.KeepBoth }, CancellationToken.None);
            var row = confirmed.Files.Single();
            Check(!row.Request.Replace, "local target with different case is detected and preserved");
            Equal("download operation", "download", row.Request.Operation);
            Equal("download source", "/src/报告 1.txt", row.Request.Path);
            Equal("download destination", Path.Combine(download.DestinationDirectory, "报告 1 (1).txt"), row.Request.LocalPath);
            Equal("download host", "host-a", row.Request.Host);

            // Exchange: remote host-a → remote host-b, directories first, source tree listed.
            string tempSub = Path.Combine(localDest, "sub");
            Directory.Delete(tempSub, true);
            api = new FakePlannerApi();
            api.Seed("host-a", "/src", File("plain.txt", 7), Dir("tree"));
            api.Seed("host-a", "/src/tree", File("同名.txt", 5), Dir("inner"));
            api.Seed("host-a", "/src/tree/inner", File("同名.txt", 6));
            api.Seed("host-b", "/dst");
            var exchangeSource = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(Route("host-a")), "/src",
                [File("plain.txt", 7), Dir("tree")], revision, "daemon#1");
            var exchange = await ManagedFilePlanner.BuildAsync(api, exchangeSource,
                ManagedFileEndpoint.Remote(Route("host-b", "10.0.0.20")), "/dst", CancellationToken.None);
            Check(exchange.IsExchange, "two remote endpoints form an exchange plan");
            Equal("exchange title", "跨主机复制", exchange.Title);
            Check(exchange.Directories.SequenceEqual(["/dst/tree", "/dst/tree/inner"]),
                "exchange directories parents first: " + string.Join(",", exchange.Directories));
            Equal("exchange files", 3, exchange.Files.Length);
            var exchanged = exchange.Files.Single(file => file.RelativePath == "tree/inner/同名.txt");
            Equal("exchange operation", "exchange", exchanged.Request.Operation);
            Equal("exchange source host", "host-a", exchanged.Request.Host);
            Equal("exchange source path", "/src/tree/inner/同名.txt", exchanged.Request.Path);
            Equal("exchange destination host", "host-b", exchanged.Request.DestinationHost);
            Equal("exchange destination path", "/dst/tree/inner/同名.txt", exchanged.Request.DestinationPath);
            Equal("exchange has no local path", null, exchanged.Request.LocalPath);
            using (var doc = JsonDocument.Parse(JsonSerializer.Serialize(exchanged.Request, DaemonClient.ReviewJson)))
            {
                var root = doc.RootElement;
                Equal("exchange wire operation", "exchange", root.GetProperty("operation").GetString());
                Equal("exchange wire destination host", "host-b", root.GetProperty("destination_host").GetString());
                Equal("exchange wire destination path", "/dst/tree/inner/同名.txt",
                    root.GetProperty("destination_path").GetString());
                Check(!root.TryGetProperty("local_path", out _), "exchange never sends local_path");
                Check(root.GetProperty("transfer_id").GetGuid() == exchanged.Id, "exchange keeps its transfer id");
            }

            // Same host as destination refuses.
            api = new FakePlannerApi();
            api.Seed("host-a", "/src", File("plain.txt", 7));
            api.Seed("host-a", "/dst");
            var sameHost = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(Route("host-a")), "/src",
                [File("plain.txt", 7)], revision, "daemon#1");
            var error = await Throws<IOException>(() => ManagedFilePlanner.BuildAsync(api, sameHost,
                ManagedFileEndpoint.Remote(Route("host-a")), "/dst", CancellationToken.None));
            Check(error.Message.Contains("更新 daemon"), "legacy same-host exchange refuses: " + error.Message);
        }
        finally { Directory.Delete(localDest, true); }
    }

    private static void ManagedTransferWireShape()
    {
        var id = Guid.NewGuid();
        string upload = JsonSerializer.Serialize(
            new ManagedTransferRequest("host-a", "upload", "/r/a.bin", @"C:\l\a.bin", id, true),
            DaemonClient.ReviewJson);
        using (var doc = JsonDocument.Parse(upload))
        {
            var root = doc.RootElement;
            Equal("upload wire host", "host-a", root.GetProperty("host").GetString());
            Equal("upload wire local_path", @"C:\l\a.bin", root.GetProperty("local_path").GetString());
            Check(root.GetProperty("replace").GetBoolean(), "upload wire replace flag");
            Check(root.GetProperty("transfer_id").GetGuid() == id, "upload wire transfer id");
            Check(!root.TryGetProperty("destination_path", out _), "upload wire omits destination_path");
        }
        string raw = "{\"transfer_id\":\"" + id.ToString() + "\",\"host\":\"host-a\",\"source\":\"native\"," +
            "\"phase\":\"uploading\",\"operation\":{\"operation\":\"exchange\",\"path\":\"/src/a.bin\"," +
            "\"destination_host\":\"host-b\",\"destination_path\":\"/dst/a.bin\"},\"terminal_id\":null," +
            "\"attempt\":1,\"status\":\"running\",\"pause_requested\":false,\"bytes\":10,\"total\":100," +
            "\"resumed_from\":2,\"bytes_per_second\":5.0,\"eta_secs\":1.0,\"sha256\":null,\"result\":null,\"error\":null}";
        var transfer = JsonSerializer.Deserialize<ManagedTransfer>(raw, DaemonClient.ReviewJson) ??
            throw new InvalidDataException("transfer fixture failed to decode");
        Equal("decoded exchange host", "host-a", transfer.Host);
        Equal("decoded exchange operation", "exchange", transfer.Operation.Operation);
        Equal("decoded exchange destination host", "host-b", transfer.Operation.DestinationHost);
        Equal("decoded exchange destination path", "/dst/a.bin", transfer.Operation.DestinationPath);
        Equal("decoded exchange phase", "uploading", transfer.Phase);
        Equal("decoded phase title", "目标端上传", transfer.PhaseTitle);
        Check(transfer.Summary.Contains("跨主机复制", StringComparison.Ordinal), "exchange summary names cross-host copy");
        Check(transfer.Detail.Contains("/src/a.bin → host-b · /dst/a.bin", StringComparison.Ordinal),
            "exchange detail shows both sides: " + transfer.Detail);
        Check(transfer.Detail.Contains("目标端上传", StringComparison.Ordinal), "exchange detail shows the phase");
        Check(transfer.Detail.Contains("续传偏移 2", StringComparison.Ordinal), "exchange detail shows resume offset");
    }

    private static ManagedFileBatchPlan Plan(int fileCount, int directories = 0, bool exchange = false)
    {
        var route = Route("host-a");
        var sourceEndpoint = exchange ? ManagedFileEndpoint.Remote(route) : ManagedFileEndpoint.Local;
        var destination = exchange ? ManagedFileEndpoint.Remote(Route("host-b", "10.0.0.20"))
            : ManagedFileEndpoint.Remote(route);
        var units = Enumerable.Range(0, fileCount).Select(index =>
        {
            string name = $"f{index}.bin";
            var request = exchange
                ? new ManagedTransferRequest("host-a", "exchange", $"/src/{name}", null, Guid.NewGuid(), false,
                    DestinationHost: "host-b", DestinationPath: $"/dst/{name}")
                : new ManagedTransferRequest("host-a", "upload", $"/dst/{name}", Path.Combine(@"C:\local", name),
                    Guid.NewGuid(), false);
            return new ManagedFileUnit(request, name, 10);
        }).ToArray();
        string[] dirs = Enumerable.Range(0, directories).Select(index => $"/dst/d{index}").ToArray();
        return new ManagedFileBatchPlan(sourceEndpoint, exchange ? "/src" : @"C:\local", destination,
            "/dst", Guid.NewGuid(), "http://127.0.0.1:9999/#pid=42", dirs, units);
    }

    private sealed class FakeBatchHost : IManagedFileBatchHost
    {
        internal bool AvailableFlag = true;
        internal bool RevisionFlag = true;
        internal Func<ManagedTransferRequest, Task<ManagedTransfer>>? OnStart;
        internal Func<Guid, Task<ManagedTransfer>>? OnResume;
        internal Func<Guid, Task<ManagedTransfer>>? OnPause;
        internal Func<Guid, Task<ManagedTransfer>>? OnGet;
        internal Func<string, Task>? OnMkdir;
        internal Func<Task>? OnVerify;
        internal readonly object Gate = new();
        internal readonly List<ManagedTransferRequest> Started = [];
        internal readonly List<Guid> Resumed = [];
        internal readonly List<Guid> Paused = [];
        internal readonly List<string> Directories = [];
        internal readonly List<string> Order = [];
        internal int VerifyCalls;
        internal int Refreshed;
        internal int Changed;

        public bool Available => AvailableFlag;
        public bool IsRevisionCurrent(Guid revision) => RevisionFlag;

        public async Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid revision, CancellationToken ct)
        {
            Interlocked.Increment(ref VerifyCalls);
            if (OnVerify != null) await OnVerify();
        }

        public async Task<ManagedTransfer> StartTransferAsync(ManagedTransferRequest request, Guid revision,
            CancellationToken ct)
        {
            lock (Gate)
            {
                Started.Add(request);
                Order.Add($"start:{request.TransferId:D}");
            }
            return OnStart != null ? await OnStart(request) : Snapshot(request.TransferId, "running");
        }

        public async Task<ManagedTransfer> ResumeTransferAsync(Guid id, Guid revision, CancellationToken ct)
        {
            lock (Gate)
            {
                Resumed.Add(id);
                Order.Add($"resume:{id:D}");
            }
            return OnResume != null ? await OnResume(id) : Snapshot(id, "running");
        }

        public async Task<ManagedTransfer> PauseTransferAsync(Guid id, Guid revision, CancellationToken ct)
        {
            lock (Gate) Paused.Add(id);
            return OnPause != null ? await OnPause(id) : Snapshot(id, "paused");
        }

        public Task<ManagedTransfer> GetTransferAsync(Guid id, Guid revision, CancellationToken ct) =>
            OnGet != null ? OnGet(id) : Task.FromResult(Snapshot(id, "succeeded"));

        public Task CreateDirectoryAsync(ManagedFileEndpoint endpoint, string path, Guid revision, CancellationToken ct)
        {
            lock (Gate)
            {
                Directories.Add(path);
                Order.Add($"dir:{path}");
            }
            return OnMkdir != null ? OnMkdir(path) : Task.CompletedTask;
        }

        public void RefreshBatchDestination(ManagedFileBatchPlan plan) => Interlocked.Increment(ref Refreshed);
        public void OnBatchChanged() => Interlocked.Increment(ref Changed);
    }

    private static ManagedTransfer Snapshot(Guid id, string status, ulong bytes = 10, ulong? total = null,
        ulong resumedFrom = 0, string? error = null, string? phase = null) => new()
    {
        TransferId = id, Host = "host-a", Status = status, Bytes = bytes, Total = total ?? bytes,
        ResumedFrom = resumedFrom, Error = error, Phase = phase
    };

    private static async Task WaitUntil(Func<bool> condition, int timeoutMs = 5000, string? label = null)
    {
        var deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (!condition())
        {
            if (DateTime.UtcNow > deadline) throw new TimeoutException(label ?? "condition not reached");
            await Task.Delay(10);
        }
    }

    private static async Task<T> Throws<T>(Func<Task> action) where T : Exception
    {
        try { await action(); }
        catch (T error) { return error; }
        throw new InvalidDataException($"expected {typeof(T).Name}");
    }

    private static async Task ConcurrencyCap(int concurrency, int files, int expectedMax)
    {
        var plan = Plan(files);
        int active = 0, max = 0, starts = 0;
        var gate = new object();
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var host = new FakeBatchHost
        {
            OnStart = async request =>
            {
                int now;
                lock (gate)
                {
                    active++;
                    starts++;
                    now = active;
                    if (now > max) max = now;
                }
                await release.Task;
                lock (gate) active--;
                return Snapshot(request.TransferId, "running");
            },
            OnGet = id => Task.FromResult(Snapshot(id, "succeeded"))
        };
        var run = new ManagedFileBatchRun(plan, concurrency);
        run.Start(host);
        await WaitUntil(() => host.Started.Count >= Math.Min(concurrency, files), 5000, $"starts for c={concurrency}");
        await Task.Delay(120);
        lock (gate)
        {
            Equal($"concurrency {concurrency} max overlap", expectedMax, max);
            Check(starts <= concurrency, $"concurrency {concurrency} never exceeds chosen ({starts})");
        }
        release.SetResult();
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(10));
        Equal($"concurrency {concurrency} dispatched every file once", files, host.Started.Count);
        Equal($"concurrency {concurrency} ids unique", files, host.Started.Select(request => request.TransferId).Distinct().Count());
        Check(run.Rows.All(row => row.State == ManagedFileState.Succeeded), "all rows succeeded");
        Equal("concurrency run finished", false, run.Running);
        Equal("completed count", files, run.Completed);
        Equal("refresh after finish", 1, host.Refreshed);
        Check(host.Changed > 0, "UI was notified");
    }

    private static async Task PauseResumeAndCancel()
    {
        // Per-file pause while its start is in flight, then resume with the same id via /resume.
        var plan = Plan(2);
        var status = new Dictionary<Guid, string>();
        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        bool first = true;
        var host = new FakeBatchHost
        {
            OnStart = async request =>
            {
                bool wait;
                lock (status)
                {
                    wait = first;
                    first = false;
                    status[request.TransferId] = wait ? "running" : "succeeded";
                }
                if (wait) await gate.Task;
                return Snapshot(request.TransferId, "running");
            },
            OnGet = id =>
            {
                lock (status) return Task.FromResult(Snapshot(id, status.TryGetValue(id, out var value) ? value : "running"));
            },
            OnPause = id =>
            {
                lock (status)
                {
                    status[id] = "paused";
                    return Task.FromResult(Snapshot(id, "paused", 4, 10, 4));
                }
            },
            OnResume = id =>
            {
                lock (status)
                {
                    status[id] = "succeeded";
                    return Task.FromResult(Snapshot(id, "running"));
                }
            }
        };
        var run = new ManagedFileBatchRun(plan, 1);
        run.Start(host);
        await WaitUntil(() => host.Started.Count == 1, 5000, "first start");
        var firstRow = run.Rows[0];
        run.PauseFile(firstRow.Id);
        gate.SetResult();
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(10));
        // The second file was never dispatched while the first was being paused? With 1 worker,
        // the first worker observes to paused, then the loop picks the second row and finishes it.
        Equal("first row paused", ManagedFileState.Paused, firstRow.State);
        Equal("second row succeeded", ManagedFileState.Succeeded, run.Rows[1].State);
        Check(host.Paused.Contains(firstRow.Id), "daemon received a pause for the paused row");
        Check(run.CanContinue, "paused row remains continuable");
        Equal("first row kept its daemon snapshot", "paused", firstRow.Transfer?.Status);
        Equal("resume offset surfaced", 4UL, firstRow.Transfer?.ResumedFrom ?? 0);
        var originalId = firstRow.Id;
        int startedBefore = host.Started.Count;

        run.ResumeFile(originalId, host);
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(10));
        Equal("resume called with the original id", originalId, host.Resumed.Single());
        Equal("resume did not re-POST a new transfer", startedBefore, host.Started.Count);
        Equal("resumed row succeeded", ManagedFileState.Succeeded, firstRow.State);
        Equal("same row id retained", originalId, firstRow.Id);
        Equal("batch complete", 2, run.Completed);
        Equal("no pending left", false, run.CanContinue);

        // Pausing a queued row takes it out of the local queue without any daemon request.
        var plan2 = Plan(2);
        var block = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int started2 = 0;
        var host2 = new FakeBatchHost
        {
            OnStart = async request =>
            {
                if (Interlocked.Increment(ref started2) == 1) await block.Task;
                return Snapshot(request.TransferId, "running");
            },
            OnGet = id => Task.FromResult(Snapshot(id, "succeeded"))
        };
        var run2 = new ManagedFileBatchRun(plan2, 1);
        run2.Start(host2);
        await WaitUntil(() => host2.Started.Count == 1, 5000, "single start");
        var queued = run2.Rows[1];
        run2.PauseFile(queued.Id);
        Equal("queued row paused locally", ManagedFileState.Paused, queued.State);
        block.SetResult();
        await run2.Execution.WaitAsync(TimeSpan.FromSeconds(10));
        Equal("queued paused row was never dispatched", 1, host2.Started.Count);
        Check(run2.CanContinue, "locally paused queued row can continue");

        // Batch pause sends one pause per active row and keeps queued rows waiting.
        var plan3 = Plan(2);
        var status3 = new Dictionary<Guid, string>();
        var startedTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var host3 = new FakeBatchHost
        {
            OnStart = request =>
            {
                lock (status3) status3[request.TransferId] = "running";
                startedTcs.TrySetResult();
                return Task.FromResult(Snapshot(request.TransferId, "running"));
            },
            OnGet = id =>
            {
                lock (status3) return Task.FromResult(Snapshot(id, status3.TryGetValue(id, out var value) ? value : "running"));
            },
            OnPause = id =>
            {
                lock (status3)
                {
                    status3[id] = "paused";
                    return Task.FromResult(Snapshot(id, "paused", 6, 10, 6));
                }
            }
        };
        var run3 = new ManagedFileBatchRun(plan3, 1);
        run3.Start(host3);
        await startedTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        run3.Pause();
        await run3.Execution.WaitAsync(TimeSpan.FromSeconds(10));
        Equal("batch pause paused the active row", ManagedFileState.Paused, run3.Rows[0].State);
        Equal("batch pause left the queued row waiting", ManagedFileState.Waiting, run3.Rows[1].State);
        Equal("batch pause sent one pause request", 1, host3.Paused.Count);
        Check(!run3.Running && run3.PauseRequested, "paused run is idle with pause requested");
        Check(run3.CanContinue, "paused batch can continue");

        // CancelRemaining cancels only rows that were never dispatched.
        var plan4 = Plan(3);
        var hold = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int started4 = 0;
        var host4 = new FakeBatchHost
        {
            OnStart = async request =>
            {
                if (Interlocked.Increment(ref started4) == 1) await hold.Task;
                return Snapshot(request.TransferId, "running");
            },
            OnGet = id => Task.FromResult(Snapshot(id, "succeeded"))
        };
        var run4 = new ManagedFileBatchRun(plan4, 1);
        run4.Start(host4);
        await WaitUntil(() => host4.Started.Count == 1, 5000, "cancel start");
        run4.CancelRemaining();
        Equal("cancel unstarted rows", ManagedFileState.Cancelled, run4.Rows[1].State);
        Equal("cancel unstarted rows", ManagedFileState.Cancelled, run4.Rows[2].State);
        Equal("running row is not cancelled", ManagedFileState.Submitting, run4.Rows[0].State);
        hold.SetResult();
        await run4.Execution.WaitAsync(TimeSpan.FromSeconds(10));
        Equal("only the dispatched row reached the daemon", 1, host4.Started.Count);
        Equal("dispatched row still finished", ManagedFileState.Succeeded, run4.Rows[0].State);
        Check(!run4.CanContinue && !run4.HasPending, "cancelled unstarted rows are terminal");
        var exit = run4.ExitItems().ToArray();
        Check(exit.Length == 0, "completed/cancelled rows are excluded from exit state");
    }

    private static async Task DirectoriesThenFilesAndFailure()
    {
        var plan = Plan(2, directories: 2);
        var host = new FakeBatchHost();
        var run = new ManagedFileBatchRun(plan, 3);
        run.Start(host);
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(10));
        Check(host.Order.SequenceEqual([
            "dir:/dst/d0", "dir:/dst/d1",
            $"start:{plan.Files[0].Id:D}", $"start:{plan.Files[1].Id:D}"
        ]), "directories are created in order before any file dispatch: " + string.Join(",", host.Order));
        Equal("all created dirs counted", 2, run.CreatedDirectories);
        Equal("completed includes directories", 4, run.Completed);

        // Directory creation failure stops the run without dispatching files.
        var failPlan = Plan(2, directories: 1);
        var failHost = new FakeBatchHost
        {
            OnMkdir = _ => Task.FromException(new IOException("mkdir denied"))
        };
        var failRun = new ManagedFileBatchRun(failPlan, 3);
        failRun.Start(failHost);
        await failRun.Execution.WaitAsync(TimeSpan.FromSeconds(10));
        Equal("directory failure dispatched no files", 0, failHost.Started.Count);
        Check(failRun.Abandoned && failRun.Error != null && failRun.Error.Contains("mkdir denied"),
            "directory failure is reported");
        Check(!failRun.CanContinue, "an invalidated plan is not auto-continued");
        Equal("failed directory not counted", 0, failRun.CreatedDirectories);
    }

    private static async Task RateLimitAndUnknown()
    {
        int savedAttempts = ManagedFileBatchRun.RecoverAttempts;
        int savedDelay = ManagedFileBatchRun.RecoverDelayMs;
        try
        {
            // Marked 429 (pre-dispatch only) backs off by the server delay and retries same id.
            var plan = Plan(1);
            int calls = 0;
            var ids = new List<Guid>();
            var host = new FakeBatchHost
            {
                OnStart = request =>
                {
                    lock (ids) ids.Add(request.TransferId);
                    if (Interlocked.Increment(ref calls) == 1)
                        return Task.FromException<ManagedTransfer>(new TerminalFileRateLimitException(1, "执行限额"));
                    return Task.FromResult(Snapshot(request.TransferId, "succeeded"));
                }
            };
            var run = new ManagedFileBatchRun(plan, 1);
            var watch = System.Diagnostics.Stopwatch.StartNew();
            run.Start(host);
            await run.Execution.WaitAsync(TimeSpan.FromSeconds(10));
            watch.Stop();
            Equal("429 retried once", 2, calls);
            Check(watch.ElapsedMilliseconds >= 900, $"429 waited for the server delay ({watch.ElapsedMilliseconds} ms)");
            Equal("retry reused the frozen id", plan.Files[0].Id, ids[0]);
            Equal("retry reused the frozen id", plan.Files[0].Id, ids[1]);
            Equal("row succeeded after 429 backoff", ManagedFileState.Succeeded, run.Rows[0].State);

            // A 429 without the server delay field is a definite refusal, not a retryable backoff.
            var plainPlan = Plan(1);
            int plainCalls = 0;
            var plainHost = new FakeBatchHost
            {
                OnStart = _ =>
                {
                    Interlocked.Increment(ref plainCalls);
                    return Task.FromException<ManagedTransfer>(new DaemonApiException("rate limited", HttpStatusCode.TooManyRequests));
                }
            };
            var plainRun = new ManagedFileBatchRun(plainPlan, 1);
            plainRun.Start(plainHost);
            await plainRun.Execution.WaitAsync(TimeSpan.FromSeconds(10));
            Equal("unmarked 429 is not retried", 1, plainCalls);
            Equal("unmarked 429 fails the row", ManagedFileState.Failed, plainRun.Rows[0].State);
            Check(plainRun.Rows[0].Transfer == null, "pre-daemon failure has no daemon record");

            // Lost reply: only the original id is queried; unknown stops further dispatch.
            ManagedFileBatchRun.RecoverAttempts = 2;
            ManagedFileBatchRun.RecoverDelayMs = 1;
            var unknownPlan = Plan(2);
            int unknownStarts = 0;
            bool hasRecord = false;
            var unknownHost = new FakeBatchHost
            {
                OnStart = _ =>
                {
                    Interlocked.Increment(ref unknownStarts);
                    return Task.FromException<ManagedTransfer>(
                        new ManagementResultUnknownException(new HttpRequestException("connection reset")));
                },
                OnGet = id => hasRecord
                    ? Task.FromResult(Snapshot(id, "succeeded", 10, 10, 3, phase: "uploading"))
                    : Task.FromException<ManagedTransfer>(new IOException("no record yet"))
            };
            var unknownRun = new ManagedFileBatchRun(unknownPlan, 3);
            unknownRun.Start(unknownHost);
            await unknownRun.Execution.WaitAsync(TimeSpan.FromSeconds(10));
            Equal("lost reply sent exactly one start", 1, unknownStarts);
            Equal("unknown row state", ManagedFileState.Unknown, unknownRun.Rows[0].State);
            Equal("unknown blocks the remaining queue", ManagedFileState.Waiting, unknownRun.Rows[1].State);
            Equal("unknown is not auto-continued", false, unknownRun.CanContinue);
            var unknownExit = unknownRun.ExitItems().ToArray();
            Check(unknownExit.Any(item => item.TaskId == unknownRun.Rows[0].Id.ToString("D") &&
                item.State == ManagedBatchExitState.Unknown), "unknown row is reported to exit protection");
            Check(unknownExit.Any(item => item.TaskId == unknownRun.Rows[1].Id.ToString("D") &&
                item.State == ManagedBatchExitState.Queued), "never-dispatched row is queued");

            // Reconcile queries the same id and resolves the row without any new POST.
            hasRecord = true;
            await unknownRun.ReconcileAsync(unknownHost);
            Equal("reconcile sent no new start", 1, unknownStarts);
            Equal("reconciled row succeeded", ManagedFileState.Succeeded, unknownRun.Rows[0].State);
            Equal("reconciled sha/offset preserved", 3UL, unknownRun.Rows[0].Transfer?.ResumedFrom ?? 0);
            Check(unknownRun.CanContinue, "after reconcile the remaining queued row is continuable");

            // A changed daemon instance/revision stops scheduling and never claims success.
            var stalePlan = Plan(2);
            var staleGate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            int staleStarts = 0;
            var staleHost = new FakeBatchHost
            {
                OnStart = async request =>
                {
                    if (Interlocked.Increment(ref staleStarts) == 1) await staleGate.Task;
                    return Snapshot(request.TransferId, "running");
                },
                OnGet = id => Task.FromResult(Snapshot(id, "running"))
            };
            var staleRun = new ManagedFileBatchRun(stalePlan, 1);
            staleRun.Start(staleHost);
            await WaitUntil(() => staleHost.Started.Count == 1, 5000, "stale start");
            staleHost.RevisionFlag = false;
            staleGate.SetResult();
            await staleRun.Execution.WaitAsync(TimeSpan.FromSeconds(10));
            Check(staleRun.Rows[0].State == ManagedFileState.Unknown, "revision change marks in-flight row unknown");
            Equal("revision change did not dispatch the next file", 1, staleHost.Started.Count);
            Check(!staleRun.Running, "stale run stops");

            // Route verification failure abandons the plan without dispatching.
            var routePlan = Plan(2);
            var routeHost = new FakeBatchHost
            {
                OnVerify = () => Task.FromException(new IOException("主机、跳板或代理配置已变化，请重新选择目标。"))
            };
            var routeRun = new ManagedFileBatchRun(routePlan, 3);
            routeRun.Start(routeHost);
            await routeRun.Execution.WaitAsync(TimeSpan.FromSeconds(10));
            Equal("route change dispatches nothing", 0, routeHost.Started.Count);
            Check(routeRun.Abandoned && routeRun.Error != null && routeRun.Error.Contains("配置已变化"),
                "route change is reported");
        }
        finally
        {
            ManagedFileBatchRun.RecoverAttempts = savedAttempts;
            ManagedFileBatchRun.RecoverDelayMs = savedDelay;
        }
    }

    private static async Task ExitSnapshotRules()
    {
        var plan = Plan(2, directories: 1);
        var run = new ManagedFileBatchRun(plan, 1);
        var initial = run.ExitItems().ToArray();
        Equal("unstarted run exposes dir + files", 3, initial.Length);
        Check(initial.All(item => item.State == ManagedBatchExitState.Queued), "unstarted items are Queued");
        Equal("directory exit id is stable and deterministic", $"{plan.Id:D}:dir:0", initial[0].TaskId);
        Equal("file exit id is the frozen transfer id", plan.Files[0].Id.ToString("D"), initial[1].TaskId);
        Check(initial.All(item => item.BatchId == plan.Id.ToString("D") && item.DaemonInstance == plan.DaemonInstance),
            "exit items carry batch id and frozen daemon instance");

        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var host = new FakeBatchHost
        {
            OnStart = async request =>
            {
                await gate.Task;
                return Snapshot(request.TransferId, "running");
            },
            OnGet = id => Task.FromResult(Snapshot(id, "succeeded"))
        };
        run.Start(host);
        await WaitUntil(() => host.Started.Count == 1, 5000, "dispatch for exit state");
        var dispatching = run.ExitItems().ToArray();
        Equal("created directory step is excluded", 2, dispatching.Length);
        Equal("in-flight file is Dispatching", ManagedBatchExitState.Dispatching, dispatching[0].State);
        Equal("queued file is Queued", ManagedBatchExitState.Queued, dispatching[1].State);
        gate.SetResult();
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(10));
        Equal("finished items are excluded", 0, run.ExitItems().Count());

        // Accepted maps only daemon-confirmed running rows; no duplicates across a resume.
        var plan2 = Plan(1);
        var status = new Dictionary<Guid, string>();
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var host2 = new FakeBatchHost
        {
            OnStart = request =>
            {
                lock (status) status[request.TransferId] = "running";
                started.TrySetResult();
                return Task.FromResult(Snapshot(request.TransferId, "running"));
            },
            OnGet = id =>
            {
                lock (status) return Task.FromResult(Snapshot(id, status.TryGetValue(id, out var value) ? value : "running"));
            },
            OnPause = id =>
            {
                lock (status)
                {
                    status[id] = "paused";
                    return Task.FromResult(Snapshot(id, "paused"));
                }
            }
        };
        var run2 = new ManagedFileBatchRun(plan2, 1);
        run2.Start(host2);
        await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var accepted = run2.ExitItems().ToArray();
        Equal("running daemon transfer is Accepted", ManagedBatchExitState.Accepted, accepted.Single().State);
        run2.Pause();
        await run2.Execution.WaitAsync(TimeSpan.FromSeconds(10));
        var paused = run2.ExitItems().ToArray();
        Equal("paused daemon record is not running", ManagedBatchExitState.Paused, paused.Single().State);
        Equal("paused transfer keeps its id", plan2.Files[0].Id.ToString("D"), paused.Single().TaskId);

        var batches = new ManagedFileBatches();
        Check(batches.ExitItems().Length == 0, "empty workspace has no outstanding items");
    }

    private static async Task LostReceiptsBlockWrites()
    {
        static Exception Lost() => new ManagementResultUnknownException(new HttpRequestException("lost reply"));
        var plan = Plan(3);
        var sends = new[] { new TaskCompletionSource<ManagedTransfer>(), new TaskCompletionSource<ManagedTransfer>() };
        var reads = new[] { new TaskCompletionSource<ManagedTransfer>(), new TaskCompletionSource<ManagedTransfer>() };
        int starts = 0, queries = 0;
        var host = new FakeBatchHost
        {
            OnStart = req => ++starts <= 2 ? sends[starts - 1].Task : Task.FromResult(Snapshot(req.TransferId, "succeeded")),
            OnGet = id => reads[queries++].Task
        };
        var run = new ManagedFileBatchRun(plan, 2);
        run.Start(host);
        Equal("both workers dispatched before losing their replies", 2, starts);
        sends[0].SetException(Lost());
        sends[1].SetException(Lost());
        await WaitUntil(() => queries == 2);
        reads[0].SetResult(Snapshot(plan.Files[0].Id, "succeeded"));
        await WaitUntil(() => run.Rows[0].State == ManagedFileState.Succeeded);
        reads[1].SetResult(Snapshot(plan.Files[1].Id, "unknown"));
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(5));
        Equal("pending second receipt blocked third POST", 2, starts);
        Equal("third item stayed queued", ManagedFileState.Waiting, run.Rows[2].State);

        // An already claimed row can also be inside its asynchronous route check.
        var pending = new TaskCompletionSource<ManagedTransfer>();
        var routeCheck = new TaskCompletionSource();
        int checks = 0;
        host = new FakeBatchHost
        {
            OnVerify = () => ++checks == 3 ? routeCheck.Task : Task.CompletedTask,
            OnStart = req => pending.Task,
            OnGet = id => Task.FromResult(Snapshot(id, "unknown"))
        };
        run = new ManagedFileBatchRun(Plan(2), 2);
        run.Start(host);
        pending.SetException(Lost());
        await WaitUntil(() => run.HasUnknown);
        routeCheck.SetResult();
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(5));
        Equal("post-verification check blocked a previously claimed row", 1, host.Started.Count);

        foreach (bool batch in new[] { false, true })
        {
            var start = new TaskCompletionSource<ManagedTransfer>();
            var pausePlan = Plan(1);
            var id = pausePlan.Files[0].Id;
            int lookups = 0;
            host = new FakeBatchHost
            {
                OnStart = _ => start.Task,
                OnPause = _ => Task.FromException<ManagedTransfer>(Lost()),
                OnGet = key => { lookups++; return Task.FromResult(Snapshot(key, "paused")); }
            };
            run = new ManagedFileBatchRun(pausePlan, 1);
            run.Start(host);
            if (batch) run.Pause(); else run.PauseFile(id);
            start.SetResult(Snapshot(id, "running"));
            await run.Execution.WaitAsync(TimeSpan.FromSeconds(5));
            Equal("lost pause sent once", 1, host.Paused.Count);
            Equal("pause reconciled by GET", 1, lookups);
            Equal("original id paused", id, host.Paused.Single());
            Equal("recovered pause", ManagedFileState.Paused, run.Rows[0].State);
        }

        int oldReads = 0;
        host = new FakeBatchHost
        {
            OnGet = _ => { oldReads++; throw new DaemonInstanceChangedException(); }
        };
        run = new ManagedFileBatchRun(Plan(1), 1);
        run.Start(host);
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(5));
        Check(run.HasUnknown && !run.CanContinue && run.Rows[0].Error?.Contains("结果待确认") == true,
            "daemon change preserves unknown result in the row notice");
        Equal("changed instance stops polling", 1, oldReads);

        var mkdir = new TaskCompletionSource();
        host = new FakeBatchHost { OnMkdir = _ => mkdir.Task };
        run = new ManagedFileBatchRun(Plan(0, 1), 1);
        run.Start(host);
        Equal("mkdir in flight", ManagedBatchExitState.Dispatching, run.ExitItems().Single().State);
        mkdir.SetException(Lost());
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(5));
        var planner = new FakePlannerApi();
        planner.Seed("host-a", "/dst/d0");
        await run.ReconcileAsync(host, planner);
        run.Start(host);
        Check(run.HasUnknown && !run.CanContinue && run.DirectoryCheck != null, "existence does not prove ownership");
        Equal("no duplicate mkdir", 1, host.Directories.Count);
        Equal("unknown directory included in exit", ManagedBatchExitState.Unknown, run.ExitItems().Single().State);
        Equal("unknown directory path", "/dst/d0", run.ExitItems().Single().DirectoryPath);
    }

    private static async Task DispatchBoundaries()
    {
        foreach (bool resume in new[] { false, true })
        {
            var host = new FakeBatchHost();
            var run = new ManagedFileBatchRun(Plan(2), 1);
            var id = run.Rows[0].Id;
            Task<ManagedTransfer> Changed()
            {
                host.AvailableFlag = host.RevisionFlag = false;
                throw new DaemonInstanceChangedException();
            }
            if (resume)
            {
                host.OnStart = req => Task.FromResult(Snapshot(req.TransferId, "paused"));
                run.Start(host);
                await run.Execution;
                host.OnResume = _ => Changed();
            }
            else host.OnStart = _ => Changed();
            run.Start(host);
            await run.Execution;
            Check(run.HasUnknown && !run.CanContinue && run.ExitItems().Any(e =>
                e.TaskId == id.ToString("D") && e.State == ManagedBatchExitState.Unknown),
                "post-response instance change retains unknown exit item");
            host.RevisionFlag = host.AvailableFlag = true;
            run.Start(host);
            await run.ReconcileAsync(host);
            Check(host.Started.Count == (resume ? 2 : 1) && host.Resumed.Count == (resume ? 1 : 0) &&
                run.Rows[0].State == ManagedFileState.Succeeded, "reconciliation uses only original id GET");
        }

        foreach (bool backoff in new[] { false, true })
        {
            var host = new FakeBatchHost();
            host.OnVerify = () => host.VerifyCalls == (backoff ? 3 : 2)
                ? Task.FromException(new IOException("配置已变化")) : Task.CompletedTask;
            if (backoff) host.OnStart = _ => throw new TerminalFileRateLimitException(1, "限流");
            var run = new ManagedFileBatchRun(Plan(3), 1);
            run.Start(host);
            await run.Execution;
            run.Start(host);
            await run.Execution;
            Check(run.Abandoned && !run.CanContinue && run.Error?.Contains("配置已变化") == true &&
                host.Started.Count == (backoff ? 1 : 0), "route mismatch stops all further writes even if restored");
        }

        var pending = new TaskCompletionSource<ManagedTransfer>(TaskCreationOptions.RunContinuationsAsynchronously);
        var parallel = new FakeBatchHost { OnGet = _ => pending.Task };
        parallel.OnVerify = () => parallel.VerifyCalls == 3
            ? Task.FromException(new IOException("配置已变化")) : Task.CompletedTask;
        var active = new ManagedFileBatchRun(Plan(4), 3);
        active.Start(parallel);
        pending.SetResult(Snapshot(active.Rows[0].Id, "succeeded"));
        await active.Execution.WaitAsync(TimeSpan.FromSeconds(5));
        Check(active.Abandoned && parallel.Started.Count == 1 && active.Rows[0].State == ManagedFileState.Succeeded,
            "route mismatch leaves accepted workers observable");
    }

    internal static void Verify()
    {
        PlannerUploadsRecursiveTrees().GetAwaiter().GetResult();
        PlannerConflictsAndSymlinks().GetAwaiter().GetResult();
        PlannerDownloadsAndExchange().GetAwaiter().GetResult();
        DestinationCollisionsAndChoices().GetAwaiter().GetResult();
        DispatchBoundaries().GetAwaiter().GetResult();
        Console.WriteLine("PASS local collisions, replacement selection beyond 40, start/resume binding changes, route invalidation");
        ManagedCopyTests.Verify();
        ManagedTransferWireShape();
        foreach (var (concurrency, files, expectedMax) in new[] { (1, 4, 1), (2, 5, 2), (3, 6, 3) })
            ConcurrencyCap(concurrency, files, expectedMax).GetAwaiter().GetResult();
        PauseResumeAndCancel().GetAwaiter().GetResult();
        DirectoriesThenFilesAndFailure().GetAwaiter().GetResult();
        RateLimitAndUnknown().GetAwaiter().GetResult();
        ExitSnapshotRules().GetAwaiter().GetResult();
        LostReceiptsBlockWrites().GetAwaiter().GetResult();
        Console.WriteLine("PASS concurrent receipt loss, route check race, pause POST once, mkdir exit accounting");
        Console.WriteLine("PASS F25/F29 managed batches: planner trees/conflicts/exchange, concurrency 1-3 cap, " +
            "pause/resume same id, cancel unstarted, 429 backoff, lost-reply reconcile and exit snapshot");
    }
}
