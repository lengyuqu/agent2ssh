using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal static class ManagedCopyTests
{
    private sealed class Planner : IManagedFilePlannerApi
    {
        internal readonly Dictionary<string, TerminalFileListing> Listings = new(StringComparer.Ordinal);
        internal string Digest = new('a', 64);
        internal bool Preview = true;
        internal bool SameHost = true;
        internal bool RoutesChanged;
        internal bool UniqueRoutes = true;

        internal void Add(string path, params TerminalFileEntry[] entries) => Listings[path] = new(path, entries);
        public bool Supports(string capability) => capability switch
        {
            ManagedFilePlanner.PreviewCapability => Preview,
            ManagedFilePlanner.SameHostCapability => SameHost,
            _ => true
        };

        public Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid revision, CancellationToken ct)
        {
            UniqueRoutes &= routes.Length == 1;
            if (RoutesChanged) throw new IOException("主机路由已变化");
            return Task.CompletedTask;
        }

        public Task<TerminalFileListing> ListRemoteDirectoryAsync(string host, string path, Guid revision,
            CancellationToken ct) => Task.FromResult(Listings[path]);
        public Task<string> FingerprintAsync(SharedHostRoute route, string path, Guid revision, CancellationToken ct) =>
            Task.FromResult(Digest);
    }

    private static void Check(bool passed, string name)
    {
        if (!passed) throw new InvalidDataException(name);
    }

    private static TerminalFileEntry File(string name) => new(name, "regular", 7, 1800000000);
    private static TerminalFileEntry Directory(string name) => new(name, "directory", null, 1800000000);

    private static async Task Reject(Func<Task> operation, string reason)
    {
        try { await operation(); }
        catch (IOException error) when (error.Message.Contains(reason, StringComparison.Ordinal)) { return; }
        throw new InvalidDataException($"Expected refusal: {reason}");
    }

    private static async Task Exercise()
    {
        var route = SharedHostRoute.Create("h", [new("h", "10.0.0.1", "fixture", 22)], [])!;
        var otherRoute = SharedHostRoute.Create("h", [new("h", "10.0.0.2", "fixture", 22)], [])!;
        var endpoint = ManagedFileEndpoint.Remote(route);
        var tree = Directory("tree");
        var entry = File("root.txt");
        var source = new ManagedFileBatchSource(endpoint, "/src", [tree, entry], Guid.NewGuid(), "fixture");
        var api = new Planner();
        api.Add("/src", tree, entry);
        api.Add("/src/tree", Directory("empty"), File("same.txt"));
        api.Add("/src/tree/empty");
        api.Add("/dst", tree, File("root.txt"), File("root (1).txt"));
        api.Add("/dst/tree", File("same.txt"), File("same (1).txt"));
        api.Add("/src/tree/child");
        api.Add("/root", File("nested-other"));
        api.Listings["/src-alias"] = api.Listings["/src"];
        var ct = CancellationToken.None;
        Task<ManagedFileBatchPlan> Build(string path) => ManagedFilePlanner.BuildAsync(api, source, endpoint, path, ct);

        var terminal = source with { Entries = [tree with { Size = 4096 }, entry] };
        var fromTerminal = await ManagedFilePlanner.BuildAsync(api, terminal, endpoint, "/dst", ct);
        Check(fromTerminal.Directories.SequenceEqual(["/dst/tree/empty"]),
            "terminal directory stat size can be absent in the paged SFTP view");
        await Reject(() => ManagedFilePlanner.BuildAsync(api,
            terminal with { Entries = [entry with { Size = 8 }] }, endpoint, "/dst", ct), "源目录内容已变化");
        await Reject(() => ManagedFilePlanner.BuildAsync(api,
            terminal with { Entries = [tree with { ModifiedUnix = 1800000001 }] }, endpoint, "/dst", ct), "源目录内容已变化");

        var draft = await Build("/dst");
        Check(draft.IsSameHost && draft.Routes.Length == 1 && api.UniqueRoutes, "same host sends exactly one expected route");
        Check(draft.Files.Length == 0 && draft.Directories.SequenceEqual(["/dst/tree/empty"]),
            "default skip + reused target directory + nested empty directory");
        var conflicts = draft.Preview!.Conflicts;
        Check(conflicts.Length == 2 && conflicts[0].Alternate == "/dst/tree/same (2).txt" &&
            conflicts[1].Alternate == "/dst/root (2).txt", "alternative paths avoid all existing siblings");
        var choices = new Dictionary<int, ManagedConflictChoice>
        {
            [0] = ManagedConflictChoice.KeepBoth,
            [1] = ManagedConflictChoice.Replace
        };
        var confirmed = await ManagedFilePlanner.ConfirmAsync(api, draft, choices, ct);
        Check(confirmed.Files.Select(file => file.Id).SequenceEqual(draft.Preview.Steps.Where(row => row.Entry.Regular).Select(row => row.Id)),
            "confirmation preserves the frozen preview ids");
        var keep = confirmed.Files[0].Request;
        var replace = confirmed.Files[1].Request;
        Check(!keep.Replace && keep.ExpectedRoutes!.Length == 1 && keep.Path == "/src/tree/same.txt" &&
            keep.DestinationPath == conflicts[0].Alternate && keep.DirectoryCopy?.OverwriteHash == null,
            "keep both preserves original and freezes a fresh path");
        Check(replace.Replace && replace.DestinationPath == "/dst/root.txt" && replace.DirectoryCopy is
            { Source.Size: 7, Source.ModifiedUnix: 1800000000, Destination.Size: 7, Destination.ModifiedUnix: 1800000000 } &&
            replace.DirectoryCopy.OverwriteHash == api.Digest, "reviewed overwrite binds both versions and destination digest");
        using var json = JsonDocument.Parse(JsonSerializer.Serialize(replace, DaemonClient.ReviewJson));
        Check(json.RootElement.GetProperty("directory_copy").GetProperty("overwrite_hash").GetString() == api.Digest &&
            json.RootElement.GetProperty("expected_routes").GetArrayLength() == 1 &&
            json.RootElement.GetProperty("transfer_id").GetGuid() == replace.TransferId,
            "managed overwrite wire contract");
        await Reject(() => Build("/src-alias"), "同一个目录");
        await Reject(() => Build("/src/tree"), "自身或其子目录");
        await Reject(() => Build("/src/tree/child"), "自身或其子目录");
        await Reject(() => ManagedFilePlanner.BuildAsync(api, source,
            ManagedFileEndpoint.Remote(otherRoute), "/dst", ct), "连接路由不一致");

        api.Digest = new string('b', 64);
        await Reject(() => ManagedFilePlanner.ConfirmAsync(api, draft, choices, ct), "目标已变化");
        api.RoutesChanged = true;
        await Reject(() => ManagedFilePlanner.ConfirmAsync(api, draft, choices, ct), "路由已变化");
        api.RoutesChanged = false;
        api.Add("/dst/tree", File("same.txt"), File("same (1).txt"), File("same (2).txt"));
        await Reject(() => ManagedFilePlanner.ConfirmAsync(api, draft, choices, ct), "目标已变化");

        api.Add("/dst", File("tree"));
        var directoryConflict = await Build("/dst");
        var keepTree = await ManagedFilePlanner.ConfirmAsync(api, directoryConflict,
            new Dictionary<int, ManagedConflictChoice> { [0] = ManagedConflictChoice.KeepBoth }, ct);
        Check(keepTree.Directories.SequenceEqual(["/dst/tree (1)", "/dst/tree (1)/empty"]) &&
            keepTree.Files.Any(row => row.Request.DestinationPath == "/dst/tree (1)/same.txt"),
            "mismatched destination kind can keep the entire source subtree under a fresh name");

        api.Preview = false;
        api.Add("/dst", File("root.txt"));
        var legacy = await Build("/dst");
        Check(!legacy.Preview!.Conflicts.Single().CanReplace, "legacy collision forbids explicit overwrite");
        await Reject(() => ManagedFilePlanner.ConfirmAsync(api, legacy,
            new Dictionary<int, ManagedConflictChoice> { [0] = ManagedConflictChoice.Replace }, ct), "不能覆盖");
        api.SameHost = false;
        await Reject(() => Build("/dst"), "更新 daemon");
    }

    internal static void Verify()
    {
        Exercise().GetAwaiter().GetResult();
        Console.WriteLine("PASS managed same-host path guards, conflict tree, versioned overwrite and stale confirmation");
    }
}
