using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal static class IndependentDragTests
{
    internal static void Verify()
    {
        var file = new TerminalFileEntry("project.txt", "regular", 3, 7);
        var folder = new TerminalFileEntry("project", "directory", null, 7);
        var link = new TerminalFileEntry("project-link", "symlink", null, 7);
        var unrelated = file with { Name = "unrelated.txt" };
        var browser = new TerminalFileBrowser("/source", true) { Entries = [file, folder, link, unrelated] };
        var matches = browser.Visible("project", showHidden: true);
        Check(matches.Length == 3 && matches[0] == folder && matches.Contains(file) && matches.Contains(link),
            "classification combines with the filename filter and sorting");
        Check(matches.Where(entry => IndependentFileCopy.MatchesType(entry, IndependentFileType.Directory))
            .SequenceEqual([folder]), "directory mode excludes files and links");
        var visibleFiles = matches.Where(entry => IndependentFileCopy.MatchesType(entry, IndependentFileType.File)).ToArray();
        Check(FileDragSnapshot.PickRows(file, visibleFiles, remote: true).SequenceEqual([file]),
            "filtered-out directory cannot participate in a file drag");
        Check(FileDragSnapshot.PickRows(folder, [folder, file], remote: true).SequenceEqual([folder, file]),
            "dragging a selected member captures the entire visible selection");
        Check(FileDragSnapshot.PickRows(unrelated, [folder, file], remote: true).SequenceEqual([unrelated]),
            "dragging an unselected row captures just that row");

        var a = new HostEntry("a", "127.0.0.1", "fixture", 2221);
        var b = new HostEntry("b", "127.0.0.1", "fixture", 2222);
        var endpointA = ManagedFileEndpoint.Remote(SharedHostRoute.Create("a", [a, b], [])!);
        var endpointB = ManagedFileEndpoint.Remote(SharedHostRoute.Create("b", [a, b], [])!);
        var source = new IndependentFileLocation(null, endpointA, "/source", 1, 0);
        var local = source with { Endpoint = ManagedFileEndpoint.Local };
        Check(IndependentFileCopy.Rejection(source, source, [file])?.Contains("同一个目录") == true, "same directory");
        Check(IndependentFileCopy.Rejection(source, source with { Directory = "/source/project/nested" }, [folder])
                ?.Contains("子目录") == true, "same endpoint subtree");
        Check(IndependentFileCopy.Rejection(source, source with { Directory = "/source/project-cache" }, [folder]) == null,
            "subtree rejection checks path components");
        Check(IndependentFileCopy.Rejection(source, source with { Endpoint = endpointB }, [folder]) == null,
            "same directory path across endpoints is allowed");
        Check(IndependentFileCopy.Rejection(source, source with { Endpoint = endpointB }, [link])?.Contains("链接") == true,
            "links cannot be dragged");
        Check(IndependentFileCopy.Rejection(local, local, [file])?.Contains("SSH") == true, "local-only target");

        VerifyPicked(endpointA).GetAwaiter().GetResult();
        Console.WriteLine("PASS independent file drag selection, classification, target guards and grouped upload");
    }

    private static async Task VerifyPicked(ManagedFileEndpoint endpoint)
    {
        string temp = Directory.CreateTempSubdirectory("a2s-independent-drag-").FullName;
        try
        {
            string first = Directory.CreateDirectory(Path.Combine(temp, "first")).FullName;
            string second = Directory.CreateDirectory(Path.Combine(temp, "second")).FullName;
            string bird = Path.Combine(first, "bird.txt");
            string apple = Path.Combine(second, "apple.txt");
            await File.WriteAllTextAsync(bird, "bird");
            await File.WriteAllTextAsync(apple, "apple");
            await File.WriteAllTextAsync(Path.Combine(second, "bird.txt"), "other");
            var groups = IndependentFileCopy.PickSources([bird, apple]);
            Check(groups.Length == 2 && groups[0].Entries.Single().Name == "bird.txt" &&
                groups[1].Entries.Single().Name == "apple.txt", "picker keeps independent parent directories");
            Reject(() => IndependentFileCopy.PickSources([bird, Path.Combine(second, "bird.txt")]), "重名");
            Reject(() => IndependentFileCopy.PickSources([first]), "普通文件");

            var origin = new ManagedFileBatchSource(ManagedFileEndpoint.Local, temp,
                groups.SelectMany(group => group.Entries).ToArray(), Guid.NewGuid(), "fixture", groups);
            var api = new PickerPlanner();
            var plan = await ManagedFilePlanner.BuildAsync(api, origin, endpoint, "/target", CancellationToken.None);
            Check(plan.Preview is { Conflicts: [{ RelativePath: "bird.txt" }] }, "existing destination uses the shared conflict plan");
            Check(plan.Preview!.Steps.Select(step => step.SourcePath).SequenceEqual([bird, apple]),
                "preview uses each canonical original path");
            Check(plan.Files.Select(unit => unit.Request.Path).SequenceEqual(["/target/apple.txt"]),
                "unresolved conflict never becomes a queued write");
            var confirmed = await ManagedFilePlanner.ConfirmAsync(api, plan,
                new Dictionary<int, ManagedConflictChoice> { [0] = ManagedConflictChoice.KeepBoth }, CancellationToken.None);
            Check(confirmed.Files.Length == 2 && confirmed.Files[0].Request.Path != "/target/bird.txt" &&
                confirmed.Files[1].Request.Path == "/target/apple.txt", "confirmation binds Keep Both for the grouped plan");
            Check(confirmed.Files.Select(unit => unit.Id).SequenceEqual(plan.Preview.Steps.Select(step => step.Id)),
                "preview and confirmation share stable transfer IDs");
            await File.AppendAllTextAsync(apple, " external change");
            Reject(() => ManagedFilePlanner.ConfirmAsync(api, plan, new Dictionary<int, ManagedConflictChoice>(),
                CancellationToken.None).GetAwaiter().GetResult(), "源项目已变化");
        }
        finally { Directory.Delete(temp, recursive: true); }
    }

    private static void Reject(Action action, string reason)
    {
        try
        {
            action();
            throw new InvalidOperationException($"Independent drag accepted an invalid intent: {reason}");
        }
        catch (IOException error) when (error.Message.Contains(reason, StringComparison.Ordinal)) { }
    }

    private static void Check(bool condition, string detail)
    {
        if (!condition) throw new InvalidOperationException($"Independent drag: {detail}");
    }

    private sealed class PickerPlanner : IManagedFilePlannerApi
    {
        public bool Supports(string capability) => false;
        public Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid revision, CancellationToken ct) => Task.CompletedTask;

        public Task<TerminalFileListing> ListRemoteDirectoryAsync(string host, string path, Guid revision, CancellationToken ct) =>
            Task.FromResult(new TerminalFileListing(path, [new("bird.txt", "regular", 3, 7)]));
    }
}
