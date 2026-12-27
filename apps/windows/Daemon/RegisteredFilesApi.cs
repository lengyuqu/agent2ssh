using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.WebSockets;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record RegisteredFilesInventory(RegisteredConnectionSnapshot Snapshot, bool? Files,
    bool Advanced, bool Tree, string[] Extensions, bool? AttachmentAccess = true)
{
    internal RegisteredConnectionBinding Binding => Snapshot.Binding;
    internal string? Issue => Files == false || AttachmentAccess == false ? "当前登记或令牌缺少文件权限。"
        : Files == null || AttachmentAccess == null || !SupportsFile("sftp.browser.attach")
        ? "登记文件浏览需要更新两端 daemon。"
        : null;

    private bool SupportsFile(string capability) => Extensions.Contains(capability) &&
        Binding.Local.Capabilities?.Contains(capability) == true;

    internal bool CanStream => Issue == null && SupportsFile("sftp.terminal.client_stream") &&
        SupportsFile("sftp.terminal.client_stream_recovery");
    internal bool CanBatch => Issue == null && Advanced &&
        Binding.Peer.Capabilities?.Contains("sftp.batch.bound_route") == true &&
        Binding.Peer.Capabilities.Contains("sftp.batch.stop_on_error");
    internal bool CanCreateDirectories => CanStream && Tree && SupportsFile("sftp.terminal.client_directory");

    internal RegisteredFilesTarget Select(string host)
    {
        if (Issue is { } issue) throw new IOException(issue);
        if (Snapshot.Find(host) is not { Route: { } route })
            throw new IOException("当前登记没有该 SSH 主机的完整路由，请刷新后重新选择。");
        return new(this, route);
    }
}

internal sealed record RegisteredFilesTarget(RegisteredFilesInventory Inventory, ExpectedExecRoute Route)
{
    internal RegisteredConnectionBinding Binding => Inventory.Binding;
    internal HostEntry Host => Route.Profiles[0];
    internal string Label => $"{Binding.Label} · {Host.Name} · {Host.Address}";

    internal async Task Check(DaemonClient source, CancellationToken ct)
    {
        var found = (await source.BindRegisteredFiles(Binding.Alias, ct, Binding).ConfigureAwait(false)).Select(Host.Name);
        if (!RegisteredConnectionOperation.SameRoute(Route, found.Route))
            throw new DaemonInstanceChangedException();
    }
}

internal sealed record RegisteredStreamRequest(string Operation, Guid TransferId, bool Recoverable = true,
    string? Direction = null, string? Path = null, bool? Replace = null, ulong? Size = null,
    object? ExpectedRoute = null, ManagedFileVersion? ExpectedVersion = null, RegisteredStreamDestination? DirectoryPlan = null,
    ulong? Offset = null, RegisteredBase64Page? ContentBase64 = null, string? Sha256 = null);

[JsonConverter(typeof(RegisteredBase64PageConverter))]
internal sealed class RegisteredBase64Page
{
    internal RegisteredBase64Page(ReadOnlySpan<byte> bytes) => Encoded = Convert.ToBase64String(bytes);
    internal string Encoded { get; }
}

internal sealed class RegisteredBase64PageConverter : JsonConverter<RegisteredBase64Page>
{
    public override RegisteredBase64Page Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options) =>
        throw new NotSupportedException();

    // The standard encoder escapes '+'. The generated base64 alphabet is already JSON-safe
    // and predictable on the wire, including a page made entirely from '+' sextets.
    public override void Write(Utf8JsonWriter writer, RegisteredBase64Page value, JsonSerializerOptions options) =>
        writer.WriteRawValue("\"" + value.Encoded + "\"", skipInputValidation: true);
}

internal sealed record RegisteredStreamDestination(string? OverwriteHash);

internal sealed record RegisteredStreamReply([property: JsonRequired] bool Ok, [property: JsonRequired] string Status,
    [property: JsonRequired] ulong Bytes, [property: JsonRequired] ulong Total, [property: JsonRequired] ulong ResumedFrom,
    bool Recoverable, ulong? Offset, ulong? NextOffset, string? ContentBase64, string? Sha256)
{
    internal RegisteredStreamReply Check(ulong total)
    {
        if (!Ok || !Recoverable || Total != total || Bytes > Total || ResumedFrom > Total ||
            Status is not ("staged" or "paused" or "finished" or "unconfirmed") ||
            (Status == "finished" && Bytes != Total))
            throw new InvalidDataException("分块传输回执无效或已过期。");
        return this;
    }
}

