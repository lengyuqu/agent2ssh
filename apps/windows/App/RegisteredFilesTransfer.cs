using System;
using System.IO;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed class RegisteredFileTransfer(RegisteredTransferFile file)
{
    internal const int PageSize = 512 * 1024;
    internal RegisteredTransferFile File { get; } = file;
    internal ManagedFileState State { get; set; } = ManagedFileState.Waiting;
    internal ulong Bytes { get; private set; }
    internal ulong ResumedFrom { get; private set; }
    internal string? Message { get; private set; }
    internal bool PauseRequested { get; set; }
    private string? staging;
    private bool began;
    private bool sentWithoutReceipt;
    private string? localPrefix;
    private ulong localOffset;

    internal async Task Run(DaemonClient source, RegisteredTransferPlan plan, Action changed, CancellationToken ct)
    {
        State = ManagedFileState.Running;
        Message = null;
        changed();
        try
        {
            using var link = await Connect(source, plan, ct);
            if (PauseRequested && !began)
            {
                State = ManagedFileState.Paused;
                return;
            }

            using var local = OpenLocal();
            using var digest = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            var reply = began ? await Resume(link, local, ct) : await Begin(link, plan.Target, ct);
            ulong offset = File.Upload ? reply.Bytes : localOffset;
            await HashPrefix(local, offset, digest, ct);
            if (File.Upload && reply.Sha256 != CurrentHash(digest)) throw InvalidReceipt();
            Bytes = offset;
            changed();

            if (reply.Status != "finished")
            {
                var buffer = new byte[PageSize];
                while (offset < File.Size && !PauseRequested)
                {
                    int count = (int)Math.Min((ulong)buffer.Length, File.Size - offset);
                    if (File.Upload) await Upload(link, local, digest, buffer.AsMemory(0, count), offset, ct);
                    else await Download(link, local, digest, count, offset, ct);
                    offset += (ulong)count;
                    Bytes = offset;
                    changed();
                }
                if (PauseRequested)
                {
                    var pause = await Send(link, new("pause", File.Id), ct);
                    if (pause.Status != "paused" || pause.Bytes != offset) throw InvalidReceipt();
                    State = ManagedFileState.Paused;
                    return;
                }

                if (File.Upload && LocalVersion() != File.Condition.Source)
                    throw DirectoryMergePlan.Changed(File.LocalPath);
                var finish = await Send(link, new("finish", File.Id, Sha256: CurrentHash(digest)), ct);
                if (finish.Status != "finished" || finish.Sha256 != CurrentHash(digest)) throw InvalidReceipt();
            }

            if (!File.Upload)
            {
                local.Flush(flushToDisk: true);
                local.Dispose();
                await PublishDownload(ct);
            }
            State = ManagedFileState.Succeeded;
        }
        catch (Exception error)
        {
            State = sentWithoutReceipt || (began && error is InvalidDataException) ? ManagedFileState.Unknown : ManagedFileState.Failed;
            Message = RegisteredFilesError.Describe(error);
            if (State == ManagedFileState.Failed) DiscardStage();
        }
        finally { changed(); }
    }

    internal async Task Reconcile(DaemonClient source, RegisteredTransferPlan plan, Action changed, CancellationToken ct)
    {
        try
        {
            using var link = await Connect(source, plan, ct);
            var receipt = (await link.Stream(new("status", File.Id), ct)).Check(File.Size);
            var verified = (await link.Stream(new("verify", File.Id), ct)).Check(File.Size);
            if (verified.Status == "unconfirmed" || (receipt.Status == "finished" && verified.Status != "finished"))
                throw InvalidReceipt();
            if (verified.Status == "finished" && !File.Upload)
            {
                if (localOffset != File.Size || verified.Sha256 != localPrefix) throw InvalidReceipt();
                // The reply can confirm the remote read. Publishing locally requires a separate
                // explicit Resume, which checks the original local destination again.
                State = ManagedFileState.Paused;
            }
            else State = verified.Status == "finished" ? ManagedFileState.Succeeded : ManagedFileState.Paused;
            began = true;
            sentWithoutReceipt = false;
            Bytes = File.Upload ? verified.Bytes : localOffset;
            Message = State == ManagedFileState.Paused ? "已核对原传输回执，可继续。" : "已核对完成回执。";
        }
        catch (Exception error) { Message = RegisteredFilesError.Describe(error); }
        finally { changed(); }
    }

    private async Task<RegisteredFilesLink> Connect(DaemonClient source, RegisteredTransferPlan plan, CancellationToken ct)
    {
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budget.CancelAfter(TimeSpan.FromSeconds(40));
        var link = new RegisteredFilesLink(source, plan.Target);
        try
        {
            await plan.Target.Check(source, budget.Token);
            await link.Open(budget.Token);
            if (link.HostKey != plan.HostKey) throw new IOException("SSH 主机密钥与预览不一致。");
            var parent = RegisteredFilesPath.Parent(File.RemotePath);
            if ((await link.List(parent, budget.Token)).Path != parent)
                throw new IOException("远端文件的上级目录已变化。");
            return link;
        }
        catch { link.Dispose(); throw; }
    }

    private async Task<RegisteredStreamReply> Begin(RegisteredFilesLink link, RegisteredFilesTarget target, CancellationToken ct)
    {
        var reply = await Send(link, new("begin", File.Id, Direction: File.Upload ? "upload" : "download",
            Path: File.RemotePath, Replace: File.Upload && File.Replace, Size: File.Upload ? File.Size : null,
            ExpectedRoute: DaemonClient.PublicConnectionRoute(target.Route),
            ExpectedVersion: File.Upload ? File.Condition.Destination : File.Condition.Source,
            DirectoryPlan: File.Upload ? new(File.Condition.OverwriteHash) : null), ct);
        began = true;
        if (reply.Status != "staged" || reply.Bytes != 0) throw InvalidReceipt();
        return reply;
    }

    private async Task<RegisteredStreamReply> Resume(RegisteredFilesLink link, FileStream local, CancellationToken ct)
    {
        var receipt = (await link.Stream(new("status", File.Id), ct)).Check(File.Size);
        if (receipt.Status == "unconfirmed") throw InvalidReceipt();
        ulong offset = File.Upload ? receipt.Bytes : localOffset;
        using var prefix = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        await HashPrefix(local, offset, prefix, ct);
        var sha = CurrentHash(prefix);
        if (File.Upload && sha != receipt.Sha256 || !File.Upload && localPrefix != null && sha != localPrefix)
            throw new IOException("本机文件或暂存前缀已变化。");
        if (receipt.Status == "finished")
        {
            if (offset != File.Size || sha != receipt.Sha256) throw InvalidReceipt();
            return receipt;
        }
        var recovered = await Send(link, new("recover", File.Id, Offset: offset, Sha256: sha), ct);
        if (recovered.Status != "staged" || recovered.ResumedFrom != recovered.Bytes ||
            (File.Upload ? recovered.Bytes < offset : recovered.Bytes != offset)) throw InvalidReceipt();
        ResumedFrom = File.Upload ? recovered.Bytes : offset;
        return recovered;
    }

    private async Task Upload(RegisteredFilesLink link, FileStream local, IncrementalHash digest, Memory<byte> buffer,
        ulong offset, CancellationToken ct)
    {
        await local.ReadExactlyAsync(buffer, ct);
        digest.AppendData(buffer.Span);
        var ack = await Send(link, new("upload_chunk", File.Id, Offset: offset, ContentBase64: new(buffer.Span)), ct);
        if (ack.Status != "staged" || ack.Bytes != offset + (ulong)buffer.Length || ack.Sha256 != CurrentHash(digest))
            throw InvalidReceipt();
    }

    private async Task Download(RegisteredFilesLink link, FileStream local, IncrementalHash digest, int count,
        ulong offset, CancellationToken ct)
    {
        var page = await Send(link, new("download_chunk", File.Id, Offset: offset), ct);
        ulong next = offset + (ulong)count;
        if (page.Status != "staged" || page.Offset != offset || page.NextOffset != next || page.Bytes != next ||
            page.ContentBase64 is not { } encoded || encoded.Length != (count + 2) / 3 * 4)
            throw InvalidReceipt();
        var bytes = new byte[count];
        if (!Convert.TryFromBase64String(encoded, bytes, out int length) || length != count ||
            Convert.ToHexStringLower(SHA256.HashData(bytes)) != page.Sha256) throw InvalidReceipt();
        await local.WriteAsync(bytes.AsMemory(), ct);
        await local.FlushAsync(ct);
        digest.AppendData(bytes);
        localPrefix = CurrentHash(digest);
        localOffset = next;
    }

    private async Task<RegisteredStreamReply> Send(RegisteredFilesLink link, RegisteredStreamRequest request, CancellationToken ct)
    {
        bool sent = false;
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budget.CancelAfter(TimeSpan.FromSeconds(request.Operation is "begin" or "recover" or "finish" ? 300 : 60));
        try { return (await link.Stream(request, budget.Token, () => sent = true)).Check(File.Size); }
        catch (Exception error)
        {
            sentWithoutReceipt |= sent && RegisteredFilesError.Uncertain(error);
            throw;
        }
    }

    private FileStream OpenLocal()
    {
        string parent = Path.GetDirectoryName(File.LocalPath)!;
        DirectoryMergeLocal.RequireDirectory(parent);
        if (File.Upload)
        {
            if (LocalVersion() != File.Condition.Source) throw DirectoryMergePlan.Changed(File.LocalPath);
            var input = new FileStream(File.LocalPath, FileMode.Open, FileAccess.Read, FileShare.Read, PageSize, FileOptions.Asynchronous);
            if ((ulong)input.Length == File.Size && LocalVersion() == File.Condition.Source) return input;
            input.Dispose();
            throw DirectoryMergePlan.Changed(File.LocalPath);
        }
        if (staging == null)
        {
            string path = Path.Combine(parent, $".agent2ssh-{File.Id:N}.part");
            var output = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.Read, PageSize, FileOptions.Asynchronous);
            staging = path;
            localPrefix = Convert.ToHexStringLower(SHA256.HashData([]));
            return output;
        }
        if (DirectoryMergeLocal.Version(staging).Size != localOffset) throw DirectoryMergePlan.Changed(staging);
        return new(staging, FileMode.Open, FileAccess.ReadWrite, FileShare.Read, PageSize, FileOptions.Asynchronous);
    }

    private ManagedFileVersion LocalVersion()
    {
        var version = DirectoryMergeLocal.Version(File.LocalPath);
        return new(version.Size, version.ModifiedUnix);
    }

    private async Task PublishDownload(CancellationToken ct)
    {
        string stage = staging ?? throw InvalidReceipt();
        string destination = File.LocalPath;
        await Task.Run(() =>
        {
            ct.ThrowIfCancellationRequested();
            if (DirectoryMergeLocal.Fingerprint(stage) != localPrefix)
                throw DirectoryMergePlan.Changed(stage);
            if (File.Replace && (LocalVersion() != File.Condition.Destination ||
                DirectoryMergeLocal.Fingerprint(destination) != File.Condition.OverwriteHash))
                throw DirectoryMergePlan.Changed(destination);
            System.IO.File.Move(stage, destination, File.Replace);
        }, ct);
        staging = null;
    }

    internal void DiscardStage()
    {
        if (staging is not { } path) return;
        try
        {
            DirectoryMergeLocal.RequireDirectory(Path.GetDirectoryName(path)!);
            System.IO.File.Delete(path);
            staging = null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        { Message = $"{Message} · 暂存文件需要清理：{path}"; }
    }

    private static async Task HashPrefix(FileStream file, ulong size, IncrementalHash digest, CancellationToken ct)
    {
        file.Position = 0;
        var buffer = new byte[PageSize];
        while (size > 0)
        {
            int count = (int)Math.Min((ulong)buffer.Length, size);
            await file.ReadExactlyAsync(buffer.AsMemory(0, count), ct);
            digest.AppendData(buffer.AsSpan(0, count));
            size -= (ulong)count;
        }
    }

    private static string CurrentHash(IncrementalHash hash) => Convert.ToHexStringLower(hash.GetCurrentHash());
    private static InvalidDataException InvalidReceipt() => new("分块传输回执不完整或摘要不匹配，请核对原传输。");
}
