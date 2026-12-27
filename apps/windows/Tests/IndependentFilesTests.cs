using System;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Agent2SSHNative;

internal static class IndependentFilesTests
{
    internal static void Verify()
    {
        void Check(bool condition, string detail)
        {
            if (!condition) throw new InvalidOperationException($"Independent files: {detail}");
        }
        var a = new HostEntry("a", "127.0.0.1", "fixture", 2221);
        var b = new HostEntry("b", "127.0.0.1", "fixture", 2222);
        var endpointA = ManagedFileEndpoint.Remote(SharedHostRoute.Create("a", [a, b], [])!);
        var endpointB = ManagedFileEndpoint.Remote(SharedHostRoute.Create("b", [a, b], [])!);
        var origin = new IndependentFileLocation(null, endpointA, "/tmp/files", 1, 2);
        var target = origin with { Endpoint = endpointB };
        var entry = new TerminalFileEntry("same.txt", "regular", 3, 7);
        var other = entry with { ModifiedUnix = 8 };
        Check(origin != target, "same name and directory on different SSH endpoints must not match");
        Check(origin != origin with { Navigation = 2 }, "navigation must invalidate a captured directory");
        Check(origin != origin with { DraftVersion = 3 }, "editing the path must invalidate a capture");
        Check(origin.VerifyListing(new("/tmp/files", [entry]), [entry]), "exact row must be accepted");
        Check(!origin.VerifyListing(new("/tmp/files", [other]), [entry]), "modified file must be refused");
        Check(!origin.VerifyListing(new("/other", [entry]), [entry]), "a different canonical directory must be refused");
        Check(!origin.VerifyListing(new("/tmp/files", [entry]), [], entry.Name), "a taken destination must be refused");

        var rename = new IndependentFileEdit(IndependentFileChange.Rename, origin, [entry], 3);
        Check(!rename.ValidName("../escape") && !rename.ValidName(entry.Name), "invalid and unchanged names must be refused");
        var batch = rename.RemoteBatch(rename.Requests("next.txt"));
        var item = batch.Items.Single();
        Check(item.Host == "a" && item.OldPath == "/tmp/files/same.txt" && item.NewPath == "/tmp/files/next.txt" &&
            item.ExpectedRoute.Profiles.Single().Port == 2221 && batch.StopOnError, "remote rename must match the frozen route and paths");
        var report = new SftpBatchReport
        {
            BatchId = batch.BatchId, Finished = true, Total = 1, Completed = 1, Successful = 1,
            Results = [new() { Id = item.Id, Host = item.Host, Operation = item.Operation, Ok = true, Status = 200,
                Result = JsonSerializer.SerializeToElement(new { exit_code = 0 }) }]
        };
        Check(batch.Outcome(report) != null, "bound successful report must settle");
        Check(batch.Outcome(report with { BatchId = Guid.NewGuid() }) == null, "wrong batch ID must stay unknown");
        Check(batch.Outcome(report with { Finished = false }) == null, "unfinished batch must stay unknown");
        Check(batch.Outcome(report with { Results = [report.Results[0] with { Host = "b" }] }) == null,
            "wrong report endpoint must stay unknown");

        var mkdir = new IndependentFileEdit(IndependentFileChange.Mkdir, origin, [], 0);
        Check(mkdir.RemoteBatch(mkdir.Requests("new folder")).Items.Single().Exclusive, "mkdir must be exclusive");
        var delete = new IndependentFileEdit(IndependentFileChange.Delete, origin,
            [entry, new("dir", "directory", null, 7)], 0);
        Check(delete.RemoteBatch(delete.Requests("")).Items.Select(value => value.Operation).SequenceEqual(["rm", "rm-rf"]),
            "multi-delete must preserve order and distinguish directory deletion");

        var bytes = Encoding.UTF8.GetBytes("abc");
        var reply = new IndependentSftpRead("/tmp/files/same.txt", 0, 3, false, 3, 7, Convert.ToBase64String(bytes),
            "base64", true, Convert.ToHexStringLower(SHA256.HashData(bytes)));
        Check(reply.Text(reply.Path, entry) == "abc", "valid preview content must render");
        try
        {
            _ = (reply with { Sha256 = new string('0', 64) }).Text(reply.Path, entry);
            throw new InvalidOperationException("Independent files: mismatched preview hash was accepted");
        }
        catch (InvalidDataException) { }
    }
}
