using System;
using System.Collections.Concurrent;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record RegisteredCredentialSummary(
    [property: JsonRequired] bool Initialized, [property: JsonRequired] bool Unlocked,
    bool Automatic = false, bool KeyMissing = false)
{
    internal string Label => new CredentialStatus(Initialized, Unlocked, null, Automatic, KeyMissing).Label;

    internal string? RecoveryGuide => (KeyMissing, Unlocked || Automatic && !Initialized, Automatic, Initialized) switch
    {
        (true, _, _, _) => "请在登记服务所在设备恢复系统密钥或本机密钥文件，然后刷新状态。",
        (_, true, _, _) => null,
        (_, _, true, _) => "请在登记服务所在设备使用原主密码恢复已有凭据，然后刷新状态。",
        (_, _, _, true) => "请在登记服务所在设备解锁凭据库，然后刷新状态。",
        _ => "请在登记服务所在设备初始化凭据库，然后刷新状态。"
    };
}

internal sealed record RegisteredCredentialHost(HostEntry Host, ExpectedExecRoute Route)
{
    internal bool SameRoute(RegisteredCredentialHost other) =>
        !Host.ChangesConnection(other.Host) && RegisteredConnectionOperation.SameRoute(Route, other.Route);

    public override string ToString() => $"{Host.Name} · {Host.Address}";
}

internal sealed record RegisteredCredentialPrompt([property: JsonRequired] Guid Nonce,
    [property: JsonRequired] string PromptText)
{
    public override string ToString() => $"{Nonce.ToString("N")[..8]} · {PromptText}";
}

internal sealed record RegisteredCredentialView(RegisteredManagementBinding Binding,
    RegisteredCredentialSummary Summary, RegisteredCredentialHost[] Hosts);

internal static class RegisteredCredentialsModel
{
    internal const string CacheCapability = "passphrase-cache.write";
    internal const string ExtendedCapability = "remote.workflow.extended_settings";

    internal static bool OpenPrompts(string tool, string arguments)
    {
        var parsed = RegisteredManagementModel.Arguments(arguments);
        if (parsed.ValueKind != JsonValueKind.Undefined && parsed.EnumerateObject().Any())
            throw new ArgumentException("登记凭据导航只接受空参数。");
        return tool switch
        {
            "credentials" => false,
            "prompts" => true,
            _ => throw new ArgumentException("无法打开该登记凭据入口。")
        };
    }

    internal static void RequireAccess(RegisteredManagementBinding binding, bool cache = false)
    {
        if (!binding.Both(RegisteredManagementBinding.SettingsCapability) || !binding.Both(ExtendedCapability) ||
            cache && !binding.PeerSupports(CacheCapability))
            throw new MonitorReadException(MonitorIssue.Unsupported);
        if (!binding.Settings) throw new MonitorReadException(MonitorIssue.Refused);
        if (!binding.Trusted)
            throw new DaemonApiException("", HttpStatusCode.Forbidden, "remote_service_transport_required");
    }

    internal static RegisteredCredentialHost[] CacheHosts(RegisteredConnectionBinding binding, HostEntry[] hosts,
        ExpectedExecRoute[]? routes) => RegisteredConnectionSnapshot.Create(binding, hosts, routes, null).Rows
        .Where(row => row.Route != null && HostPathUsable(row.Host.Name))
        .Select(row => new RegisteredCredentialHost(row.Host, row.Route!))
        .OrderBy(row => row.Host.Name, StringComparer.Ordinal).ToArray();

    internal static bool HostPathUsable(string alias) => !string.IsNullOrWhiteSpace(alias) &&
        alias is not ("." or ".." or "local") && !alias.StartsWith("local:", StringComparison.Ordinal) &&
        !alias.Any(char.IsControl);

    internal static string ObserveUnknown(bool? promptPresent) => promptPresent switch
    {
        true => "该提示仍在等待。请查看原 SSH 操作的结果。",
        false => "待处理列表中已无该提示。请查看原 SSH 操作的结果。",
        null => "已回读服务凭据与主机状态。请在原 SSH 操作中核对临时口令缓存效果。"
    };

    internal static bool ChangesBinding(Exception error) => error is
        DaemonInstanceChangedException or ObjectDisposedException or
        MonitorReadException { Issue: MonitorIssue.Refused or MonitorIssue.Changed or MonitorIssue.Unsupported } or
        DaemonApiException { StatusCode: HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or
            HttpStatusCode.Conflict or HttpStatusCode.PreconditionFailed };

