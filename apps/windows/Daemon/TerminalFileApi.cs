using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record TerminalFileEntry(string Name, string Kind, ulong? Size, long? ModifiedUnix, bool Hidden = false)
{
    internal bool Directory => Kind == "directory";
    internal bool Regular => Kind == "regular";
    internal bool Transferable => Directory || Regular;
    [JsonIgnore]
    public string FileGlyph => Kind switch
    {
        "directory" => "\uE8B7",
        "symlink" => "\uE71B",
        _ => "\uE8A5"
    };
    public string ModifiedDisplay
    {
        get
        {
            if (ModifiedUnix is not long unix || unix < -62135596800L || unix > 253402300799L) return "—";
            return DateTimeOffset.FromUnixTimeSeconds(unix).ToLocalTime().ToString("yyyy-MM-dd HH:mm");
        }
    }
    public string Detail => Kind switch
    {
        "directory" => "目录",
        "symlink" => "链接",
        "regular" when Size is ulong size => size < 1024 ? $"{size} B" :
            size < 1024 * 1024 ? $"{size / 1024.0:N1} KiB" : $"{size / (1024.0 * 1024):N1} MiB",
        _ => "—"
    };
}

internal sealed record TerminalFileListing(string Path, TerminalFileEntry[] Entries);

internal sealed record DirectoryCopyVersion(ulong? Size, double? ModifiedUnix);
internal sealed record DirectoryCopyCondition(DirectoryCopyVersion? Source = null, string? OverwriteHash = null);

internal sealed record TerminalFileRequest(string Operation, string Path,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? To = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Directory = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Recursive = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? LocalPath = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Guid? TransferId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Replace = null,
    // PA02: `read` returns the file's text; PA03: `resume` continues an interrupted transfer.
    // Both fields are only sent when the daemon declares the matching capability, because an
    // older daemon answers 422 for an operation or field it does not know.
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? MaxBytes = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Resume = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] DirectoryCopyCondition? DirectoryCopy = null);

/// <summary>
/// The read result. `Content` is present only when the daemon could return text; a binary file or
/// one over the size limit answers with metadata instead, which is why the fields are optional.
/// </summary>
internal sealed record TerminalFileResult(bool Ok, ulong? Bytes,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Content = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ulong? Size = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Truncated = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Encoding = null,
    // PA03: the offset the daemon actually resumed from. Zero means the transfer started at the
    // beginning, so it must never be reported as a continuation.
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ulong? ResumedFrom = null);
internal sealed record TerminalDirectoryFingerprint(bool Ok, string? Sha256);
internal sealed record TerminalFileProgress(ulong Bytes, ulong? Total, ulong? ResumedFrom = null);

/// <summary>Read-only reconciliation for an interrupted request whose reply was lost. A null
/// transfer with null previous status and Unavailable=false means the daemon has no record of
/// the id; Unavailable=true means the old daemon has no status route to ask.</summary>
internal sealed record TerminalTransferLookup(ManagedTransfer? Transfer, string? PreviousStatus, bool Unavailable);

internal sealed class TerminalFileRateLimitException(int seconds, string message)
    : HttpRequestException(message, null, HttpStatusCode.TooManyRequests)
{
    internal int Seconds { get; } = seconds;
}

// Immutable binding for the whole operation or batch, including progress and cancellation.
internal sealed class TerminalFileApi(DaemonClient daemon, Guid terminal)
{
    private string Route => $"sftp/terminal/{terminal:D}";
    private string TransferRoute(Guid transfer) => $"{Route}/transfers/{transfer:D}";

    internal Task<TerminalFileListing> List(string path, CancellationToken ct) =>
        daemon.TerminalFiles<TerminalFileListing>(Route, new TerminalFileRequest("list", path), ct, readOnly: true);

    /// <summary>
    /// PA02 read-only preview. `maxBytes` bounds the text; a larger file, a binary file or a
    /// non-regular path comes back as metadata rather than content, so the caller never renders
    /// a partial or garbled file as if it were the whole thing.
    /// </summary>
    internal Task<TerminalFilePreview> Read(string path, int maxBytes, CancellationToken ct) =>
        daemon.TerminalFiles<TerminalFilePreview>(Route,
            new TerminalFileRequest("read", path, MaxBytes: maxBytes), ct, readOnly: true);

    internal async Task<string> DirectoryFingerprint(string path, CancellationToken ct)
    {
        var result = await daemon.TerminalFiles<TerminalDirectoryFingerprint>(Route,
            new TerminalFileRequest("directory_fingerprint", path), ct, readOnly: true).ConfigureAwait(false);
        return result is { Ok: true, Sha256: { Length: 64 } hash } ? hash :
            throw new InvalidDataException($"无法核对目标文件 · {path}");
    }

    internal async Task<TerminalFileResult> Run(TerminalFileRequest request, CancellationToken ct)
    {
        var result = await daemon.TerminalFiles<TerminalFileResult>(Route, request, ct).ConfigureAwait(false);
        if (!result.Ok) throw new ManagementResultUnknownException(new InvalidDataException("daemon 未确认文件操作"));
        return result;
    }

    internal Task<TerminalFileProgress> Progress(Guid id, CancellationToken ct) =>
        daemon.GetTerminalProgress(TransferRoute(id), ct);

    internal async Task Cancel(Guid id, CancellationToken ct)
    {
        var result = await daemon.TerminalFiles<TerminalFileResult>(TransferRoute(id), null, ct).ConfigureAwait(false);
        if (!result.Ok) throw new ManagementResultUnknownException(new InvalidDataException("daemon 未确认已请求取消"));
    }

    /// <summary>Looks up the daemon's record or durable receipt for a transfer id without
    /// sending any write. Only read by the explicit "check result" action.</summary>
    internal async Task<TerminalTransferLookup> LookupTransfer(Guid id, CancellationToken ct)
    {
        if (!daemon.Supports("sftp.managed_transfers") && !daemon.Supports("sftp.transfer_receipts"))
            return new(null, null, true);
        try
        {
            var transfer = await daemon.TransferStatus(id, ct).ConfigureAwait(false);
            return new(transfer, null, false);
        }
        catch (DaemonApiException error) when (error.Code == "transfer_result_unavailable")
        {
            string? previous = null;
            if (error.Details is { ValueKind: JsonValueKind.Object } details &&
                details.TryGetProperty("previous_status", out var status) &&
                status.ValueKind == JsonValueKind.String)
                previous = status.GetString();
            return new(null, previous, false);
        }
        catch (DaemonApiException error) when (error.StatusCode is HttpStatusCode.NotFound or HttpStatusCode.MethodNotAllowed)
        {
            return new(null, null, true);
        }
        catch (Exception error) when (error is JsonException or InvalidDataException)
        {
            return new(null, null, true);
        }
    }
}

internal sealed partial class DaemonClient
{
    internal Task<T> TerminalFiles<T>(string path, TerminalFileRequest? request, CancellationToken ct, bool readOnly = false) =>
        Manage<T>(HttpMethod.Post, path, request, ct, readOnly, filesHttp);

    internal Task<TerminalFileProgress> GetTerminalProgress(string path, CancellationToken ct) =>
        ReadReview<TerminalFileProgress>(path, ct);
}