internal sealed class RegisteredFilesLink(DaemonClient source, RegisteredFilesTarget target) : IDisposable
{
    private sealed record Welcome(string Type, Guid? Id, string? Host, string? HostKey);
    private readonly ClientWebSocket socket = new();
    private readonly CancellationTokenSource stopped = new();
    private Task? watch;
    private Guid attachment;
    internal string HostKey { get; private set; } = "";
    private string Path => $"sftp/terminal/{attachment:D}";
    private string Query => $"?host={Uri.EscapeDataString(target.Host.Name)}";
    private bool disposed;

    internal async Task Open(CancellationToken ct)
    {
        await source.OpenRegisteredFileLink(socket, target, ct).ConfigureAwait(false);
        var buffer = new byte[4096];
        int length = 0;
        ValueWebSocketReceiveResult page;
        do
        {
            page = await socket.ReceiveAsync(buffer.AsMemory(length), ct).ConfigureAwait(false);
            length += page.Count;
            if (page.MessageType != WebSocketMessageType.Text || (length == buffer.Length && !page.EndOfMessage))
                throw new IOException("登记服务未返回有效的文件连接。");
        } while (!page.EndOfMessage);
        var hello = JsonSerializer.Deserialize<Welcome>(buffer.AsSpan(0, length), DaemonClient.ReviewJson);
        if (hello is not { Type: "files", Id: { } id, HostKey.Length: > 0 } || hello.Host != target.Host.Name || id == Guid.Empty)
            throw new IOException("登记服务未能连接所选 SSH 文件主机。");
        attachment = id;
        HostKey = hello.HostKey;
        watch = Watch(stopped.Token);
    }

    private async Task Watch(CancellationToken ct)
    {
        try { await socket.ReceiveAsync(new byte[4096].AsMemory(), ct).ConfigureAwait(false); }
        catch (Exception error) when (error is WebSocketException or OperationCanceledException or ObjectDisposedException) { }
    }

    private void RequireOpen()
    {
        if (watch == null || watch.IsCompleted || socket.State != WebSocketState.Open)
            throw new IOException("登记文件连接已关闭，请重新连接所选服务和主机。");
    }

    internal async Task<TerminalFileListing> List(string path, CancellationToken ct)
    {
        RequireOpen();
        var result = await source.RegisteredFileRequest<TerminalFileListing>(target, HttpMethod.Post, Path + Query,
            new TerminalFileRequest("list", path), ct).ConfigureAwait(false);
        if (!RegisteredFilesPath.IsAbsolute(result.Path) || result.Entries == null ||
            result.Entries.Any(entry => entry is not { Name.Length: > 0 } || !ManagedFileNames.IsRemoteName(entry.Name)) ||
            result.Entries.Select(entry => entry.Name).Distinct(StringComparer.Ordinal).Count() != result.Entries.Length)
            throw new InvalidDataException("登记服务返回无效的远端目录。");
        return result;
    }

    internal async Task<string> Fingerprint(string path, CancellationToken ct)
    {
        RequireOpen();
        var response = await source.RegisteredFileRequest<TerminalDirectoryFingerprint>(target, HttpMethod.Post, Path + Query,
            new TerminalFileRequest("directory_fingerprint", path), ct).ConfigureAwait(false);
        return response is { Ok: true, Sha256.Length: 64 } ? response.Sha256 :
            throw new InvalidDataException("无法核对远端目标的摘要。");
    }

    internal Task<RegisteredStreamReply> Stream(RegisteredStreamRequest request, CancellationToken ct, Action? sending = null)
    {
        RequireOpen();
        return source.RegisteredFileRequest<RegisteredStreamReply>(target, HttpMethod.Post, Path + "/client-stream" + Query,
            request, ct, sending);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        stopped.Cancel();
        socket.Dispose();
        stopped.Dispose();
    }
}

