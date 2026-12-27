using System.Collections.Concurrent;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Agent2SSHNative;

if (args.Length != 6) throw new ArgumentException("Usage: RegisteredFilesLive <package tools> <local source> <local destination> <peer SSH folder> <relay control origin> <peer SSH port>");
Console.OutputEncoding = System.Text.Encoding.UTF8;
using var ui = new SerialContext();
SynchronizationContext.SetSynchronizationContext(ui);
Task test = Verify(args);
_ = test.ContinueWith(_ => ui.Complete(), TaskScheduler.Default);
ui.Run();
test.GetAwaiter().GetResult();

static async Task Verify(string[] args)
{
    RegisteredFilesTests.Verify();
    RegisteredOperationsTests.Verify();
    Pass("pure binding, ordered batch, and client stream tests");
    string tools = args[0], input = args[1], output = args[2], remoteRoot = args[3];
    using var ct = new CancellationTokenSource(TimeSpan.FromMinutes(5));
    var token = ct.Token;
    using var source = await DaemonClient.Discover(tools, token, allowStart: false);
    var bound = await source.BindRegisteredFiles("b16-peer", token);
    var restricted = await source.BindRegisteredFiles("b16-limited", token);
    Check(!restricted.CanStream && restricted.Issue?.Contains("权限") == true, "restricted registration rejected before attachment");
    var target = bound.Select("b16-same-host");
    Check(bound.CanBatch && bound.CanStream && bound.CanCreateDirectories, "live capabilities and access");
    Check(target.Host.Port == int.Parse(args[5]), "same-named host was resolved on registered peer");
    using var browse = new RegisteredFilesLink(source, target);
    await browse.Open(token);
    var remote = await browse.List(remoteRoot, token);
    Check(remote.Entries.Any(entry => entry.Name == "w8-server-b.txt") &&
        remote.Entries.All(entry => entry.Name != "w8-server-a.txt"), "opened registered SSH file attachment");
    var planner = new RegisteredFilesPlanner(source, target, browse);
    var ssh = ManagedFileEndpoint.Remote(planner.Route);
    var queue = new RegisteredFilesQueue(() => source);
    var local = ManagedFileEndpoint.Local;
    string uploadName = "registered-directory";
    string uploadDirectory = Directory.CreateDirectory(Path.Combine(input, uploadName)).FullName;
    Directory.CreateDirectory(Path.Combine(uploadDirectory, "empty"));
    for (int index = 0; index < 3; index++)
        File.WriteAllBytes(Path.Combine(uploadDirectory, $"{index}.bin"), RandomNumberGenerator.GetBytes(660_000 + index));

    var upload = await Plan(local, input, [uploadName], ssh, remoteRoot);
    bool paused = false;
    Action pause = () =>
    {
        var first = queue.Runs.FirstOrDefault()?.Rows.FirstOrDefault();
        if (!paused && first is { State: ManagedFileState.Running, Bytes: > 0 })
        {
            first.PauseRequested = true;
            paused = true;
        }
    };
    queue.Changed += pause;
    queue.Start(source, upload, parallel: true);
    await Idle();
    queue.Changed -= pause;
    var uploadRun = queue.Runs[0];
    string UploadState() => string.Join("; ", uploadRun.Rows.Select(row => $"{row.File.RelativePath}={row.State}: {row.Message}"));
    Check(uploadRun.PeakCount == 3 && uploadRun.DirectoryCount == 2 && paused && uploadRun.Rows[0].State == ManagedFileState.Paused,
        $"directory creation, three overlapping file workers, and pause · {uploadRun.Message} · {UploadState()}");
    var reopened = queue.Runs[0];
    Check(ReferenceEquals(reopened, uploadRun), "queue state survives observer detach and reattach");
    queue.Resume(reopened, reopened.Rows[0]);
    await Idle();
    Check(reopened.Rows.All(row => row.State == ManagedFileState.Succeeded) && reopened.Rows[0].ResumedFrom == RegisteredFileTransfer.PageSize,
        "explicit resume from confirmed upload prefix · " + UploadState());
    string remoteDir = RegisteredFilesPath.Join(remoteRoot, uploadName);
    for (int index = 0; index < 3; index++)
    {
        string name = $"{index}.bin";
        Check(await browse.Fingerprint(RegisteredFilesPath.Join(remoteDir, name), token) == Hash(Path.Combine(uploadDirectory, name)),
            $"remote hash of uploaded file {index}");
    }

    var download = await Plan(ssh, remoteRoot, [uploadName], local, output);
    queue.Start(source, download, parallel: true);
    await Idle();
    var downloadRun = queue.Runs[0];
    Check(downloadRun.Rows.All(row => row.State == ManagedFileState.Succeeded), "all downloads complete · " +
        string.Join("; ", downloadRun.Rows.Select(row => row.Message)));
    Check(Directory.Exists(Path.Combine(output, uploadName, "empty")), "empty directory recreated locally");
    for (int index = 0; index < 3; index++)
    {
        string name = $"{index}.bin";
        Check(Hash(Path.Combine(output, uploadName, name)) == Hash(Path.Combine(uploadDirectory, name)), $"local download hash {index}");
    }

    var conflicts = await Preview(ssh, remoteRoot, [uploadName], local, output);
    Check(conflicts.Preview?.Conflicts.Length == 3 && conflicts.Preview.Conflicts.All(conflict => conflict.CanReplace),
        "same-name conflict preview requires explicit selection");
    var skipped = await ManagedFilePlanner.ConfirmAsync(planner, conflicts, new Dictionary<int, ManagedConflictChoice>(), token);
    Check(skipped.ItemCount == 0, "default conflict decision skips existing files");

    string cancelFirst = "registered-cancel-first.bin", cancelNext = "registered-cancel-next.bin";
    File.WriteAllBytes(Path.Combine(input, cancelFirst), RandomNumberGenerator.GetBytes(680_000));
    File.WriteAllBytes(Path.Combine(input, cancelNext), RandomNumberGenerator.GetBytes(8192));
    var cancelPlan = await Plan(local, input, [cancelFirst, cancelNext], ssh, remoteRoot);
    bool cancelled = false;
    Action cancelRemaining = () =>
    {
        if (cancelled || queue.Runs.FirstOrDefault() is not { } run || run.Plan != cancelPlan || run.Rows[0].Bytes == 0) return;
        cancelled = true;
        run.CancelRemaining();
    };
    queue.Changed += cancelRemaining;
    queue.Start(source, cancelPlan, parallel: false);
    await Idle();
    queue.Changed -= cancelRemaining;
    var cancelledRun = queue.Runs[0];
    Check(cancelledRun.PeakCount == 1 && cancelledRun.Rows[0].State == ManagedFileState.Paused &&
        cancelledRun.Rows[1].State == ManagedFileState.Cancelled, "cancellation pauses active file and skips queued file");
    Check((await browse.List(remoteRoot, token)).Entries.All(entry => entry.Name != cancelFirst && entry.Name != cancelNext),
        "cancelled files were not published");

    string[] paths = [RegisteredFilesPath.Join(remoteDir, "2.bin"), RegisteredFilesPath.Join(remoteDir, "0.bin")];
    var batch = RegisteredBatchRequest.Build(target, [(paths[0], "stat"), (paths[1], "checksum")], _ => false);
    queue.SubmitBatch(source, target, batch);
    await Idle();
    Check(queue.Batch?.Report is { Finished: true, Successful: 2 } report &&
        report.Results.Select(row => row.Operation).SequenceEqual(["stat", "file"]) &&
        queue.Batch.Request.Items.Select(row => row.Path).SequenceEqual(paths),
        "live registered ordered stat and checksum batch · " + queue.Batch?.Message);
    await queue.QueryBatch();
    Check(queue.Batch?.Report?.BatchId == batch.BatchId && !queue.HasUnknown, "GET rereads same ordered batch receipt");

    using var control = new HttpClient(new HttpClientHandler { UseProxy = false }) { BaseAddress = new Uri(args[4]) };
    var fault = new { op = "set", rules = new Dictionary<string, object>
        { ["/sftp/terminal/"] = new { mode = "drop", method = "POST", operation = "finish", times = 1 } } };
    using (var content = new StringContent(JsonSerializer.Serialize(fault), Encoding.UTF8, "application/json"))
    using (var response = await control.PostAsync("", content, token)) response.EnsureSuccessStatusCode();
    string uncertainName = "registered-lost-finish.bin";
    File.WriteAllBytes(Path.Combine(input, uncertainName), RandomNumberGenerator.GetBytes(2048));
    queue.Start(source, await Plan(local, input, [uncertainName], ssh, remoteRoot), parallel: false);
    await Idle();
    var uncertain = queue.Runs[0];
    Check(uncertain.HasUnknown && uncertain.Rows[0].State == ManagedFileState.Unknown,
        "lost publication reply leaves original write unconfirmed · " + uncertain.Rows[0].Message);
    await queue.Reconcile(uncertain, uncertain.Rows[0]);
    Check(!uncertain.HasUnknown && uncertain.Rows[0].State == ManagedFileState.Succeeded, "read-only reconciliation of original transfer");
    Check(await browse.Fingerprint(RegisteredFilesPath.Join(remoteRoot, uncertainName), token) == Hash(Path.Combine(input, uncertainName)),
        "reconciled remote file has exact bytes");

    File.WriteAllBytes(Path.Combine(input, uncertainName), RandomNumberGenerator.GetBytes(2049));
    var replacement = await Preview(local, input, [uncertainName], ssh, remoteRoot);
    Check(replacement.Preview!.Conflicts is [{ CanReplace: true }], "preview binds original upload destination digest");
    var confirmed = await ManagedFilePlanner.ConfirmAsync(planner, replacement,
        new Dictionary<int, ManagedConflictChoice> { [0] = ManagedConflictChoice.Replace }, token);
    queue.Start(source, RegisteredTransferPlan.From(target, confirmed, browse.HostKey), parallel: false);
    await Idle();
    Check(queue.Runs[0].Rows is [{ State: ManagedFileState.Succeeded }] &&
        await browse.Fingerprint(RegisteredFilesPath.Join(remoteRoot, uncertainName), token) == Hash(Path.Combine(input, uncertainName)),
        "explicit overwrite publishes bytes bound to confirmed destination");

    var stale = bound.Binding with { Registry = bound.Binding.Registry with { Revision = new string('0', 64) } };
    try
    {
        await source.BindRegisteredFiles("b16-peer", token, stale);
        throw new InvalidOperationException("Expired revision was accepted");
    }
    catch (DaemonInstanceChangedException) { Pass("expired registry revision cannot attach or publish"); }

    var drifted = target with { Route = target.Route with { Profiles = [target.Host with { Port = target.Host.Port + 1 }] } };
    try
    {
        await drifted.Check(source, token);
        throw new InvalidOperationException("Changed route was accepted");
    }
    catch (DaemonInstanceChangedException) { Pass("misbound same-name SSH route cannot attach or publish"); }

    async Task<ManagedFileBatchPlan> Preview(ManagedFileEndpoint from, string dir, string[] names, ManagedFileEndpoint to, string dest)
    {
        var listing = from.IsRemote ? await browse.List(dir, token) : WindowsTerminalFiles.List(dir);
        return await ManagedFilePlanner.BuildAsync(planner, new(from, listing.Path,
            names.Select(name => listing.Entries.Single(entry => entry.Name == name)).ToArray(),
            target.Binding.Peer.InstanceId!.Value, source.IdentityKey), to, dest, token);
    }

    async Task<RegisteredTransferPlan> Plan(ManagedFileEndpoint from, string dir, string[] names, ManagedFileEndpoint to, string dest)
    {
        var preview = await Preview(from, dir, names, to, dest);
        return RegisteredTransferPlan.From(target, await ManagedFilePlanner.ConfirmAsync(planner, preview,
            new Dictionary<int, ManagedConflictChoice>(), token), browse.HostKey);
    }

    async Task Idle()
    {
        while (queue.Busy) await Task.Delay(50, token);
    }
}

static void Pass(string message) => Console.WriteLine("PASS " + message);
static void Check(bool condition, string message)
{
    if (!condition) throw new InvalidOperationException(message);
    Pass(message);
}

static string Hash(string path)
{
    using var file = File.OpenRead(path);
    return Convert.ToHexStringLower(SHA256.HashData(file));
}

sealed class SerialContext : SynchronizationContext, IDisposable
{
    private readonly BlockingCollection<(SendOrPostCallback Callback, object? State)> callbacks = new();
    public override void Post(SendOrPostCallback callback, object? state) => callbacks.Add((callback, state));
    internal void Complete() => callbacks.CompleteAdding();
    internal void Run()
    {
        foreach (var item in callbacks.GetConsumingEnumerable()) item.Callback(item.State);
    }
    public void Dispose() => callbacks.Dispose();
}
