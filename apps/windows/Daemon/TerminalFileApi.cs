using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record TerminalFileEntry(string Name, string Kind, ulong? Size, long? ModifiedUnix, bool Hidden = false)
{
    internal bool Directory => Kind == "directory";
    internal bool Regular => Kind == "regular";
    internal bool Transferable => Directory || Regular;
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

internal sealed record TerminalFileRequest(string Operation, string Path,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? To = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Directory = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Recursive = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? LocalPath = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Guid? TransferId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Replace = null);

internal sealed record TerminalFileResult(bool Ok, ulong? Bytes);
internal sealed record TerminalFileProgress(ulong Bytes, ulong? Total);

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

    internal async Task Run(TerminalFileRequest request, CancellationToken ct)
    {
        var result = await daemon.TerminalFiles<TerminalFileResult>(Route, request, ct).ConfigureAwait(false);
        if (!result.Ok) throw new ManagementResultUnknownException(new InvalidDataException("daemon 未确认文件操作"));
    }

    internal Task<TerminalFileProgress> Progress(Guid id, CancellationToken ct) =>
        daemon.GetTerminalProgress(TransferRoute(id), ct);

    internal async Task Cancel(Guid id, CancellationToken ct)
    {
        var result = await daemon.TerminalFiles<TerminalFileResult>(TransferRoute(id), null, ct).ConfigureAwait(false);
        if (!result.Ok) throw new ManagementResultUnknownException(new InvalidDataException("daemon 未确认已请求取消"));
    }
}

internal sealed partial class DaemonClient
{
    internal Task<T> TerminalFiles<T>(string path, TerminalFileRequest? request, CancellationToken ct, bool readOnly = false) =>
        Manage<T>(HttpMethod.Post, path, request, ct, readOnly, filesHttp);

    internal Task<TerminalFileProgress> GetTerminalProgress(string path, CancellationToken ct) =>
        ReadReview<TerminalFileProgress>(path, ct);
}
