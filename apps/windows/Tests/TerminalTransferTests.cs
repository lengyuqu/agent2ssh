using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;

namespace Agent2SSHNative;

/// <summary>WA01 model tests: the per-file batch state machine, transfer_id ownership,
/// failure classification, directory steps and unknown-result reconciliation, all without a
/// window or a daemon.</summary>
internal static class TerminalTransferTests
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

    private static readonly FileTransferBinding Binding = new(
        7, Guid.Parse("11111111-2222-3333-4444-555555555555"), "w3-one", "http://127.0.0.1:45123/", 8123);

    private static TerminalFileEntry File(string name, ulong? size = 100) => new(name, "regular", size, 1700000000);

    private static TerminalFileEntry Dir(string name) => new(name, "directory", null, 1700000000);

    private static TransferTask Task(string[] names, bool upload = true, bool resumeCapable = true,
        HashSet<string>? replacements = null)
    {
        var task = TransferTask.Create(Binding, "w3-one · 1", upload, @"C:\wa01\local", "/wa01/remote",
            names.Select(name => File(name)).ToArray(),
            replacements ?? new HashSet<string>(StringComparer.Ordinal), resumeCapable);
        return task;
    }

    private static TransferTask DirectoryTask(params string[] directories)
    {
        return TransferTask.Create(Binding, "w3-one · 1", true, @"C:\wa01\local", "/wa01/remote",
            directories.Select(Dir).ToArray(),
            new HashSet<string>(StringComparer.Ordinal), resumeCapable: true);
    }

    private static PlannedTransferEntry PlanEntry(TransferDirectory root, string relative, bool directory, ulong? size = null)
    {
        string local = root.LocalPath;
        string remote = root.RemotePath;
        foreach (var part in relative.Split('/'))
        {
            local = WindowsTerminalFiles.Join(false, local, part);
            remote = WindowsTerminalFiles.Join(true, remote, part);
        }
        return new(local, remote, directory, relative, size);
    }

    private static void RequestShape()
    {
        var capable = Task(["big.bin"]).Files.Single();
        string capableJson = JsonSerializer.Serialize(capable.CopyRequest(), DaemonClient.ReviewJson);
        using (var doc = JsonDocument.Parse(capableJson))
        {
            var root = doc.RootElement;
            Equal("operation", "upload", root.GetProperty("operation").GetString());
            Equal("remote path", "/wa01/remote/big.bin", root.GetProperty("path").GetString());
            Equal("local source", @"C:\wa01\local\big.bin", root.GetProperty("local_path").GetString());
            Equal("transfer id", capable.Id, root.GetProperty("transfer_id").GetGuid());
            Check(root.GetProperty("resume").GetBoolean(), "resume capable sends resume from the first request");
        }

        var download = TransferTask.Create(Binding, "w3-one · 1", false, @"C:\wa01\local", "/wa01/remote",
            [File("dl.bin")], [], true);
        var dl = download.Files.Single();
        using (var doc = JsonDocument.Parse(JsonSerializer.Serialize(dl.CopyRequest(), DaemonClient.ReviewJson)))
        {
            var root = doc.RootElement;
            Equal("download operation", "download", root.GetProperty("operation").GetString());
            Equal("remote source", "/wa01/remote/dl.bin", root.GetProperty("path").GetString());
            Equal("local destination", @"C:\wa01\local\dl.bin", root.GetProperty("local_path").GetString());
            Check(doc.RootElement.GetProperty("resume").GetBoolean(), "download resume field");
        }

        var incapable = Task(["old.bin"], resumeCapable: false).Files.Single();
        using (var doc = JsonDocument.Parse(JsonSerializer.Serialize(incapable.CopyRequest(), DaemonClient.ReviewJson)))
        {
            Check(!doc.RootElement.TryGetProperty("resume", out _),
                "old daemon must not receive a resume field it does not understand");
            Equal("old daemon keeps its id", incapable.Id, doc.RootElement.GetProperty("transfer_id").GetGuid());
        }
    }

    private static void BatchIdentity()
    {
        var task = Task(["a.bin", "b.bin", "c.bin"], replacements: new HashSet<string> { "b.bin" });
        var files = task.Files.ToArray();
        Equal("file rows", 3, files.Length);
        Equal("unique ids", 3, files.Select(file => file.Id).Distinct().Count());
        Check(files.All(file => file.Id != task.Id), "a file never borrows the batch id");
        Check(files.All(file => file.Binding.Matches(Binding)), "each file keeps the frozen pane/connection binding");
        Check(files.Single(file => file.Name == "b.bin").Replace, "overwrite decision is frozen per file");
        Equal("upload action", "上传", task.Action);
        Check(task.State == TransferTaskState.Resumable && task.CanContinue, "fresh batch can be continued");
        Equal("not done yet", 0, task.CompletedTopLevelCount);
    }

    private static void MultiFileInterruptAndContinue()
    {
        var task = Task(["f1", "f2", "f3", "f4", "f5"]);
        var files = task.Files.ToArray();
        var originalIds = files.Select(file => file.Id).ToArray();
        var work = task.NextWork().ToArray();
        Equal("first item", "f1", ((TransferFile)work[0]).Name);

        // First file completes, second is interrupted, the rest stay waiting.
        files[0].BeginAttempt(false);
        files[0].Complete(0, 100);
        files[1].BeginAttempt(false);
        var state = FileTransferFailure.Classify(new IOException("connection dropped"), files[1].ResumeCapable, false);
        Equal("interrupted capable file is resumable", TransferFileState.Resumable, state);
        files[1].State = state;
        files[1].Reason = "connection dropped";
        Equal("done count", 1, task.CompletedFiles);
        Equal("task resumable", TransferTaskState.Resumable, task.State);
        Equal("continuable rows", 4, task.ContinuableCount);

        // Continue: f2 reuses its original id, waiting files use the ids they were assigned,
        // done f1 is never in the work list again.
        var continueWork = task.NextWork().OfType<TransferFile>().ToArray();
        Check(continueWork.Select(file => file.Name).SequenceEqual(["f2", "f3", "f4", "f5"]),
            "continue order skips done rows and keeps waiting rows in order");
        Equal("f2 original id", originalIds[1], continueWork[0].Id);
        Check(continueWork[0].State == TransferFileState.Resumable, "f2 is resuming");
        Equal("f3 preassigned id", originalIds[2], continueWork[1].Id);
        Check(continueWork.Select(file => file.Id).SequenceEqual(originalIds.Skip(1)), "all ids preserved");
        foreach (var file in continueWork)
        {
            bool resuming = file.State != TransferFileState.Waiting;
            file.BeginAttempt(resuming);
            file.Complete(resuming ? 50UL : 0UL, 50UL);
        }
        Check(files.All(file => file.State == TransferFileState.Done), "all files done");
        Check(files[1].Id == originalIds[1], "continue reused the original transfer id");
        Equal("f2 bytes include offset", 100UL, files[1].Bytes);
        Equal("f2 resumed from", 50UL, files[1].ResumedFrom);
        Equal("finished state", TransferTaskState.Finished, task.State);
        Equal("finished label", "已完成", task.StateLabel);
        Equal("finished continuable", 0, task.ContinuableCount);
    }

    private static void RepeatedInterruptsAndContinue()
    {
        var task = Task(["a", "b", "c"]);
        var files = task.Files.ToArray();
        var bId = files[1].Id;
        files[0].BeginAttempt(false);
        files[0].Complete(0, 100);

        // First interruption on b.
        files[1].BeginAttempt(false);
        files[1].State = FileTransferFailure.Classify(new IOException("drop 1"), files[1].ResumeCapable, false);
        Equal("first drop resumable", TransferFileState.Resumable, files[1].State);

        // Continue -> b fails again; its state and id must survive the second attempt.
        files[1].BeginAttempt(true);
        Equal("second attempt counts", 2, files[1].Attempts);
        files[1].State = FileTransferFailure.Classify(new IOException("drop 2"), files[1].ResumeCapable, false);
        Equal("second drop still resumable", TransferFileState.Resumable, files[1].State);
        Equal("id survives second drop", bId, files[1].Id);
        Equal("c still waiting", TransferFileState.Waiting, files[2].State);
        Check(task.CanContinue && task.ContinuableCount == 2, "b and c are both continuable");

        // Cancel on the third attempt, then continue once more.
        files[1].BeginAttempt(true);
        files[1].State = FileTransferFailure.Classify(
            new DaemonApiException("transfer cancelled", HttpStatusCode.Gone), files[1].ResumeCapable, true);
        Equal("cancel is cancelled", TransferFileState.Cancelled, files[1].State);
        Check(files[1].CanContinue, "cancelled resumable row can continue");
        Check(files[1].CanRestart, "cancelled row can be restarted");

        var pending = task.NextWork().OfType<TransferFile>().ToArray();
        Check(pending.Select(file => file.Name).SequenceEqual(["b", "c"]), "b then c remain");
        Equal("third continue keeps b id", bId, pending[0].Id);
        files[1].BeginAttempt(true);
        files[1].Complete(70, 30);
        files[2].BeginAttempt(false);
        files[2].Complete(0, 100);
        Equal("four attempts recorded", 4, files[1].Attempts);
        Equal("b final bytes", 100UL, files[1].Bytes);
        Equal("finished after third continue", TransferTaskState.Finished, task.State);
    }

    private static void FailureClassification()
    {
        Equal("unknown outcome stays unconfirmed", TransferFileState.Unconfirmed,
            FileTransferFailure.Classify(new ManagementResultUnknownException(new HttpRequestException("socket closed")), true, false));
        var unknownRow = Task(["u"]).Files.Single();
        unknownRow.State = TransferFileState.Unconfirmed;
        Equal("unknown outcome not continued", false, unknownRow.CanContinue);

        var rejected = new DaemonApiException(
            "resume_rejected: the source size changed since the partial transfer started (100 -> 101)",
            HttpStatusCode.Conflict);
        Equal("resume_rejected needs restart", TransferFileState.RestartRequired,
            FileTransferFailure.Classify(rejected, true, false));
        Equal("conflict needs restart", TransferFileState.RestartRequired,
            FileTransferFailure.Classify(new DaemonApiException(
                "the destination already exists or is no longer a regular file", HttpStatusCode.Conflict), true, false));
        Equal("already running/completed goes to check", TransferFileState.Unconfirmed,
            FileTransferFailure.Classify(new DaemonApiException(
                "transfer is already running or completed", HttpStatusCode.Conflict), true, false));
        Equal("another active transfer waits", TransferFileState.Resumable,
            FileTransferFailure.Classify(new DaemonApiException(
                "another transfer is active in this terminal", HttpStatusCode.Conflict), true, false));
        Equal("active without capability is failed", TransferFileState.Failed,
            FileTransferFailure.Classify(new DaemonApiException(
                "another transfer is active in this terminal", HttpStatusCode.Conflict), false, false));
        Equal("410 is cancelled", TransferFileState.Cancelled,
            FileTransferFailure.Classify(new DaemonApiException("transfer cancelled", HttpStatusCode.Gone), true, true));
        Equal("400 capable is resumable", TransferFileState.Resumable,
            FileTransferFailure.Classify(new DaemonApiException("bad request", HttpStatusCode.BadRequest), true, false));
        Equal("400 incapable failed", TransferFileState.Failed,
            FileTransferFailure.Classify(new DaemonApiException("bad request", HttpStatusCode.BadRequest), false, false));
        Equal("stopping default is cancelled", TransferFileState.Cancelled,
            FileTransferFailure.Classify(new IOException("aborted"), true, true));
        Equal("incapable interruption failed", TransferFileState.Failed,
            FileTransferFailure.Classify(new IOException("aborted"), false, false));
        Equal("transport without status is unknown", TransferFileState.Unconfirmed,
            FileTransferFailure.Classify(new HttpRequestException("connection reset", null, null), true, false));
        Equal("daemon instance change needs restart", TransferFileState.RestartRequired,
            FileTransferFailure.Classify(new DaemonInstanceChangedException(), true, false));
        Equal("lost binding needs restart", TransferFileState.RestartRequired,
            FileTransferFailure.Classify(new TransferConnectionLostException("pane closed"), true, false));
    }

    private static void RestartGetsNewId()
    {
        var task = Task(["a", "b"]);
        var files = task.Files.ToArray();
        var oldId = files[0].Id;
        files[0].State = FileTransferFailure.Classify(
            new DaemonApiException("resume_rejected: source changed", HttpStatusCode.Conflict), true, false);
        files[0].Reason = "resume_rejected: source changed";
        Equal("restart required state", TransferTaskState.RestartRequired, task.State);
        Check(!files[0].CanContinue && files[0].CanRestart, "refused row can only restart");
        Check(task.CanRestart, "task offers restart");
        Check(task.CanContinue, "b still waits and can be continued");
        Equal("continue excludes refused row", "b", task.NextWork().OfType<TransferFile>().Single().Name);

        files[0].Restart();
        Check(files[0].Id != oldId, "restart mints a new transfer id");
        Equal("restart keeps direction", true, files[0].Upload);
        Equal("restart keeps local path", @"C:\wa01\local\a", files[0].LocalPath);
        Equal("restart keeps remote path", "/wa01/remote/a", files[0].RemotePath);
        Check(files[0].Binding.Matches(Binding), "restart keeps binding");
        Equal("restart waits", TransferFileState.Waiting, files[0].State);
        Equal("restart clears reason", null, files[0].Reason);
        Equal("restart does not disturb b", true, files[1].State == TransferFileState.Waiting);
        Check(task.NextWork().OfType<TransferFile>().First().Name == "a", "restarted row is scheduled again");
    }

    private static void OldDaemonWithoutResume()
    {
        var task = Task(["old1", "old2"], resumeCapable: false);
        var files = task.Files.ToArray();
        Equal("no resume capable flag", false, files[0].ResumeCapable);
        files[0].BeginAttempt(false);
        files[0].State = FileTransferFailure.Classify(new IOException("drop"), false, false);
        Equal("incapable failed", TransferFileState.Failed, files[0].State);
        Check(!files[0].CanContinue, "failed old-daemon row cannot continue");
        Check(!task.CanRestart, "failed old-daemon row is not a metadata restart request");
        Check(task.CanContinue, "the waiting second file still offers continue");
        var work = task.NextWork().OfType<TransferFile>().ToArray();
        Equal("old daemon continues only waiting rows", "old2", work.Single().Name);
        files[1].BeginAttempt(false);
        files[1].Complete(0, 100);
        Equal("old daemon partial batch state", TransferTaskState.Failed, task.State);
        Equal("old daemon partial batch label", "已失败", task.StateLabel);
        Check(!task.CanContinue, "nothing left to continue");

        // A cancel with capability keeps the row continuable; without capability it is failed.
        var capableTask = Task(["cap1", "cap2"]);
        var cap = capableTask.Files.ToArray();
        cap[0].BeginAttempt(false);
        cap[0].State = FileTransferFailure.Classify(
            new DaemonApiException("transfer cancelled", HttpStatusCode.Gone), cap[0].ResumeCapable, true);
        Equal("capable cancel state", TransferFileState.Cancelled, cap[0].State);
        Check(cap[0].CanContinue, "capable cancel keeps continue");
        Equal("waiting rows also continue", 2, capableTask.ContinuableCount);
    }

    private static void UnknownResultAndReconciliation()
    {
        var task = Task(["u1", "u2"]);
        var files = task.Files.ToArray();
        files[0].BeginAttempt(false);
        files[0].State = FileTransferFailure.Classify(
            new ManagementResultUnknownException(new HttpRequestException("socket closed")), true, false);
        files[0].Reason = "结果待确认";
        Equal("unknown task state", TransferTaskState.Unconfirmed, task.State);
        Check(task.CanVerify && !files[0].CanContinue, "unknown row needs checking, not automatic continue");
        Equal("unknown is not scheduled", "u2", task.NextWork().OfType<TransferFile>().Single().Name);

        // Daemon status: succeeded with resumed offset and SHA-256.
        TransferReconciliation.Apply(files[0], new ManagedTransfer
        {
            TransferId = files[0].Id, Status = "succeeded", Bytes = 4096, Total = 4096,
            ResumedFrom = 1024, Sha256 = "abc123"
        }, null);
        Equal("reconciled done", TransferFileState.Done, files[0].State);
        Equal("reconciled offset", 1024UL, files[0].ResumedFrom);
        Equal("reconciled bytes", 4096UL, files[0].Bytes);
        Equal("reconciled sha", "abc123", files[0].Sha256);

        // Paused/failed/running/unknown statuses.
        var paused = Task(["p"]).Files.Single();
        paused.State = TransferFileState.Unconfirmed;
        TransferReconciliation.Apply(paused, new ManagedTransfer { TransferId = paused.Id, Status = "paused", Error = "paused" }, null);
        Equal("paused becomes cancelled", TransferFileState.Cancelled, paused.State);
        Check(paused.CanContinue, "paused partial can continue");

        var rejected = Task(["r"]).Files.Single();
        rejected.State = TransferFileState.Unconfirmed;
        TransferReconciliation.Apply(rejected, new ManagedTransfer
        {
            TransferId = rejected.Id, Status = "failed",
            Error = "resume_rejected: the source modification time changed"
        }, null);
        Equal("failed with rejection needs restart", TransferFileState.RestartRequired, rejected.State);

        var running = Task(["run"]).Files.Single();
        running.State = TransferFileState.Unconfirmed;
        TransferReconciliation.Apply(running, new ManagedTransfer { TransferId = running.Id, Status = "running", Bytes = 5 }, null);
        Equal("still running stays unknown", TransferFileState.Unconfirmed, running.State);

        var receipt = Task(["rec"]).Files.Single();
        receipt.State = TransferFileState.Unconfirmed;
        TransferReconciliation.Apply(receipt, null, "succeeded");
        Equal("receipt succeeded resolves done", TransferFileState.Done, receipt.State);
        var receiptActive = Task(["ract"]).Files.Single();
        receiptActive.State = TransferFileState.Unconfirmed;
        TransferReconciliation.Apply(receiptActive, null, "active");
        Equal("receipt active stays unknown", TransferFileState.Unconfirmed, receiptActive.State);
    }

    private static void DirectoryTreesSameNamesAndEmpty()
    {
        var task = DirectoryTask("a", "b", "empty");
        var roots = task.Directories.ToArray();
        Equal("directory roots", 3, roots.Length);
        Equal("no fake file rows before planning", 0, task.Files.Count());
        foreach (var root in roots)
        {
            Check(!root.Expanded && root.Retryable, "directory starts as an unexpanded step");
        }

        // Two directories, each with a nested same-named child and a sibling directory.
        task.ApplyDirectoryPlan(roots[0], [
            PlanEntry(roots[0], "d1", true),
            PlanEntry(roots[0], "d1/same.txt", false, 11),
            PlanEntry(roots[0], "d2", true),
            PlanEntry(roots[0], "d2/same.txt", false, 22),
            PlanEntry(roots[0], "d1/empty", true),
        ]);
        task.ApplyDirectoryPlan(roots[1], [
            PlanEntry(roots[1], "same.txt", false, 33),
        ]);
        task.ApplyDirectoryPlan(roots[2], []);

        var files = task.Files.ToArray();
        Equal("distinct same-named files", 3, files.Length);
        Equal("distinct ids", 3, files.Select(file => file.Id).Distinct().Count());
        Check(files.All(file => file.Id != task.Id), "child files never reuse a batch/directory id");
        Check(files.Select(file => file.Name).Distinct().Count() == 3, "display names distinguish directories");
        Check(files.Any(file => file.LocalPath.EndsWith(@"\a\d1\same.txt", StringComparison.Ordinal) &&
            file.RemotePath == "/wa01/remote/a/d1/same.txt" && file.TopLevel == 0),
            "first nested same-name has its full path and top-level index");
        Check(files.Any(file => file.LocalPath.EndsWith(@"\a\d2\same.txt", StringComparison.Ordinal) &&
            file.RemotePath == "/wa01/remote/a/d2/same.txt" && file.TopLevel == 0),
            "second nested same-name has its own full path");
        Check(files.Any(file => file.LocalPath.EndsWith(@"\b\same.txt", StringComparison.Ordinal) &&
            file.RemotePath == "/wa01/remote/b/same.txt" && file.TopLevel == 1),
            "same name in another top-level directory is a different record");
        Check(files.All(file => file.DirectoryChild && !file.Replace), "directory children use their own records");

        // Re-applying the same plan is idempotent and keeps every id.
        var ids = files.Select(file => file.Id).ToArray();
        task.ApplyDirectoryPlan(roots[0], []);
        Check(task.Files.Select(file => file.Id).SequenceEqual(ids), "re-planning never mints new ids");

        // The planned tree has independent directory steps and creates them before their files.
        Check(task.Directories.Any(dir => dir.Name == "a/d1/empty" && dir.Expanded), "empty nested directory is a step");
        Check(task.Directories.Any(dir => dir.Name == "a/d1"), "nested directory step exists");
        var work = task.NextWork().ToArray();
        Equal("root directory first", roots[0], work[0]);
        Check(work.OfType<TransferDirectory>().All(dir => dir.Retryable), "directory steps are pending");

        // Execute the batch in order: directories become Created, files Done.
        foreach (var item in work)
        {
            if (item is TransferDirectory directory)
            {
                directory.State = TransferDirectoryState.Creating;
                directory.State = TransferDirectoryState.Created;
            }
            else if (item is TransferFile file)
            {
                file.BeginAttempt(false);
                file.Complete(0, file.KnownSize ?? 0);
            }
        }
        Equal("all top-level entries completed", 3, task.CompletedTopLevelCount);
        Equal("directory batch finished", TransferTaskState.Finished, task.State);
    }

    private static void DirectoryFailureStates()
    {
        // Listing failure: no fake file rows, directory is retryable, continue works.
        var task = DirectoryTask("tree");
        var root = task.Directories.Single();
        root.State = TransferDirectoryState.Planning;
        Equal("planning is running", TransferTaskState.Running, task.State);
        root.State = TransferDirectoryState.Failed;
        root.Reason = "directory listing failed";
        Equal("no fake rows after plan failure", 0, task.Files.Count());
        Equal("plan failure marks batch failed", TransferTaskState.Failed, task.State);
        Check(task.CanContinue, "failed directory step can be continued");
        Equal("only directory step is scheduled", root, task.NextWork().Single());
        task.ApplyDirectoryPlan(root, [PlanEntry(root, "file.bin", false, 5)]);
        root.State = TransferDirectoryState.Waiting;
        Equal("planned child exists", 1, task.Files.Count());

        // mkdir failure leaves children waiting and the directory failed; continue retries both.
        root.State = TransferDirectoryState.Creating;
        root.State = TransferDirectoryState.Failed;
        root.Reason = "mkdir denied";
        var child = task.Files.Single();
        Equal("child stays waiting", TransferFileState.Waiting, child.State);
        Equal("mkdir failure marks batch failed", TransferTaskState.Failed, task.State);
        var work = task.NextWork().ToArray();
        Equal("directory retried before its file", root, work[0]);
        Equal("child follows directory", child, work[1]);
        root.State = TransferDirectoryState.Created;
        child.BeginAttempt(false);
        child.Complete(0, 5);
        Equal("batch recovers after directory creation", TransferTaskState.Finished, task.State);

        // Empty directory finishes with no file record at all.
        var emptyTask = DirectoryTask("empty");
        var emptyRoot = emptyTask.Directories.Single();
        emptyTask.ApplyDirectoryPlan(emptyRoot, []);
        emptyRoot.State = TransferDirectoryState.Created;
        Equal("empty directory has no files", 0, emptyTask.Files.Count());
        Equal("empty directory counts as completed top level", 1, emptyTask.CompletedTopLevelCount);
        Equal("empty directory finished", TransferTaskState.Finished, emptyTask.State);
    }

    private static void ZeroByteAndBinding()
    {
        var task = TransferTask.Create(Binding, "w3-one · 1", true, @"C:\wa01\local", "/wa01/remote",
            [File("zero.bin", 0)], [], true);
        var file = task.Files.Single();
        Equal("zero known size", 0UL, file.KnownSize ?? 1);
        Check(file.CopyRequest().Resume == true, "zero-byte file still requests resume mode");
        file.BeginAttempt(false);
        file.Complete(0, 0);
        Equal("zero-byte done", TransferFileState.Done, file.State);
        Equal("zero-byte bytes", 0UL, file.Bytes ?? 0);
        Equal("zero-byte task finished", TransferTaskState.Finished, task.State);

        // A file cannot continue on a different pane, terminal, host, endpoint or daemon instance.
        var otherPane = Binding with { PaneId = 8 };
        var otherTerminal = Binding with { TerminalId = Guid.NewGuid() };
        var otherHost = Binding with { Host = "w3-two" };
        var otherEndpoint = Binding with { Endpoint = "http://127.0.0.1:45124/" };
        var otherPid = Binding with { DaemonPid = 9999 };
        Check(Binding.Matches(Binding with { }), "identical binding matches");
        Check(!Binding.Matches(otherPane) && !Binding.Matches(otherTerminal) && !Binding.Matches(otherHost) &&
            !Binding.Matches(otherEndpoint) && !Binding.Matches(otherPid), "every binding field participates");

        // Connection loss turns unfinished rows into explicit restarts and keeps unknown for checking.
        var lost = Task(["done", "resume", "waiting", "unknown"]);
        var rows = lost.Files.ToArray();
        rows[0].State = TransferFileState.Done;
        rows[1].State = TransferFileState.Resumable;
        rows[1].Reason = "drop";
        rows[2].State = TransferFileState.Waiting;
        rows[3].State = TransferFileState.Unconfirmed;
        rows[3].Reason = "lost reply";
        lost.InvalidateConnection("原终端连接已失效");
        Equal("done row preserved", TransferFileState.Done, rows[0].State);
        Equal("resumable becomes restart", TransferFileState.RestartRequired, rows[1].State);
        Equal("waiting becomes restart", TransferFileState.RestartRequired, rows[2].State);
        Equal("unknown preserved for checking", TransferFileState.Unconfirmed, rows[3].State);
        Check(rows[1].Reason == "原终端连接已失效" && rows[2].Reason == "原终端连接已失效", "reason shown on restart rows");
    }

    private static void ShellPeerIdentity()
    {
        Guid instance = Guid.NewGuid(), revision = Guid.NewGuid(), shell = Guid.NewGuid(), ssh = Guid.NewGuid();
        var host = new HostEntry("local", "127.0.0.1", "w4", 2222);
        var route = SharedHostRoute.Create(host.Name, [host], [])!;
        var peer = new ShellFilePeer(instance, revision, 1, shell, "local:alpha", route, 2, ssh);
        var binding = peer.Borrow("http://127.0.0.1:7722/", 100);
        Check(binding.TerminalId == ssh && binding.PaneId == 1 && binding.Host == "local",
            "file API addresses B while task stays with A");
        Check(peer.OwnerMatches(instance, revision, 1, shell, "local:alpha") &&
            !peer.OwnerMatches(Guid.NewGuid(), revision, 1, shell, "local:alpha") &&
            !peer.OwnerMatches(instance, Guid.NewGuid(), 1, shell, "local:alpha") &&
            !peer.OwnerMatches(instance, revision, 1, shell, "local:beta") &&
            !peer.OwnerMatches(instance, revision, 1, Guid.NewGuid(), "local:alpha"), "local shell endpoint changed");
        Check(peer.AttachmentMatches(2, ssh, route) && !peer.AttachmentMatches(3, ssh, route) &&
            !peer.AttachmentMatches(2, Guid.NewGuid(), route) &&
            !peer.AttachmentMatches(2, ssh, SharedHostRoute.Create(host.Name, [host with { Port = 2223 }], [])),
            "borrow never follows a new pane, PTY or route");
        Check(!binding.Matches(binding with { Peer = peer with { } }) &&
            !binding.Matches(binding with { Peer = null }), "reselecting the same endpoint does not revive an old binding");
        foreach (var bad in new[] { peer with { SshTerminal = shell }, peer with { SshView = 1 },
            peer with { SshTerminal = null, SshView = null } })
        {
            try { bad.Borrow(binding.Endpoint, 100); throw new InvalidDataException("invalid SFTP attachment"); }
            catch (InvalidOperationException) { }
        }
        var local = new TerminalFileBrowser(@"C:\test", false);
        var remote = new TerminalFileBrowser("/test", true);
        var entry = File("中文 x");
        local.SetListing(new(local.Path, [entry]), false);
        remote.SetListing(new(remote.Path, []), false);
        var captured = new ShellFileSelection(peer, true, new(local.Path, local.Entries), new(remote.Path, remote.Entries),
            local.Revision, remote.Revision, 1, 2, 3, [entry]);
        bool Current() => captured.Current(peer, local, remote, 1, 2, 3, [entry]);
        Check(Current() && !captured.Current(peer, local, remote, 2, 2, 3, [entry]) &&
            !captured.Current(peer, local, remote, 1, 2, 3, []), "selection drift expires a confirmation");
        Check(captured.Unchanged(captured.Local, captured.Remote) &&
            !captured.Unchanged(captured.Local, new(remote.Path, [entry])) &&
            !captured.Unchanged(new(local.Path, [entry with { Size = 999 }]), captured.Remote),
            "late collision or changed source file");
        var download = captured with { Upload = false, Remote = new(remote.Path, [entry]), Local = new(local.Path, []) };
        Check(download.Unchanged(download.Local, download.Remote) &&
            !download.Unchanged(new(local.Path, [File("中文 X")]), download.Remote), "Windows case-insensitive collision");
        remote.SetDraft("/other");
        remote.SetDraft("/test");
        Check(!Current(), "editing and restoring the same path invalidates confirmation");
        Console.WriteLine("PASS W4 separate owner/attachment, same-name SSH, revision drift, conflict and both directions");
    }

    internal static void Verify()
    {
        ShellPeerIdentity();
        RequestShape();
        BatchIdentity();
        MultiFileInterruptAndContinue();
        RepeatedInterruptsAndContinue();
        FailureClassification();
        RestartGetsNewId();
        OldDaemonWithoutResume();
        UnknownResultAndReconciliation();
        DirectoryTreesSameNamesAndEmpty();
        DirectoryFailureStates();
        ZeroByteAndBinding();
        Console.WriteLine("PASS WA01 terminal SFTP batch: per-file ids/states, repeated continue, restart, " +
            "old-daemon request shape, unknown reconciliation, directory steps and binding");
    }
}
