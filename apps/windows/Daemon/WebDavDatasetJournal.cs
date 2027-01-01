using System;
using System.IO;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record DatasetJournalEntry(Guid OperationId, Guid? PlanId, string Service, string Target, bool Undo);

// Only the operation ID and hashes of the selected service and target survive the UI process.
internal sealed class DatasetJournal(string directory, string service = "local")
{
    private string PendingPath => Path.Combine(directory, $"windows-webdav-v2-{DatasetModel.Fingerprint(service)}.json");
    private string LastAppliedPath => PendingPath + ".applied";

    internal DatasetJournalEntry? Read() => Read(PendingPath);

    // Automatic and manual sync share the same journal. Exit protection
    // must report a pending operation once, even after a client restart.
    internal bool HasUnresolvedOperation()
    {
        try { return Read() != null; }
        catch (Exception error) when (error is InvalidDataException or IOException or UnauthorizedAccessException)
        {
            return true;
        }
    }

    internal Guid? LastApplied(DatasetRoute route, DatasetTarget target) => Read(LastAppliedPath) is { Undo: false } entry &&
        entry.Service == route.ServiceBinding && entry.Target == target.Fingerprint ? entry.OperationId : null;

    private static DatasetJournalEntry? Read(string path)
    {
        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
            var entry = JsonSerializer.Deserialize<DatasetJournalEntry>(stream);
            if (entry is not { OperationId: var operation, Service.Length: 64, Target.Length: 64 } ||
                operation == Guid.Empty || entry.Undo == entry.PlanId.HasValue || entry.PlanId == Guid.Empty)
                throw new InvalidDataException("WebDAV V2 操作记录无效。");
            return entry;
        }
        catch (FileNotFoundException) { return null; }
        catch (JsonException error) { throw new InvalidDataException("WebDAV V2 操作记录无效。", error); }
    }

    private FileStream Lock() => new(PendingPath + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);

    private static void Save(string path, DatasetJournalEntry entry, bool overwrite = false)
    {
        string temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                JsonSerializer.Serialize(stream, entry);
                stream.Flush(flushToDisk: true);
            }
            File.Move(temporary, path, overwrite);
        }
        finally { File.Delete(temporary); }
    }

    internal async Task<DatasetReceipt> Apply(DaemonClient client, DatasetRoute route, DatasetTarget target,
        DatasetApply request, CancellationToken ct)
    {
        using var lease = Lock();
        var entry = Begin(route, target, request.OperationId, request.PlanId, undo: false);
        int sent = 0;
        DatasetReceipt receipt;
        try
        {
            receipt = await client.ApplyDataset(route, request, () => { ct.ThrowIfCancellationRequested(); Interlocked.Exchange(ref sent, 1); }, ct);
            receipt.Check(entry);
        }
        catch (Exception error)
        {
            if (Volatile.Read(ref sent) == 0 || DatasetModel.DefinitiveFailure(error)) File.Delete(PendingPath);
            throw;
        }
        Resolve(entry, receipt);
        return receipt;
    }

    internal async Task<DatasetReceipt> Lookup(DaemonClient client, DatasetRoute route, DatasetTarget target,
        Guid operation, CancellationToken ct)
    {
        using var lease = Lock();
        var pending = Read();
        if (pending != null) Check(pending, route, target, operation, undo: false);
        var receipt = await client.ReadDatasetOperation(route, operation, ct);
        if (receipt.OperationId != operation || receipt.Remote == null || receipt.Remaining == null)
            throw new InvalidDataException("WebDAV V2 操作回执与回查 ID 不匹配。");
        if (pending != null)
        {
            receipt.Check(pending);
            Resolve(pending, receipt);
        }
        return receipt;
    }

    internal void AcknowledgeNotFound(DatasetRoute route, DatasetTarget target, Guid operation)
    {
        using var lease = Lock();
        if (Read() is not { } pending) return;
        Check(pending, route, target, operation, undo: false);
        File.Delete(PendingPath);
    }

    internal async Task<DatasetUndo> Undo(DaemonClient client, DatasetRoute route, DatasetTarget target,
        Guid operation, CancellationToken ct, bool retry)
    {
        using var lease = Lock();
        if (retry)
        {
            if (Read() is not { } pending) throw new InvalidOperationException("没有待回查的撤销操作。");
            Check(pending, route, target, operation, undo: true);
        }
        else Begin(route, target, operation, null, undo: true);
        int sent = 0;
        DatasetUndo result;
        try
        {
            result = await client.UndoDataset(route, new(target, operation),
                () => { ct.ThrowIfCancellationRequested(); Interlocked.Exchange(ref sent, 1); }, ct);
            if (!result.Undone || result.OperationId != operation)
                throw new InvalidDataException("WebDAV V2 撤销回执无法核对。");
        }
        catch (Exception error)
        {
            if (!retry && (Volatile.Read(ref sent) == 0 || DatasetModel.DefinitiveFailure(error))) File.Delete(PendingPath);
            throw;
        }
        if (LastApplied(route, target) == operation) File.Delete(LastAppliedPath);
        File.Delete(PendingPath);
        return result;
    }

    private void Resolve(DatasetJournalEntry entry, DatasetReceipt receipt)
    {
        if (!receipt.Terminal) return;
        if (receipt.Applied) Save(LastAppliedPath, entry, overwrite: true);
        File.Delete(PendingPath);
    }

    private DatasetJournalEntry Begin(DatasetRoute route, DatasetTarget target, Guid operation, Guid? plan, bool undo)
    {
        if (Read() != null) throw new InvalidOperationException("请先回查上次 WebDAV V2 操作。");
        var entry = new DatasetJournalEntry(operation, plan, route.ServiceBinding, target.Fingerprint, undo);
        Save(PendingPath, entry);
        return entry;
    }

    private static void Check(DatasetJournalEntry entry, DatasetRoute route, DatasetTarget target, Guid operation, bool undo)
    {
        if (entry.Service != route.ServiceBinding || entry.Target != target.Fingerprint ||
            entry.OperationId != operation || entry.Undo != undo)
            throw new InvalidOperationException("操作属于其他服务或目标。请切回提交时的配置后回查。");
    }
}