internal sealed partial class DaemonClient
{
    private sealed record RegisteredFilesBindReply([property: JsonRequired] MonitorHealth Health,
        [property: JsonRequired] HostEntry[] Hosts, ExpectedExecRoute[]? Routes, bool? Management, bool? Files,
        bool Advanced, bool ManagedExchangeTree, string[]? FileExtensions, bool? NonFile);

    internal async Task<RegisteredFilesInventory> BindRegisteredFiles(string alias, CancellationToken ct,
        RegisteredConnectionBinding? expected = null)
    {
        if (!Endpoint.IsLoopback) throw new MonitorReadException(MonitorIssue.Refused);
        var local = await ReadLocalMonitorHealth(ct, expected?.Local).ConfigureAwait(false);
        if (local.InstanceId is not { } id || id == Guid.Empty || local.Capabilities?.Contains("remote.workflow") != true)
            throw new MonitorReadException(MonitorIssue.Unsupported);
        var registry = await ReadMonitorRegistry(ct).ConfigureAwait(false);
        if (!registry.Entries.Any(entry => entry.Alias == alias) ||
            (expected != null && (expected.Alias != alias || expected.Registry.Revision != registry.Revision)))
            throw new DaemonInstanceChangedException();
        var result = await Manage<RegisteredFilesBindReply>(HttpMethod.Post, "remote-workflow/bind",
            new { alias, registry = registry.Revision }, ct, readOnly: true, workflowInstance: id).ConfigureAwait(false);
        ValidateMonitorHealth(result.Health);
        if (result.Health.InstanceId is not { } peer || peer == Guid.Empty || peer == id)
            throw new DaemonInstanceChangedException();
        var binding = new RegisteredConnectionBinding(alias, registry, local, result.Health, result.Management);
        if (expected != null && !expected.SameTarget(binding)) throw new DaemonInstanceChangedException();
        if (result.Hosts == null || result.Hosts.Any(host => host is not { Name.Length: > 0, Host.Length: > 0 }) ||
            result.Hosts.Select(host => host.Name).Distinct(StringComparer.Ordinal).Count() != result.Hosts.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        var hosts = result.Hosts.Where(host => host.Name != "local" && !host.Name.StartsWith("local:", StringComparison.Ordinal)).ToArray();
        return new(RegisteredConnectionSnapshot.Create(binding, hosts, result.Routes, null), result.Files,
            result.Advanced, result.ManagedExchangeTree, result.FileExtensions ?? [], result.NonFile);
    }

    internal async Task OpenRegisteredFileLink(ClientWebSocket socket, RegisteredFilesTarget target, CancellationToken ct)
    {
        var binding = target.Binding;
        await Verify(ct).ConfigureAwait(false);
        socket.Options.CollectHttpResponseDetails = true;
        socket.Options.Proxy = null;
        socket.Options.SetRequestHeader("Authorization", http.DefaultRequestHeaders.Authorization!.ToString());
        socket.Options.SetRequestHeader("x-agent2ssh-workflow-instance", binding.Local.InstanceId!.Value.ToString("D"));
        socket.Options.SetRequestHeader("x-agent2ssh-terminal-route", BoundTerminalRouteHeader(target.Route));
        var uri = new UriBuilder(Endpoint)
        {
            Scheme = "ws", Path = binding.Prefix + "sftp-attachment", Query = "host=" + Uri.EscapeDataString(target.Host.Name)
        };
        try { await socket.ConnectAsync(uri.Uri, ct).ConfigureAwait(false); }
        catch (WebSocketException) when (socket.HttpStatusCode is HttpStatusCode.Conflict or HttpStatusCode.PreconditionFailed)
        { throw new DaemonInstanceChangedException(); }
        catch (WebSocketException) when (socket.HttpStatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden)
        { throw new MonitorReadException(MonitorIssue.Refused); }
        catch (WebSocketException) when (socket.HttpStatusCode is HttpStatusCode.NotFound or HttpStatusCode.MethodNotAllowed)
        { throw new MonitorReadException(MonitorIssue.Unsupported); }
    }

    internal Task<T> RegisteredFileRequest<T>(RegisteredFilesTarget target, HttpMethod method, string path,
        object? body, CancellationToken ct, Action? sending = null) =>
        Manage<T>(method, target.Binding.Prefix + path, body, ct, readOnly: true, transport: filesHttp,
            workflowInstance: target.Binding.Local.InstanceId, sending: sending);
}
