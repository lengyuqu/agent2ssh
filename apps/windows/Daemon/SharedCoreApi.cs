using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>Daemon-owned background SSH task (`/tasks`). The task_id is qualified by the daemon
/// instance and is the only handle used to read output, result or request stop.</summary>
internal sealed record ExecTaskStatus
{
    public string TaskId { get; init; } = "";
    public string Host { get; init; } = "";
    public string Source { get; init; } = "";
    public string Command { get; init; } = "";
    public string? RequestId { get; init; }
    public string? BatchRequestId { get; init; }
    public DateTimeOffset? CreatedAt { get; init; }
    public bool? Created { get; init; }
    public string Status { get; init; } = "";
    public bool Finished { get; init; }
    public bool Dispatched { get; init; }
    public bool OutcomeUnknown { get; init; }
    public ulong StdoutBytes { get; init; }
    public ulong StderrBytes { get; init; }

    [JsonIgnore]
    public string StatusTitle => SharedCoreModel.TaskStatusTitle(Status);
}

internal sealed record ExecTaskList
{
    public ExecTaskStatus[] Tasks { get; init; } = [];
}

internal sealed record ExecBatchLookupRow
{
    public string Host { get; init; } = "";
    public string State { get; init; } = "";
    public string? TaskId { get; init; }
    public ExecTaskStatus? Task { get; init; }
}

internal sealed record ExecBatchLookup
{
    public string RequestId { get; init; } = "";
    public ExecBatchLookupRow[] Results { get; init; } = [];
    public string? Notice { get; init; }
}

internal sealed record ExecTaskOutputPage
{
    public ulong RequestedOffset { get; init; }
    public ulong Offset { get; init; }
    public ulong NextOffset { get; init; }
    public ulong RetainedFrom { get; init; }
    public ulong TotalBytes { get; init; }
    public bool Gap { get; init; }
    public bool Truncated { get; init; }
    public bool HasMore { get; init; }
    public string ContentBase64 { get; init; } = "";
    public string? Text { get; init; }
}

internal sealed record ExecTaskPoll
{
    public ExecTaskOutputPage Stdout { get; init; } = new();
    public ExecTaskOutputPage Stderr { get; init; } = new();
    public bool Finished { get; init; }
    public ulong StdoutBytes { get; init; }
    public ulong StderrBytes { get; init; }
}

internal sealed record ExecTaskResultResponse
{
    public ExecResult? Result { get; init; }
    public DaemonOperationError? Error { get; init; }
}

internal sealed record ExecMultiTaskRow
{
    public string Host { get; init; } = "";
    public ExecTaskStatus? Task { get; init; }
    public int? Status { get; init; }
    public DaemonOperationError? Error { get; init; }
}

internal sealed record ExecMultiTaskReport
{
    public string? RequestId { get; init; }
    public ExecMultiTaskRow[] Results { get; init; } = [];
}

/// <summary>Daemon-owned managed transfer (`/transfers`). The operation is nested as an object;
/// terminal_id null marks a background transfer that can be paused and resumed.</summary>
internal sealed record ManagedTransferOperation
{
    public string Operation { get; init; } = "";
    public string Path { get; init; } = "";
    public string? LocalPath { get; init; }
    /// <summary>Destination host of a cross-host exchange; null for upload and download.</summary>
    public string? DestinationHost { get; init; }
    public string? DestinationPath { get; init; }
}

internal sealed record ManagedTransfer
{
    public Guid TransferId { get; init; }
    public string Host { get; init; } = "";
    public string Source { get; init; } = "";
    public ManagedTransferOperation Operation { get; init; } = new();
    public Guid? TerminalId { get; init; }
    public int? Attempt { get; init; }
    public string Status { get; init; } = "";
    /// <summary>Exchange phase reported by the daemon: "downloading" (source → private staging)
    /// or "uploading" (staging → destination). Absent for plain upload/download.</summary>
    public string? Phase { get; init; }
    public bool PauseRequested { get; init; }
    public ulong Bytes { get; init; }
    public ulong? Total { get; init; }
    public ulong ResumedFrom { get; init; }
    public double BytesPerSecond { get; init; }
    public double? EtaSecs { get; init; }
    public string? Sha256 { get; init; }
    public string? Error { get; init; }

