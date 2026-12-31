using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;
using static Agent2SSHNative.HostContextCopy;

namespace Agent2SSHNative;

internal sealed record HostContextError(string Code, string? CurrentRevision)
{
    internal string Text => Code switch
    {
        "unsupported" => L("当前服务不支持连接档案或共享记忆。", "The current service does not support connection profiles or shared memory."),
        "invalid_request" => L("请求无效，请检查资料后重试。", "The request is invalid. Check the inputs and try again."),
        "limit_exceeded" => L("Markdown 正文不能超过 32 KiB。", "Markdown text cannot exceed 32 KiB."),
        "forbidden" or "not_found" => L("当前范围无法访问这项资料。", "This item is unavailable in the current scope."),
        "unbound" => L("这台主机尚未建立连接档案关联。", "This host has no connection profile association."),
        "binding_suspended" => L("连接关联已暂停，请核对当前 SSH 路由。", "The connection association is suspended. Review the current SSH route."),
        "binding_conflict" => L("连接关联已经改变，草稿仍在。请刷新并核对连接。", "The connection association changed. Your draft is preserved. Refresh and review the connection."),
        "revision_conflict" => L("条目已有新版本，草稿仍在。请先核对当前版本。", "A newer revision exists. Your draft is preserved. Review the current revision."),
        "pinned_entry" => L("此条目已固定，请先解除固定。", "Unpin this memory before changing it."),
        "request_id_conflict" => L("这次请求号已被使用，请先核对写入回执。", "The request ID is already in use. Look up the write receipt."),
        "result_unknown" => L("暂时无法确认这次写入，请查询原回执。", "This write could not be verified. Look up the original receipt."),
        _ => L("暂时无法读取此服务的连接档案或共享记忆。", "The service connection profile or shared memory is temporarily unavailable.")
    };
}

internal sealed class HostContextApiException(HostContextError error) : IOException(error.Text)
{
    internal HostContextError Error { get; } = error;
}

internal sealed record HostContextProfile(string Revision, string Identity, string Sudo, string Su, HostContextSystem? System);
internal sealed record HostContextSystem(string Name, string? Version);
internal sealed record HostContextCount(ulong Count);
internal sealed record HostContextProfileSummary(string Identity, string Sudo, string Su);
internal sealed record HostContextSummary(string Host, HostContextProfileSummary? Profile, HostContextCount? Memory,
    HostContextError? ProfileError, HostContextError? MemoryError);
internal sealed record HostContextSummaries(HostContextSummary[] Hosts);
internal sealed record HostContextInfo(string Host, string Binding, HostContextProfile? Profile, HostContextCount? Memory,
    HostContextError? ProfileError, HostContextError? MemoryError);
internal sealed record HostContextReceipt(string Operation, string RequestId, string Outcome, string Revision, string? EntryId);
internal sealed record HostContextPatch(HostContextProfile Profile, HostContextReceipt Receipt);
internal sealed record HostMemoryRow(string EntryId, string Revision, string Title, string Summary, string? Category,
    string[] Tags, bool Pinned, bool Archived)
{
    public override string ToString() => $"{Title}{(Pinned ? L(" · 已固定", " · pinned") : "")}{(Archived ? L(" · 已归档", " · archived") : "")}";
}
internal sealed record HostMemoryEntry(string EntryId, string Revision, string Title, string Body, string? Category,
    string[] Tags, bool Pinned, bool Archived);
internal sealed record HostMemorySearch(HostMemoryRow[] Entries, string? NextCursor);
internal sealed record HostMemoryHistory(string EntryId, HostMemoryRow[] Revisions, string? NextCursor);
internal sealed record HostContextRouteReview(string Host, string ReviewToken, ExpectedExecRoute Route);
internal sealed record HostContextRouteConfirmed(string Host, string Binding);

internal sealed partial class DaemonClient
{
    internal const string HostContextCapability = "hosts.context.v1";
    internal const string HostMemoryCapability = "hosts.memory.v1";
    internal const string HostProfileOperation = "profile_patch";
    internal const string HostMemoryOperation = "memory_write";
    private const string HostContextRoute = "host-context";
    private const string HostMemoryRoute = HostContextRoute + "/memory";
    private const string DesktopHostContextRoute = "desktop/host-context";

    internal static readonly JsonSerializerOptions HostContextJson = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    internal bool HasHostContext(string? capability = null) =>
        Endpoint.IsLoopback && DiscoveryInstanceId.HasValue &&
        (capability == null ? Supports(HostContextCapability) || Supports(HostMemoryCapability) : Supports(capability));

