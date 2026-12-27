using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Text.Json;

namespace Agent2SSHNative;

internal static class RegisteredFilesTests
{
    internal static void Verify()
    {
        string[] files = ["sftp.browser.attach", "sftp.terminal.client_stream", "sftp.terminal.client_stream_recovery",
            "sftp.terminal.client_directory"];
        var local = new MonitorHealth(true, "0.6.0", 1, "broker", Guid.NewGuid(), 1, null, null, null, ["remote.workflow", .. files]);
        var peer = local with { InstanceId = Guid.NewGuid(), ConfigDir = "registered", Pid = 2,
            Capabilities = ["sftp.batch.bound_route", "sftp.batch.stop_on_error"] };
        var binding = new RegisteredConnectionBinding("peer #1", new(new string('a', 64), [new("peer #1")]), local, peer, true);
        var host = new HostEntry("same", "peer-address", Port: 2201);
        var route = new ExpectedExecRoute([host], []);
        var inventory = new RegisteredFilesInventory(RegisteredConnectionSnapshot.Create(binding, [host], [route], null),
            true, true, true, files);
        var target = inventory.Select("same");
        Check(target.Host.Port == 2201 && binding.Prefix.StartsWith("remote-workflow/peer%20%231/"), "escaped alias and bound SSH route");
        Check(inventory.CanBatch && inventory.CanStream && inventory.CanCreateDirectories, "capability gates");
        Check(!(inventory with { Files = false }).CanStream && (inventory with { Files = false }).Issue!.Contains("权限"), "scope gate");
        Check(!(inventory with { Extensions = ["sftp.browser.attach"] }).CanStream, "old peer blocks streaming");
        Refused(() => inventory.Select("local"));
        Refused(() => inventory.Select("unknown"));
        Check(!binding.SameTarget(binding with { Registry = binding.Registry with { Revision = new string('b', 64) } }), "stale registry");
        Check(!binding.SameTarget(binding with { Peer = peer with { InstanceId = Guid.NewGuid() } }), "stale peer");
        Check(!RegisteredConnectionOperation.SameRoute(route, route with { Profiles = [host with { Port = 2202 }] }), "same alias changed route");

        var prefill = RegisteredFilesPrefill.Parse("ssh_sftp_batch", """
            {"host":"same","items":[{"path":"/src/z.txt","operation":"rm"},{"path":"/src/a.bin","operation":"write"}]}
            """);
        Check(prefill.Host == "same" && prefill.Directory == "/src" && prefill.Paths.SequenceEqual(["/src/z.txt", "/src/a.bin"]),
            "prefill preserves order and takes paths only");
        Refused(() => RegisteredFilesPrefill.Parse("ssh_sftp_batch", """{"host":"same","items":[{"host":"other","path":"/src/z"}]}"""));
        Refused(() => RegisteredFilesPrefill.Parse("ssh_sftp_download", """{"host":"same","path":"C:\\data\\z"}"""));
        var open = RegisteredFilesPrefill.Parse("ssh_sftp_ls", """{"host":"same","path":"/home/user"}""");
        Check(open.Host == "same" && open.Paths.Length == 0 && open.Directory == "/home/user", "file panel terminal entry");
        var download = RegisteredFilesPrefill.Parse("ssh_sftp_download", """{"host":"same","remote_path":"/src/z.bin"}""");
        Check(download.TransferNavigation && download.Directory == "/src" && download.Paths is ["/src/z.bin"], "download locates the SSH file pane");
        var upload = RegisteredFilesPrefill.Parse("ssh_sftp_upload", """{"host":"same","remote_path":"/out/"}""");
        Check(upload.TransferNavigation && upload.Directory == "/out" && upload.Paths.Length == 0, "upload can locate a target directory");

        var request = RegisteredBatchRequest.Build(target, prefill.Paths, "stat", _ => false);
        Check(request.Items.All(item => item.Operation == "stat" && item.Host == "same"), "batch defaults to properties");
        var rows = request.Items.Select((item, index) => new SftpBatchRow
            { Id = item.Id, Host = item.Host, Operation = item.Operation, Ok = true, Index = index }).ToArray();
        SftpBatchReport receipt = new() { BatchId = request.BatchId, Finished = true, Total = 2, Completed = 2, Successful = 2, Results = rows };
        Check(request.Matches(receipt), "ordered receipt accepted");
        Check(!request.Matches(receipt with { Results = rows.Reverse().ToArray() }), "reordered receipt refused");
        Check(!request.Matches(receipt with { BatchId = Guid.NewGuid() }), "another receipt refused");

        var stream = new RegisteredStreamRequest("begin", Guid.NewGuid(), Direction: "upload", Path: "/src/z", Replace: false,
            Size: 10, ExpectedRoute: DaemonClient.PublicConnectionRoute(route), DirectoryPlan: new(null));
        var wire = JsonSerializer.SerializeToElement(stream, DaemonClient.ReviewJson);
        Check(!wire.TryGetProperty("local_path", out _) && wire.GetProperty("path").GetString() == "/src/z", "wire contains SSH path only");
        Check(wire.GetProperty("recoverable").GetBoolean(), "recovery requested");
        string encoded = JsonSerializer.Serialize(new RegisteredStreamRequest("upload_chunk", Guid.NewGuid(),
            Offset: 0, ContentBase64: new([0xfb, 0xef, 0xbe])), DaemonClient.ReviewJson);
        Check(encoded.Contains("\"++++\""), "base64 page stays bounded even when it contains only plus signs");
        var reply = new RegisteredStreamReply(true, "staged", 5, 10, 0, true, null, null, null, null);
        Check(reply.Check(10) == reply, "bounded stream receipt");
        Refused(() => (reply with { Status = "finished" }).Check(10));
        Refused(() => (reply with { Recoverable = false }).Check(10));
        Check(RegisteredFilesError.Uncertain(new DaemonApiException("response lost", HttpStatusCode.BadGateway)), "unknown write reply");
        Check(!RegisteredFilesError.Uncertain(new DaemonApiException("denied", HttpStatusCode.Forbidden)), "known refusal");
    }

    private static void Refused(Action action)
    {
        try { action(); }
        catch (Exception error) when (error is IOException or InvalidDataException) { return; }
        throw new InvalidOperationException("Registered files expected a refusal");
    }

    private static void Check(bool result, string message)
    {
        if (!result) throw new InvalidOperationException("Registered files: " + message);
    }
}