    [JsonIgnore]
    public bool CanPause => TerminalId == null && Status == "running" && !PauseRequested;
    [JsonIgnore]
    public bool CanResume => TerminalId == null && (Status == "paused" || Status == "failed");
    [JsonIgnore]
    public string StatusTitle => SharedCoreModel.TransferStatusTitle(Status, PauseRequested);
    [JsonIgnore]
    public string PhaseTitle => Phase switch
    {
        "downloading" => "源端下载",
        "uploading" => "目标端上传",
        _ => ""
    };
    [JsonIgnore]
    public string Summary => Operation.Operation == "exchange"
        ? (Host == Operation.DestinationHost ? $"{Host} · 同主机复制 · {StatusTitle}"
            : $"{Host} → {Operation.DestinationHost} · 跨主机复制 · {StatusTitle}")
        : $"{Host} · {Operation.Operation} · {StatusTitle}";
    [JsonIgnore]
    public string Detail
    {
        get
        {
            string route = Operation.Operation == "exchange"
                ? $"{Operation.Path} → {Operation.DestinationHost} · {Operation.DestinationPath}"
                : $"{Operation.Path} ⇄ {Operation.LocalPath}";
            return route + (PhaseTitle.Length > 0 ? $" · {PhaseTitle}" : "") +
                $" · {SharedCoreModel.Bytes(Bytes)} / {(Total is { } total ? SharedCoreModel.Bytes(total) : "?")}" +
                $" · 续传偏移 {ResumedFrom}" +
                (BytesPerSecond > 0 && Status == "running" ? $" · {SharedCoreModel.Bytes(BytesPerSecond)}/s" : "") +
                (string.IsNullOrEmpty(Sha256) ? "" : $"\nSHA-256 {Sha256}") +
                (string.IsNullOrEmpty(Error) ? "" : $"\n{Error}") +
                $"\n{Source} · {TransferId:D}";
        }
    }
}

internal sealed record ManagedTransferList
{
    public ManagedTransfer[] Transfers { get; init; } = [];
}

internal sealed record ManagedTransferRequest(string Host, string Operation, string Path,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? LocalPath,
    Guid TransferId, bool Replace = false, string Source = "native",
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? DestinationHost = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? DestinationPath = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ExpectedExecRoute[]? ExpectedRoutes = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ManagedDirectoryCopy? DirectoryCopy = null);

internal sealed record ManagedFileVersion(ulong? Size, double? ModifiedUnix);

internal sealed record ManagedDirectoryCopy(ManagedFileVersion Source,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? OverwriteHash = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ManagedFileVersion? Destination = null);

internal sealed record SftpBatchItem(string Operation, string Host, string Path,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Action = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? MaxBytes = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Id = null);

internal sealed record SftpBatchRequest(string Host, SftpBatchItem[] Items,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Guid? BatchId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? MaxReadBytes = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? MaxListEntries = null,
    string Source = "native")
{
    [JsonIgnore]
    public Guid BatchKey => BatchId ?? Guid.Empty;
}

internal sealed record SftpBatchRow
{
    public int Index { get; init; }
    public string? Id { get; init; }
    public string? Host { get; init; }
    public string Operation { get; init; } = "";
    public bool Ok { get; init; }
    public int Status { get; init; }
    public JsonElement? Result { get; init; }
    public DaemonOperationError? Error { get; init; }

    [JsonIgnore]
    public string Outcome => Ok ? "操作成功" : Error?.Text ?? $"HTTP {Status}";
}

internal sealed record SftpBatchReport
{
    public Guid? BatchId { get; init; }
    public bool Finished { get; init; }
    public int Total { get; init; }
    public int Completed { get; init; }
    public int Successful { get; init; }
    public int Failed { get; init; }
    public ulong ReadBudgetBytes { get; init; }
    public ulong ReadBytes { get; init; }
    public ulong ListBudgetEntries { get; init; }
    public ulong ListEntries { get; init; }
    public SftpBatchRow[] Results { get; init; } = [];
}

internal sealed record SessionUsageRow
{
    public Guid Id { get; init; }
    public string Source { get; init; } = "";
    public string Host { get; init; } = "";
    public string[] Tags { get; init; } = [];
    public string Kind { get; init; } = "";
    public bool Pending { get; init; }
    public ulong AgeSecs { get; init; }
    public ulong IdleSecs { get; init; }
}

internal sealed record SessionLimitRule
{
    public int? PerMinute { get; init; }
    public int? MaxSessions { get; init; }
}

internal sealed record SessionLimits
{
    public bool Enabled { get; init; }
    public int DefaultSourceMaxSessions { get; init; }
    public int DefaultHostMaxSessions { get; init; }
    public int DefaultTagMaxSessions { get; init; }
    public Dictionary<string, SessionLimitRule> Source { get; init; } = [];
    public Dictionary<string, SessionLimitRule> Host { get; init; } = [];
    public Dictionary<string, SessionLimitRule> Tag { get; init; } = [];
}

