using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Text.Json;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal static class DirectoryMergeTests
{
    internal static void Verify()
    {
        VerifyTrees().GetAwaiter().GetResult();
        VerifyDownloadNames().GetAwaiter().GetResult();
        VerifyLocalPathsAndWire();
        VerifyRecovery();
    }

    private static async Task VerifyTrees()
    {
        string source = Path.GetFullPath(@"C:\b9-merge-fixture");
        const string target = "/target";
        var selected = new[] { Entry("tree", "directory") };
        string root = Path.Combine(source, "tree");
        var listings = new Dictionary<string, TerminalFileEntry[]>
        {
            [source] = selected,
            [root] = [Entry("copy.txt"), Entry("copy (2).txt"), Entry("empty", "directory"),
                Entry("over.txt"), Entry("redirect", "directory"), Entry("source-link", "symlink")],
            [Path.Combine(root, "empty")] = [],
            [Path.Combine(root, "redirect")] = [Entry("inside.txt")],
            [target] = [Entry("tree", "directory")],
            [target + "/tree"] = [Entry("copy.txt"), Entry("copy (1).txt"), Entry("over.txt"), Entry("redirect", "symlink")]
        };
        var fingerprints = new List<string>();
        async Task<DirectoryMergePlan> Build(TerminalFileEntry[] chosen) => await DirectoryMergePlan.Build(true, source, target, chosen,
            (_, path) => Task.FromResult(new TerminalFileListing(path, listings[path])),
            (_, path) => { fingerprints.Add(path); return Task.FromResult(path); },
            _ => Task.FromResult(new DirectoryCopyVersion(7, 40.1234567)));
        var plan = await Build(selected);
        Check(plan.Rows.Count == 8, "recursive inventory includes type-conflict subtree and source link");
        Check(fingerprints.SequenceEqual(new[] { "/target/tree/copy.txt", "/target/tree/over.txt" }), "reads only regular overwrite candidates");
        int Index(string relative) => plan.Rows.ToList().FindIndex(row => row.Relative == relative);
        int copy = Index("tree/copy.txt"), overwrite = Index("tree/over.txt"), redirect = Index("tree/redirect");
        int sourceLink = Index("tree/source-link"), empty = Index("tree/empty");
        Check(plan.Rows[empty].Empty, "preview identifies empty directory");
        Check(plan.Rows[copy].Version.ModifiedUnix == 40.1234567, "full Windows mtime is pinned");
        Check(plan.Rows[sourceLink].Conflict && !plan.Rows[sourceLink].Allows(DirectoryMergeChoice.KeepBoth), "source links only skip");
        Check(!plan.Rows[redirect].Allows(DirectoryMergeChoice.Overwrite), "destination links cannot be overwritten");
        var defaults = plan.Resolve(new Dictionary<int, DirectoryMergeChoice>());
        Check(defaults.Count == 3 && defaults.Any(step => step.Destination.EndsWith("/empty")), "default skip excludes the entire conflicting subtree");
        var choices = new Dictionary<int, DirectoryMergeChoice>
        {
            [copy] = DirectoryMergeChoice.KeepBoth,
            [overwrite] = DirectoryMergeChoice.Overwrite,
            [redirect] = DirectoryMergeChoice.KeepBoth
        };
        var resolved = plan.Resolve(choices);
        Check(resolved.Any(step => step.Row == copy && step.Destination == "/target/tree/copy (3).txt" && step.Expected == null),
            "keep both reserves existing names and all selected sibling names");
        Check(resolved.Any(step => step.Row == overwrite && step.Expected?.Regular == true), "overwrite carries the existing regular file");
        Check(resolved.Any(step => step.Destination == "/target/tree/redirect (1)/inside.txt"), "type conflict keep both stays in its new subtree");
        Check(resolved.All(step => step.Row != sourceLink), "link never becomes executable step");
        choices[redirect] = DirectoryMergeChoice.Overwrite;
        MustFail(() => plan.Resolve(choices), "reject overwrite of type conflict");
        await MustFailAsync(() => Build([Entry("changed", "directory")]), "stale selection must be refreshed");
    }

    private static async Task VerifyDownloadNames()
    {
        const string source = "/source";
        string target = Path.GetFullPath(@"C:\b9-merge-fixture");
        var chosen = new[] { Entry("tree", "directory") };
        var listings = new Dictionary<string, TerminalFileEntry[]>
        {
            [source] = chosen,
            [source + "/tree"] = [Entry("DATA.txt")],
            [target] = [Entry("TREE", "directory")],
            [Path.Combine(target, "TREE")] = [Entry("data.txt"), Entry("data (1).TXT")]
        };
        Task<DirectoryMergePlan> Build() => DirectoryMergePlan.Build(false, source, target, chosen,
            (_, path) => Task.FromResult(new TerminalFileListing(path, listings[path])),
            (_, _) => Task.FromResult(new string('a', 64)),
            _ => throw new Exception("download does not use local source timestamps"));
        var plan = await Build();
        Check(plan.Rows[0].ReusesDirectory && plan.Rows[1].Existing?.Name == "data.txt", "download preserves actual Windows destination spelling");
        var keep = plan.Resolve(new Dictionary<int, DirectoryMergeChoice> { [1] = DirectoryMergeChoice.KeepBoth });
        Check(keep[1].Destination == Path.Combine(target, "TREE", "DATA (2).txt"), "download chooses a case-insensitively unoccupied copy name");
        listings[source + "/tree"] = [Entry("DATA.txt"), Entry("data.txt")];
        await MustFailAsync(Build, "reject case-folded sibling collisions on Windows");
        listings[source + "/tree"] = [Entry("CON")];
        await MustFailAsync(Build, "reject Windows reserved file names");
    }

    private static void VerifyLocalPathsAndWire()
    {
        using var fixture = new MergeTestDirectory();
        string canonical = DirectoryMergeLocal.CanonicalDirectory(fixture.Path);
        Check(canonical.StartsWith(@"\\?\", StringComparison.Ordinal), "Win32 path uses Rust canonical prefix");
        string filePath = Path.Combine(canonical, "file.txt");
        File.WriteAllBytes(filePath, [1, 2, 3]);
        Check(DirectoryMergeLocal.List(canonical).Entries.Single().Regular, "verbatim path supports file listing");
        Check(DirectoryMergeLocal.Version(filePath).Size == 3, "version captures bytes and timestamp");
        string hash = DirectoryMergeLocal.Fingerprint(filePath);
        File.WriteAllBytes(filePath, [4, 5, 6]);
        Check(DirectoryMergeLocal.Fingerprint(filePath) != hash, "digest detects same-size replacement");
        var binding = new FileTransferBinding(5, Guid.NewGuid(), "fixture", "http://127.0.0.1:1/", 50);
        var file = new TransferFile(Guid.NewGuid(), binding, true, filePath, "/dest/file.txt", "file.txt", true, true, 3,
            0, "file.txt", directoryChild: true);
        var condition = new DirectoryCopyCondition(DirectoryMergeLocal.Version(filePath), hash);
        using var wire = JsonDocument.Parse(JsonSerializer.Serialize(file.CopyRequest(condition), DaemonClient.ReviewJson));
        var request = wire.RootElement;
        Check(request.GetProperty("local_path").GetString() == filePath && request.GetProperty("resume").GetBoolean(), "path and existing resume contract are preserved");
        var merge = request.GetProperty("directory_copy");
        Check(merge.GetProperty("source").GetProperty("size").GetUInt64() == 3 && merge.GetProperty("overwrite_hash").GetString() == hash,
            "exact snake-case condition is sent to daemon");
        using var ordinary = JsonDocument.Parse(JsonSerializer.Serialize(file.CopyRequest(), DaemonClient.ReviewJson));
        Check(!ordinary.RootElement.TryGetProperty("directory_copy", out _), "ordinary serial transfers remain wire-compatible");
    }

    private static void VerifyRecovery()
    {
        var binding = new FileTransferBinding(1, Guid.NewGuid(), "fixture", "http://127.0.0.1:1/", 42);
        var file = new TransferFile(Guid.NewGuid(), binding, true, @"C:\fixture\source.txt", "/target.txt",
            "target.txt", true, true, 12, 0, "target.txt", directoryChild: true);
        var receipt = new ManagedTransfer
        {
            TransferId = file.Id,
            TerminalId = binding.TerminalId,
            Host = binding.Host,
            Operation = new() { Operation = "upload", Path = file.RemotePath, LocalPath = file.LocalPath },
            Status = "running"
        };
        var empty = new TerminalTransferLookup(null, null, false);
        file.BeginAttempt(false);
        file.State = TransferFileState.Failed;
        DirectoryMergeRecovery.ApplyReceipt(file, empty);
        Check(file.State == TransferFileState.Unconfirmed && !file.CanContinue, "missing receipt after a dispatch freezes the file");
        DirectoryMergeRecovery.ApplyReceipt(file, new(receipt, null, false));
        Check(file.State == TransferFileState.Unconfirmed && !file.CanContinue, "running receipt waits instead of repeating the request");
        DirectoryMergeRecovery.ApplyReceipt(file, new(receipt with { Status = "paused" }, null, false));
        Check(file.CanContinue && file.CopyRequest().TransferId == receipt.TransferId, "confirmed cancellation permits resume with the original id");
        DirectoryMergeRecovery.ApplyReceipt(file, new(null, "failed", false));
        Check(file.CanContinue && file.CopyRequest().TransferId == receipt.TransferId, "durable confirmed failure can be retried");
        DirectoryMergeRecovery.ApplyReceipt(file, new(receipt with { TerminalId = Guid.NewGuid(), Status = "succeeded" }, null, false));
        Check(file.State == TransferFileState.Unconfirmed, "success from another terminal cannot complete the row");
        DirectoryMergeRecovery.ApplyReceipt(file, new(receipt with { Status = "succeeded", Bytes = 12 }, null, false));
        Check(DirectoryMergeRecovery.IsFinalized(file) && !file.CanContinue && file.Bytes == 12, "a matching success receipt closes the row without dispatch");
        DirectoryMergeRecovery.ApplyReceipt(file, empty);
        Check(DirectoryMergeRecovery.IsFinalized(file), "expired or absent later receipt does not reopen a completed row");
        Exception[] refused = [new TerminalFileRateLimitException(60, "limit"),
            new DaemonApiException("paused", HttpStatusCode.Locked), new DaemonApiException("refused", HttpStatusCode.Forbidden)];
        foreach (var error in refused)
        {
            file.Restart();
            Guid id = file.Id;
            file.BeginAttempt(false);
            DirectoryMergeRecovery.RecordCopyRejection(file, error);
            Check(file.Attempts == 0 && file.CopyRequest().TransferId == id, "known preflight refusal permits retry without a receipt");
        }
        Exception[] ambiguous = [new ManagementResultUnknownException(new IOException("lost reply")),
            new DaemonApiException("worker error", HttpStatusCode.BadRequest)];
        foreach (var error in ambiguous)
        {
            file.Restart();
            file.BeginAttempt(false);
            DirectoryMergeRecovery.RecordCopyRejection(file, error);
            DirectoryMergeRecovery.ApplyReceipt(file, empty);
            Check(file.Attempts == 1 && file.State == TransferFileState.Unconfirmed && !file.CanContinue,
                "lost replies and worker failures with no receipt cannot repeat the copy");
        }
    }

    private static TerminalFileEntry Entry(string name, string kind = "regular") => new(name, kind, kind == "regular" ? 7ul : null, 40);

    private static void MustFail(Action action, string name)
    {
        try { action(); }
        catch (Exception error) when (error is IOException or ArgumentException) { return; }
        throw new InvalidOperationException(name);
    }

    private static async Task MustFailAsync(Func<Task> action, string name)
    {
        try { await action(); }
        catch (Exception error) when (error is IOException or ArgumentException) { return; }
        throw new InvalidOperationException(name);
    }

    private static void Check(bool passed, string name)
    {
        if (!passed) throw new InvalidOperationException(name);
    }

    private sealed class MergeTestDirectory : IDisposable
    {
        internal string Path { get; } = Directory.CreateTempSubdirectory("a2s-b9-merge-model-").FullName;
        public void Dispose() => Directory.Delete(Path, recursive: true);
    }
}