    internal async Task<HostContextSummaries> HostContextList(string[] hosts, CancellationToken ct)
    {
        var summary = await HostContextPost<HostContextSummaries>(HostContextRoute + "/summaries", new { hosts }, null, ct)
            .ConfigureAwait(false);
        if (summary.Hosts == null || Array.Exists(summary.Hosts, row => row == null))
            throw new InvalidDataException("主机摘要响应缺少行数据。");
        return summary;
    }

    internal async Task<HostContextInfo> HostContextRead(string host, CancellationToken ct)
    {
        var info = await HostContextPost<HostContextInfo>(HostContextRoute + "/get", new { host }, null, ct).ConfigureAwait(false);
        if (info.Host != host || string.IsNullOrWhiteSpace(info.Binding))
            throw new InvalidDataException("连接档案与所选主机不匹配。");
        return info;
    }

    internal async Task<HostContextPatch> HostContextUpdate(string host, string binding, string revision,
        string id, string? sudo, string? su, CancellationToken ct)
    {
        var response = await HostContextPost<HostContextPatch>(HostContextRoute + "/patch",
            new { host, binding, expectedRevision = revision, requestId = id, patch = new { sudo, su } },
            HostContextCapability, ct, write: true).ConfigureAwait(false);
        CheckReceipt(response.Receipt, HostProfileOperation, id);
        return response;
    }

    internal Task<HostMemorySearch> HostMemoryQuery(string host, string binding, string query, string[] tags,
        bool includeArchived, string? cursor, CancellationToken ct, int limit = 10) =>
        HostContextPost<HostMemorySearch>(HostMemoryRoute + "/search",
            new { host, binding, scope = "connection", query, tags, includeArchived, limit, cursor }, HostMemoryCapability, ct);

    internal async Task<HostMemoryEntry> HostMemoryRead(string host, string binding, string entryId, string? revision,
        CancellationToken ct)
    {
        var entry = await HostContextPost<HostMemoryEntry>(HostMemoryRoute + "/read",
            new { host, binding, scope = "connection", entryId, revision }, HostMemoryCapability, ct).ConfigureAwait(false);
        if (entry.EntryId != entryId || (revision != null && entry.Revision != revision))
            throw new InvalidDataException("返回的记忆版本与请求不匹配。");
        return entry;
    }

    internal Task<HostMemoryHistory> HostMemoryVersions(string host, string binding, string entryId, string? cursor,
        CancellationToken ct, int limit = 10) =>
        HostContextPost<HostMemoryHistory>(HostMemoryRoute + "/history",
            new { host, binding, scope = "connection", entryId, limit, cursor }, HostMemoryCapability, ct);

    internal async Task<HostContextReceipt> HostMemoryWrite(string host, string binding, string action, string id,
        HostMemoryEntry? entry, string? title, string? body, string? category, string[]? tags, string? restoreRevision,
        CancellationToken ct)
    {
        var receipt = await HostContextPost<HostContextReceipt>(HostMemoryRoute + "/write", new
        {
            host, binding, scope = "connection", action, requestId = id, entryId = entry?.EntryId,
            expectedRevision = entry?.Revision, title, body, category, tags, restoreRevision
        }, HostMemoryCapability, ct, write: true).ConfigureAwait(false);
        CheckReceipt(receipt, HostMemoryOperation, id, entry?.EntryId);
        return receipt;
    }

    internal async Task<HostContextReceipt> HostMemoryPin(string host, string binding, HostMemoryEntry entry,
        string id, bool pinned, CancellationToken ct)
    {
        var receipt = await HostContextPost<HostContextReceipt>(DesktopHostContextRoute + "/memory/pin", new
        {
            host, binding, entry.EntryId, expectedRevision = entry.Revision, requestId = id, pinned
        }, HostMemoryCapability, ct, write: true).ConfigureAwait(false);
        CheckReceipt(receipt, HostMemoryOperation, id, entry.EntryId);
        return receipt;
    }

    internal async Task<HostContextReceipt> HostContextReceiptLookup(string host, string operation, string requestId,
        CancellationToken ct)
    {
        string capability = operation == HostProfileOperation ? HostContextCapability : HostMemoryCapability;
        var receipt = await HostContextPost<HostContextReceipt>(HostContextRoute + "/receipts/lookup",
            new { host, operation, requestId }, capability, ct).ConfigureAwait(false);
        if (!ValidReceipt(receipt, operation, requestId, null))
            throw new HostContextApiException(new("result_unknown", null));
        return receipt;
    }