    internal static string Failure(Exception error) => error switch
    {
        DaemonApiException { Code: "remote_service_transport_required" } => "登记凭据需要 HTTPS 或回环地址。",
        MonitorReadException { Issue: MonitorIssue.Unsupported } or DaemonApiException { Code: "remote_settings_upgrade_required" } =>
            "请更新两端 daemon，启用登记服务扩展设置。",
        MonitorReadException { Issue: MonitorIssue.Refused } or DaemonApiException
            { StatusCode: HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden } => "登记凭据需要对端的完整管理权限。",
        _ when ChangesBinding(error) => "登记服务、实例、权限或主机路由已变化。请重新选择和核对。",
        ArgumentException => "登记凭据选择或导航参数无效。",
        _ => "暂时无法读取或操作登记凭据。请刷新状态。"
    };
}

// The peer consumes each nonce once. Keep attempted nonces for the life of the
// client process, including across window reopen, aliases and lost receipts.
internal sealed class RegisteredPromptAttempts
{
    private readonly ConcurrentDictionary<(Guid Peer, Guid Nonce), byte> sent = new();
    internal bool Contains(Guid peer, Guid nonce) => sent.ContainsKey((peer, nonce));
    internal bool Begin(Guid peer, Guid nonce) => sent.TryAdd((peer, nonce), 0);
}

internal sealed partial class DaemonClient
{
    private sealed record CredentialInventory([property: JsonRequired] HostEntry[] Hosts,
        ExpectedExecRoute[]? Routes, [property: JsonRequired] bool ServiceSettings,
        [property: JsonRequired] bool TrustedServiceManagement);
    private sealed record RegisteredPrompts([property: JsonRequired] RegisteredCredentialPrompt[] Pending);
    private sealed record RegisteredPromptReceipt([property: JsonRequired] Guid Nonce, [property: JsonRequired] string Status);
    private sealed record RegisteredCacheReceipt([property: JsonRequired] bool Ok);
    private static readonly RegisteredPromptAttempts CredentialPromptAttempts = new();

    internal async Task<RegisteredCredentialSummary> ReadRegisteredCredentialSummary(RegisteredConnectionBinding binding,
        CancellationToken ct)
    {
        using var deadline = CredentialDeadline(ct, 18);
        var target = await BindRegisteredManagement(binding.Alias, deadline.Token, binding).ConfigureAwait(false);
        RegisteredCredentialsModel.RequireAccess(target);
        return await ReadCredentialSummary(target, deadline.Token).ConfigureAwait(false);
    }

    internal async Task<RegisteredCredentialView> OpenRegisteredCredentials(string alias, RegisteredConnectionBinding? expected,
        CancellationToken ct)
    {
        using var deadline = CredentialDeadline(ct, 18);
        var target = await BindRegisteredManagement(alias, deadline.Token, expected).ConfigureAwait(false);
        RegisteredCredentialsModel.RequireAccess(target);
        var summary = ReadCredentialSummary(target, deadline.Token);
        var hosts = ReadCredentialHosts(target, deadline.Token);
        await Task.WhenAll(summary, hosts).ConfigureAwait(false);
        return new(target, summary.Result, hosts.Result);
    }

    private Task<RegisteredCredentialSummary> ReadCredentialSummary(RegisteredManagementBinding target, CancellationToken ct) =>
        CredentialRead<RegisteredCredentialSummary>(target, "secrets/status", ct);