internal sealed record SessionOccupancyReport
{
    public SessionUsageRow[] Sessions { get; init; } = [];
    public SessionLimits Limits { get; init; } = new();
}

internal sealed partial class DaemonClient
{
    private static string TaskSegment(string id) => Uri.EscapeDataString(id);

    internal Task<ExecTaskStatus> StartTask(ExecRequest request, CancellationToken ct) =>
        Manage<ExecTaskStatus>(HttpMethod.Post, "tasks", request, ct);

    internal Task<ExecMultiTaskReport> StartTaskMulti(ExecMultiRequest request, CancellationToken ct) =>
        Manage<ExecMultiTaskReport>(HttpMethod.Post, "tasks/multi", request, ct, transport: filesHttp);

    internal Task<ExecTaskList> Tasks(CancellationToken ct) =>
        Manage<ExecTaskList>(HttpMethod.Get, "tasks", null, ct, readOnly: true);

    internal Task<ExecBatchLookup> LookupTaskBatch(string id, CancellationToken ct) =>
        Manage<ExecBatchLookup>(HttpMethod.Get, $"tasks/batches/{TaskSegment(id)}?source=native", null, ct, readOnly: true);

    internal Task<ExecTaskStatus> TaskStatus(string id, CancellationToken ct) =>
        Manage<ExecTaskStatus>(HttpMethod.Get, $"tasks/{TaskSegment(id)}", null, ct, readOnly: true);

    internal Task<ExecTaskPoll> PollTask(string id, ulong stdoutOffset, ulong stderrOffset, int maxBytes,
        CancellationToken ct) =>
        Manage<ExecTaskPoll>(HttpMethod.Post, $"tasks/{TaskSegment(id)}/output", new JsonObject
        {
            ["stdout_offset"] = stdoutOffset,
            ["stderr_offset"] = stderrOffset,
            ["max_bytes"] = maxBytes
        }, ct, readOnly: true);

    internal Task<ExecTaskResultResponse> TaskResult(string id, CancellationToken ct) =>
        Manage<ExecTaskResultResponse>(HttpMethod.Get, $"tasks/{TaskSegment(id)}/result", null, ct, readOnly: true);

    internal Task<ExecTaskStatus> StopTask(string id, CancellationToken ct) =>
        Manage<ExecTaskStatus>(HttpMethod.Post, $"tasks/{TaskSegment(id)}/stop", null, ct);

    internal Task<ManagedTransferList> Transfers(CancellationToken ct) =>
        Manage<ManagedTransferList>(HttpMethod.Get, "transfers", null, ct, readOnly: true);

    internal Task<ManagedTransfer> StartManagedTransfer(ManagedTransferRequest request, CancellationToken ct) =>
        Manage<ManagedTransfer>(HttpMethod.Post, "transfers", request, ct, transport: filesHttp);

    internal Task<ManagedTransfer> TransferStatus(Guid id, CancellationToken ct) =>
        Manage<ManagedTransfer>(HttpMethod.Get, $"transfers/{id:D}", null, ct, readOnly: true);

    internal Task<ManagedTransfer> PauseTransfer(Guid id, CancellationToken ct) =>
        Manage<ManagedTransfer>(HttpMethod.Post, $"transfers/{id:D}/pause", null, ct);

    internal Task<ManagedTransfer> ResumeTransfer(Guid id, CancellationToken ct) =>
        Manage<ManagedTransfer>(HttpMethod.Post, $"transfers/{id:D}/resume", null, ct, sftpBackoff: true);

    internal Task<SftpBatchReport> RunSftpBatch(SftpBatchRequest request, CancellationToken ct) =>
        Manage<SftpBatchReport>(HttpMethod.Post, "sftp/batch", request, ct, transport: filesHttp);

    internal Task<SftpBatchReport> SftpBatchStatus(Guid id, CancellationToken ct) =>
        Manage<SftpBatchReport>(HttpMethod.Get, $"sftp/batch/{id:D}", null, ct, readOnly: true);

    internal Task<SessionOccupancyReport> SessionUsage(CancellationToken ct) =>
        Manage<SessionOccupancyReport>(HttpMethod.Get, "sessions/usage", null, ct, readOnly: true);

    internal Task<Retained[]> Connections(CancellationToken ct) =>
        Manage<Retained[]>(HttpMethod.Get, "connections", null, ct, readOnly: true);

    internal Task<JsonElement> ReconnectConnection(string host, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Post, $"connections/{Segment(host)}/reconnect", null, ct);
}