    internal async Task<HostContextRouteReview> HostContextReviewRoute(string host, CancellationToken ct)
    {
        var review = await HostContextPost<HostContextRouteReview>(DesktopHostContextRoute + "/route/review",
            new { host }, null, ct).ConfigureAwait(false);
        if (review.Host != host || string.IsNullOrWhiteSpace(review.ReviewToken) ||
            review.Route?.Profiles is not { Length: > 0 } || review.Route.Profiles[0].Name != host ||
            review.Route.Proxies == null)
            throw new InvalidDataException("当前 SSH 路由缺少可核对的信息，关联仍暂停。");
        return review;
    }

    internal async Task HostContextConfirmRoute(HostContextRouteReview review, CancellationToken ct)
    {
        var confirmed = await HostContextPost<HostContextRouteConfirmed>(DesktopHostContextRoute + "/route/confirm",
            new { review.Host, review.ReviewToken }, null, ct, write: true).ConfigureAwait(false);
        if (confirmed.Host != review.Host || string.IsNullOrWhiteSpace(confirmed.Binding))
            throw new ManagementResultUnknownException(new InvalidDataException("无法核对连接关联回执。"));
    }

    private static bool ValidReceipt(HostContextReceipt? receipt, string operation, string requestId, string? entryId) =>
        receipt != null && receipt.Operation == operation && receipt.RequestId == requestId &&
        receipt.Outcome is "applied" or "unchanged" && !string.IsNullOrWhiteSpace(receipt.Revision) &&
        (operation != HostMemoryOperation || !string.IsNullOrWhiteSpace(receipt.EntryId)) &&
        (entryId == null || receipt.EntryId == entryId);

    private static void CheckReceipt(HostContextReceipt? receipt, string operation, string requestId, string? entryId = null)
    {
        if (!ValidReceipt(receipt, operation, requestId, entryId))
            throw new ManagementResultUnknownException(new InvalidDataException("返回的写入回执无法核对。"));
    }

    private async Task<T> HostContextPost<T>(string path, object body, string? capability, CancellationToken ct, bool write = false)
        where T : class
    {
        if (!HasHostContext(capability)) throw new HostContextApiException(new("unsupported", null));
        var instance = DiscoveryInstanceId!.Value;
        await VerifyTerminalWorkspace(ct).ConfigureAwait(false);
        if (!HasHostContext(capability)) throw new HostContextApiException(new("unsupported", null));
        using var request = new HttpRequestMessage(HttpMethod.Post, path)
        { Content = JsonContent.Create(body, options: HostContextJson) };
        request.Headers.ExpectContinue = false;
        request.Headers.Add("X-Agent2SSH-Workflow-Instance", instance.ToString("D"));
        try
        {
            using var response = await managementHttp.SendAsync(request, ct).ConfigureAwait(false);
            if (response.IsSuccessStatusCode)
            {
                var data = await response.Content.ReadFromJsonAsync<T>(HostContextJson, ct).ConfigureAwait(false)
                    ?? throw new InvalidDataException("连接档案响应缺少内容。");
                await VerifyTerminalWorkspace(ct).ConfigureAwait(false);
                return data;
            }

            HostContextError? refusal = null;
            try
            {
                var root = await response.Content.ReadFromJsonAsync<JsonElement>(HostContextJson, ct).ConfigureAwait(false);
                if (root.ValueKind == JsonValueKind.Object && root.TryGetProperty("error", out var payload) &&
                    payload.ValueKind == JsonValueKind.Object)
                    refusal = payload.Deserialize<HostContextError>(HostContextJson);
            }
            catch (JsonException) { }
            await VerifyTerminalWorkspace(ct).ConfigureAwait(false);
            if (refusal is { Code.Length: > 0 } && (!write || refusal.Code != "data_unavailable"))
                throw new HostContextApiException(refusal);
            if (write && (int)response.StatusCode >= 500)
                throw new ManagementResultUnknownException(new HttpRequestException(null, null, response.StatusCode));
            throw new HostContextApiException(new(response.StatusCode switch
            {
                HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => "forbidden",
                HttpStatusCode.NotFound or HttpStatusCode.NotImplemented => "unsupported",
                _ => "data_unavailable"
            }, null));
        }
        catch (Exception ex) when (write && !ct.IsCancellationRequested &&
            ex is (HttpRequestException or IOException or JsonException or OperationCanceledException) &&
            ex is not (HostContextApiException or ManagementResultUnknownException or DaemonInstanceChangedException))
        {
            throw new ManagementResultUnknownException(ex);
        }
    }
}