    private async Task<RegisteredCredentialHost[]> ReadCredentialHosts(RegisteredManagementBinding target, CancellationToken ct)
    {
        var inventory = await CredentialRead<CredentialInventory>(target, "access", ct).ConfigureAwait(false);
        if (inventory.ServiceSettings != target.Settings || inventory.TrustedServiceManagement != target.Trusted)
            throw new DaemonInstanceChangedException();
        if (inventory.Hosts == null || inventory.Hosts.Any(host => host is not { Name.Length: > 0, Host.Length: > 0 }) ||
            inventory.Hosts.Select(host => host.Name).Distinct(StringComparer.Ordinal).Count() != inventory.Hosts.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        return target.PeerSupports(RegisteredCredentialsModel.CacheCapability)
            ? RegisteredCredentialsModel.CacheHosts(target.Connection, inventory.Hosts, inventory.Routes) : [];
    }

    internal async Task<RegisteredCredentialPrompt[]> ReadRegisteredCredentialPrompts(RegisteredManagementBinding target,
        CancellationToken ct)
    {
        RegisteredCredentialsModel.RequireAccess(target);
        using var deadline = CredentialDeadline(ct, 4);
        var reply = await CredentialRead<RegisteredPrompts>(target, "prompts/pending", deadline.Token).ConfigureAwait(false);
        if (reply.Pending == null || reply.Pending.Any(prompt => prompt == null || prompt.Nonce == Guid.Empty || prompt.PromptText == null) ||
            reply.Pending.Select(prompt => prompt.Nonce).Distinct().Count() != reply.Pending.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        return reply.Pending.OrderBy(prompt => prompt.Nonce).ToArray();
    }

    internal static bool RegisteredPromptAttempted(RegisteredManagementBinding target, RegisteredCredentialPrompt prompt) =>
        CredentialPromptAttempts.Contains(target.Connection.Peer.InstanceId!.Value, prompt.Nonce);

    // A missing prompt is a determinate refusal. A receipt only acknowledges delivery to the waiter.
    internal async Task<bool> AnswerRegisteredCredentialPrompt(RegisteredManagementBinding target, RegisteredCredentialPrompt prompt,
        string answer, CancellationToken ct)
    {
        if (answer.Length == 0 || RegisteredPromptAttempted(target, prompt)) throw new ArgumentException();
        var fresh = await ReadRegisteredCredentialPrompts(target, ct).ConfigureAwait(false);
        if (!fresh.Contains(prompt)) return false;
        try
        {
            await CredentialWrite(target, HttpMethod.Post, "prompts/respond", new { nonce = prompt.Nonce, answer },
                (RegisteredPromptReceipt receipt) => receipt.Nonce == prompt.Nonce && receipt.Status == "responded", ct,
                () => CredentialPromptAttempts.Begin(target.Connection.Peer.InstanceId!.Value, prompt.Nonce)).ConfigureAwait(false);
            return true;
        }
        catch (DaemonApiException error) when (error.StatusCode == HttpStatusCode.NotFound && error.Code == null)
        {
            return false;
        }
    }

    internal async Task ChangeRegisteredPassphrase(RegisteredManagementBinding target,
        RegisteredCredentialHost? host, string? passphrase, CancellationToken ct)
    {
        RegisteredCredentialsModel.RequireAccess(target, cache: true);
        if (passphrase is { Length: 0 } || host == null && passphrase != null) throw new ArgumentException();
        using var deadline = CredentialDeadline(ct, 18);
        // The peer's cache write accepts an alias. Verify the complete authorized route
        // in the bound inventory immediately before sending that alias.
        var current = await ReadCredentialHosts(target, deadline.Token).ConfigureAwait(false);
        if (host != null && !current.Any(host.SameRoute)) throw new DaemonInstanceChangedException();
        var path = host == null ? "passphrase-cache" : $"passphrase-cache/{Segment(host.Host.Name)}";
        await CredentialWrite(target, passphrase == null ? HttpMethod.Delete : HttpMethod.Put, path,
            passphrase == null ? new { } : new { passphrase }, (RegisteredCacheReceipt receipt) => receipt.Ok,
            ct).ConfigureAwait(false);
    }

    private Task<T> CredentialRead<T>(RegisteredManagementBinding target, string path, CancellationToken ct) =>
        Manage<T>(HttpMethod.Get, target.Connection.Prefix + path, null, ct, readOnly: true, transport: filesHttp,
            workflowInstance: target.Connection.Local.InstanceId);

    private async Task CredentialWrite<T>(RegisteredManagementBinding target, HttpMethod method, string path,
        object body, Func<T, bool> matches, CancellationToken ct, Func<bool>? claim = null)
    {
        using var deadline = CredentialDeadline(ct, 50);
        bool sent = false;
        try
        {
            var receipt = await Manage<T>(method, target.Connection.Prefix + path, body, deadline.Token,
                readOnly: true, transport: filesHttp, workflowInstance: target.Connection.Local.InstanceId, sending: () =>
                {
                    deadline.Token.ThrowIfCancellationRequested();
                    if (claim?.Invoke() == false) throw new ArgumentException();
                    sent = true;
                }).ConfigureAwait(false);
            if (!matches(receipt)) throw new InvalidDataException("登记凭据回执与请求不匹配。");
        }
        catch (Exception error) when (sent && (error is OperationCanceledException or JsonException or InvalidDataException or
            HttpRequestException { StatusCode: null } || error is DaemonApiException api &&
            api.Code != "remote_unavailable" && ((int?)api.StatusCode >= 500 || api.Code == "remote_service_receipt_unknown")))
        {
            // Diagnostic replies can be remote-controlled. Keep only the outcome classification.
            throw new ManagementResultUnknownException(new IOException("登记凭据回执未确认。"));
        }
    }

    private static CancellationTokenSource CredentialDeadline(CancellationToken ct, int seconds)
    {
        var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromSeconds(seconds));
        return deadline;
    }
}
