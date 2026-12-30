using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record HostGroup(string Id, string Name, string Color, int SortOrder)
{
    public string SafeColorHex => IsValidHex(Color) ? Color.Trim() : "#3B82F6";
    public override string ToString() => Name;

    private static bool IsValidHex(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return false;
        string trimmed = value.Trim();
        string hex = trimmed.StartsWith('#') ? trimmed[1..] : trimmed;
        if (hex.Length is not (3 or 6 or 8)) return false;
        foreach (char c in hex)
        {
            if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')))
                return false;
        }
        return true;
    }
}

internal sealed record HostProxy(string Id, string Name, string Protocol, string Host, int Port, string? Username)
{
    public string DisplayEndpoint => $"{Host}:{Port}";
    public string DisplayProtocol => Protocol.ToUpperInvariant();
    public override string ToString() => $"{Name} · {Protocol} · {Host}:{Port}";
}

internal sealed record ManagedKeyHostReference(string Alias, string KeyPath);

internal sealed record ManagedKey(string Name, string PrivatePath, string PublicPath, string? PublicKey,
    string KeyType, DateTimeOffset? CreatedAt, ManagedKeyHostReference[]? HostReferences = null)
{
    public string DisplayKeyType => string.IsNullOrWhiteSpace(KeyType) ? "KEY" : KeyType.ToUpperInvariant();
    internal bool SameInventoryEntry(ManagedKey current) =>
        Name == current.Name && PrivatePath == current.PrivatePath && PublicPath == current.PublicPath &&
        PublicKey == current.PublicKey && KeyType == current.KeyType && CreatedAt == current.CreatedAt;

    // A repeated inventory read allocates a new array even when the references are unchanged.
    public bool Equals(ManagedKey? other) => other != null && SameInventoryEntry(other) &&
        (HostReferences == null ? other.HostReferences == null :
            other.HostReferences != null && HostReferences.SequenceEqual(other.HostReferences));

    public override int GetHashCode() => HashCode.Combine(Name, PrivatePath, PublicPath, PublicKey, KeyType, CreatedAt);

    public override string ToString() => $"{Name} · {KeyType}";
}

internal sealed record CredentialStatus(bool Initialized, bool Unlocked, string? MigrationWarning, bool Automatic = false, bool KeyMissing = false)
{
    internal bool Ready => Unlocked || (Automatic && !Initialized);
    internal string Label => KeyMissing ? "请恢复系统密钥或本机密钥文件后重试"
        : Automatic ? (Ready ? "凭据自动加密，无需主密码" : "需要原主密码恢复已有凭据")
        : Unlocked ? "凭据库已解锁" : Initialized ? "凭据库已锁定" : "尚未设置主密码";
}

internal sealed record AuthPrompt(string Nonce, string PromptText)
{
    public override string ToString() => $"{Nonce[..Math.Min(8, Nonce.Length)]} · {PromptText}";
}

internal sealed record AuthPrompts(AuthPrompt[] Pending);
internal sealed record PromptReceipt(string Nonce, string Status);
internal sealed record KeyAlgorithm(string Algorithm);
// This response predates the native API and uses camelCase. The trust write
// uses the daemon's separate snake_case request contract.
internal sealed record HostFingerprint(string Host, string Address,
    [property: JsonPropertyName("hostKeyAlgorithm")] string HostKeyAlgorithm,
    [property: JsonPropertyName("fingerprintSha256")] string FingerprintSha256, bool Trusted,
    [property: JsonPropertyName("expectedHostKeyAlgorithm")] string? ExpectedHostKeyAlgorithm,
    [property: JsonPropertyName("expectedFingerprintSha256")] string? ExpectedFingerprintSha256);
internal sealed record TrustImport(int Imported, int Skipped, int Conflicts);
internal sealed record SystemTrust(string HostName, int Port, string Path, string BackupPath, string Revision,
    int Matching, int Removed);

internal sealed class ManagementResultUnknownException(Exception inner, string? observation = null)
    : IOException(observation == null ? "结果待确认。请刷新并核对 daemon 中的实际状态，再决定是否提交。"
        : $"这次写入的结果仍待确认。\n{observation}", inner);

/// <summary>Structured refusal from the daemon: status, stable machine code and details travel
/// together so callers can separate e.g. import_plan_changed from a locked credential store.</summary>
internal sealed class DaemonApiException(string message, System.Net.HttpStatusCode? status, string? code = null,
    System.Text.Json.JsonElement? details = null) : HttpRequestException(message, null, status)
{
    internal string? Code { get; } = code;
    internal System.Text.Json.JsonElement? Details { get; } = details;
}

internal sealed partial class DaemonClient
{
    internal event Action<DaemonClient, string>? BackupConfigurationChanged;

    internal string BackupConfigDirectory => Normalize(config);

    internal async Task<Guid?> ManagementReferenceInstance(CancellationToken ct) =>
        ApprovalInstance(await VerifyHealth(ct).ConfigureAwait(false));

    internal Task<HostEntry[]> Hosts(CancellationToken ct) => ReadReview<HostEntry[]>("hosts", ct);
    internal Task<HostGroup[]> Groups(CancellationToken ct) => ReadReview<HostGroup[]>("host-groups", ct);
    internal Task<HostProxy[]> Proxies(CancellationToken ct) => ReadReview<HostProxy[]>("proxies", ct);
    internal Task<ManagedKey[]> Keys(CancellationToken ct) => ReadReview<ManagedKey[]>("keys", ct);
    internal Task<KeyAlgorithm> DefaultKey(CancellationToken ct) => ReadReview<KeyAlgorithm>("keys/default-algorithm", ct);
    internal Task<CredentialStatus> Credentials(CancellationToken ct) =>
        ReadReview<CredentialStatus>("secrets/status", ct);
    internal Task<AuthPrompts> Prompts(CancellationToken ct) => ReadReview<AuthPrompts>("prompts/pending", ct);

    internal Task<HostEntry> SaveHost(HostEntry? original, HostEntry profile, string? password, string? passphrase,
        CancellationToken ct) => Manage<HostEntry>(HttpMethod.Put, "hosts", HostWrite(original, profile, password, passphrase), ct);

    private static object HostWrite(HostEntry? original, HostEntry profile, string? password, string? passphrase) => new
    {
        intent = original == null ? "create" : "update",
        originalName = original?.Name,
        expected = original is { Tags: null } ? original with { Tags = [] } : original,
        host = WithSecrets(profile.Tags == null ? profile with { Tags = [] } : profile, password, passphrase)
    };

    internal async Task<DesktopHostCredentials?> ReadHostPrivilege(IDesktopHostPrivilegeAdapter? adapter, string? host,
        CancellationToken ct)
    {
        if (adapter == null || !Supports(DesktopPrivilege.Hosts)) return null;
        await VerifyDesktopPrivilege(adapter, DesktopPrivilege.Hosts, ct);
        if (host == null)
            return new(new("", "", CredentialStateV1.NotConfigured));

        var state = await adapter.ReadHost(host, ct);
        if (state.Privilege.Host != host || string.IsNullOrWhiteSpace(state.Privilege.Revision))
            throw new InvalidDataException("无法核对当前主机的 su 密码状态。");
        return state;
    }

    internal async Task<HostEntry> SaveHostPrivilege(IDesktopHostPrivilegeAdapter? adapter, HostPrivilegeStateV1 state,
        HostEntry? original, HostEntry profile, string? password, string? passphrase, SuPasswordActionV1 action,
        string? replacement, CancellationToken ct)
    {
        if (adapter == null || state.Host != (original?.Name ?? "") ||
            (original == null
                ? action switch
                {
                    SuPasswordActionV1.Keep => replacement != null,
                    SuPasswordActionV1.Replace => string.IsNullOrEmpty(replacement),
                    _ => true
                }
                : !new HostPrivilegeUpdateV1(state.Revision, action).ValidFor(state, replacement)))
            throw new InvalidOperationException("主机凭据状态已变化，请重新打开编辑器。");
        await VerifyDesktopPrivilege(adapter, DesktopPrivilege.Hosts, ct);
        return await adapter.SaveHost(original, profile, password, passphrase, original == null ? null : state.Revision,
            action, replacement, ct);
    }

    internal async Task VerifyDesktopPrivilege(IDesktopHostPrivilegeAdapter adapter, string capability, CancellationToken ct)
    {
        var health = await VerifyHealth(ct);
        if (!Endpoint.IsLoopback || DiscoveryInstanceId is not { } instance || MonitorInstanceId(health) != instance ||
            !Guid.TryParse(adapter.Instance, out var adapterInstance) || adapterInstance != instance)
            throw new DaemonInstanceChangedException();
        var current = HealthStringSet(health, "capabilities");
        if (capability == DesktopPrivilege.Prompts
            ? !DesktopPrivilege.SupportsReview(current.Contains, HealthStringSet(health, "privilege_methods").Contains)
            : !current.Contains(capability))
            throw new InvalidOperationException("当前 daemon 未声明所需的托管认证能力。");
        ct.ThrowIfCancellationRequested();
    }

    internal Task DeleteHost(string host, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Delete, $"hosts/{Segment(host)}", null, ct);
    internal Task<HostEntry[]> ImportHosts(string? path, CancellationToken ct) =>
        Manage<HostEntry[]>(HttpMethod.Post, "hosts/import", new { path }, ct);
    internal Task<HostFingerprint> Fingerprint(string host, CancellationToken ct) =>
        Manage<HostFingerprint>(HttpMethod.Post, $"hosts/{Segment(host)}/fingerprint", null, ct, readOnly: true);
    internal Task<HostFingerprint> TrustFingerprint(HostFingerprint shown, CancellationToken ct) =>
        Manage<HostFingerprint>(HttpMethod.Post, $"hosts/{Segment(shown.Host)}/trust",
            new JsonObject
            {
                ["address"] = shown.Address,
                ["host_key_algorithm"] = shown.HostKeyAlgorithm,
                ["fingerprint_sha256"] = shown.FingerprintSha256,
                // The daemon requires this field even at first sight.
                ["expected_fingerprint_sha256"] = shown.ExpectedFingerprintSha256
            }, ct);

    internal Task<HostGroup> SaveGroup(HostGroup group, CancellationToken ct) =>
        Manage<HostGroup>(HttpMethod.Post, "host-groups", group, ct);
    internal Task DeleteGroup(string id, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Delete, $"host-groups/{Segment(id)}", null, ct);
    internal Task<HostProxy> SaveProxy(HostProxy proxy, string? password, CancellationToken ct) =>
        Manage<HostProxy>(HttpMethod.Post, "proxies", WithSecrets(proxy, password, null), ct);
    internal Task DeleteProxy(string id, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Delete, $"proxies/{Segment(id)}", null, ct);
    internal Task Retain(string host, bool retain, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Post, $"connections/{Segment(host)}/{(retain ? "connect" : "disconnect")}", null, ct);

    internal Task<ManagedKey> GenerateKey(string name, string algorithm, string? comment, CancellationToken ct) =>
        Manage<ManagedKey>(HttpMethod.Post, "keys/generate", new { name, algorithm, comment }, ct);
    internal Task<ManagedKey> ImportKey(string path, string? name, CancellationToken ct) =>
        Manage<ManagedKey>(HttpMethod.Post, "keys/import", new { sourcePath = path, name }, ct);
    internal Task DeleteKey(string name, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Delete, $"keys/by-name/{Segment(name)}", null, ct);
    internal Task RememberPassphrase(string host, string passphrase, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Put, $"passphrase-cache/{Segment(host)}", new { passphrase }, ct);
    internal Task ForgetPassphrase(string? host, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Delete, host == null ? "passphrase-cache" : $"passphrase-cache/{Segment(host)}", null, ct);

    internal Task<CredentialStatus> Unlock(bool initialize, string password, CancellationToken ct) =>
        Manage<CredentialStatus>(HttpMethod.Post, "secrets/unlock", new { intent = initialize ? "initialize" : "unlock", password }, ct);
    internal Task<CredentialStatus> ChangePassword(string newPassword, CancellationToken ct) =>
        Manage<CredentialStatus>(HttpMethod.Post, "secrets/change-password", new { newPassword }, ct);
    internal Task<PromptReceipt> AnswerPrompt(string nonce, string answer, CancellationToken ct) =>
        Manage<PromptReceipt>(HttpMethod.Post, "prompts/respond", new { nonce, answer }, ct);

    internal Task<TrustImport> ImportTrust(string? path, bool preview, CancellationToken ct) =>
        Manage<TrustImport>(HttpMethod.Post, "known-hosts/import", new { path, preview }, ct, readOnly: preview);
    internal Task<SystemTrust> ForgetSystemTrust(string hostName, int port, string expectedPath, string? confirmRevision,
        CancellationToken ct) => Manage<SystemTrust>(HttpMethod.Post, "known-hosts/system/forget",
            new { hostName, port, expectedPath, confirmRevision }, ct, readOnly: confirmRevision == null);

    private static string Segment(string name)
    {
        if (name is "." or "..") throw new ArgumentException("此名称不支持作为接口路径");
        return Uri.EscapeDataString(name);
    }

    private static JsonObject WithSecrets<T>(T profile, string? password, string? passphrase)
    {
        var body = JsonSerializer.SerializeToNode(profile, ReviewJson)!.AsObject();
        if (password != null) body["password"] = password;
        if (passphrase != null) body["passphrase"] = passphrase;
        return body;
    }

    /// <summary>Token of the confirmation dialog currently invoking an apply closure. Calls that
    /// pass CancellationToken.None (most action dialogs) inherit it inside Manage, so stopping
    /// the wait aborts the in-flight write instead of only hiding the dialog.</summary>
    internal static readonly AsyncLocal<CancellationToken> DialogCancellation = new();

    private async Task<T> Manage<T>(HttpMethod method, string path, object? body, CancellationToken ct,
        bool readOnly = false, HttpClient? transport = null, bool sftpBackoff = false, Guid? approvalInstance = null,
        Guid? workflowInstance = null, Action? sending = null, JsonSerializerOptions? serializer = null,
        bool redactDiagnostics = false, Func<CancellationToken, Task>? verify = null)
    {
        if (ct == CancellationToken.None && DialogCancellation.Value is { CanBeCanceled: true } dialogToken)
            ct = dialogToken;
        await (verify ?? Verify)(ct).ConfigureAwait(false);
        serializer ??= ReviewJson;
        // A body object and disabled Expect: 100-continue keep an empty write
        // from being replayed by the HTTP/1.1 handler on a lost response.
        using var request = new HttpRequestMessage(method, path)
        {
            Content = body == null ? new ByteArrayContent([]) : JsonContent.Create(body, options: serializer)
        };
        request.Headers.ExpectContinue = false;
        if (approvalInstance is { } instance)
            request.Headers.Add("x-agent2ssh-approval-instance", instance.ToString("D"));
        if (workflowInstance is { } workflow)
            request.Headers.Add("x-agent2ssh-workflow-instance", workflow.ToString("D"));
        try
        {
            sending?.Invoke();
            using var response = await (transport ?? managementHttp).SendAsync(request, ct).ConfigureAwait(false);
            if (!response.IsSuccessStatusCode)
            {
                bool serverFailure = !readOnly && (int)response.StatusCode >= 500;
                if (serverFailure && (path != "local-exec" || response.StatusCode != HttpStatusCode.ServiceUnavailable))
                    throw new ManagementResultUnknownException(new HttpRequestException(null, null, response.StatusCode));
                string message = $"daemon 返回 {(int)response.StatusCode}";
                if (redactDiagnostics)
                {
                    if (response.StatusCode == HttpStatusCode.Conflict)
                    {
                        try
                        {
                            var refusal = await response.Content.ReadFromJsonAsync<JsonElement>(cancellationToken: ct).ConfigureAwait(false);
                            if (refusal.ValueKind == JsonValueKind.Object && refusal.TryGetProperty("code", out var kind) &&
                                kind.ValueKind == JsonValueKind.String && kind.GetString() == "remote_instance_changed")
                                throw new DaemonInstanceChangedException();
                        }
                        catch (JsonException) { }
                    }
                    throw new DaemonApiException(message, response.StatusCode);
                }
                string? code = null;
                JsonElement? details = null;
                var diagnostic = await response.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
                try
                {
                    using var document = JsonDocument.Parse(diagnostic);
                    var error = document.RootElement;
                    if (error.ValueKind == JsonValueKind.Object)
                    {
                        if (error.TryGetProperty("error", out var detail) && detail.ValueKind == JsonValueKind.String)
                            message = detail.GetString() ?? message;
                        if (error.TryGetProperty("code", out var classified) && classified.ValueKind == JsonValueKind.String)
                            code = classified.GetString();
                        if (error.TryGetProperty("details", out var extra) && extra.ValueKind is JsonValueKind.Object or JsonValueKind.Array)
                            details = extra.Clone();
                    }
                    if ((transport == filesHttp || sftpBackoff) && response.StatusCode == HttpStatusCode.TooManyRequests &&
                        error.ValueKind == JsonValueKind.Object && error.TryGetProperty("sftp_retry_after_secs", out var retry)
                        && retry.ValueKind == JsonValueKind.Number && retry.TryGetInt32(out int seconds) && seconds is >= 1 and <= 300)
                        throw new TerminalFileRateLimitException(seconds, message);
                }
                catch (JsonException) { }
                if (serverFailure && code != "container_runtime_unavailable")
                    throw new ManagementResultUnknownException(new HttpRequestException(null, null, response.StatusCode));
                throw new DaemonApiException(message, response.StatusCode, code, details);
            }
            var bytes = await response.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
            var result = bytes.Length == 0 && typeof(T) == typeof(JsonElement)
                ? (T)(object)default(JsonElement)
                : JsonSerializer.Deserialize<T>(bytes, serializer) ?? throw new InvalidDataException("daemon 返回空结果");
            if (Endpoint.IsLoopback && !readOnly && BackupMutationKind(method, path, body, result) is { } reason)
                BackupConfigurationChanged?.Invoke(this, reason);
            return result;
        }
        catch (Exception ex) when (!readOnly && !ct.IsCancellationRequested &&
            (ex is HttpRequestException { StatusCode: null } or OperationCanceledException or JsonException or InvalidDataException ||
                redactDiagnostics && ex is HttpIOException))
        {
            throw new ManagementResultUnknownException(redactDiagnostics ? new IOException("主机凭据写入回执无法确认。") : ex);
        }
        catch (JsonException) when (redactDiagnostics)
        {
            throw new InvalidDataException("无法核对主机凭据状态。");
        }
    }

    internal static string? BackupMutationKind(HttpMethod method, string path, object? body = null, object? result = null)
    {
        // Registered operations use a remote-workflow prefix. Only local, confirmed
        // configuration writes can queue an upload. Runtime start/stop is excluded.
        var route = path.Split('?', 2)[0].Split('/');
        bool removed = result is JsonElement { ValueKind: JsonValueKind.Object } receipt &&
            receipt.TryGetProperty("removed", out var marker) && marker.ValueKind == JsonValueKind.True;
        return (method.Method, route) switch
        {
            ("PUT", ["hosts"]) or ("DELETE", ["hosts", _]) or ("POST", ["host-groups"]) => "主机配置变更",
            ("DELETE", ["host-groups", _]) when removed => "主机配置变更",
            ("POST", ["hosts", "import"]) when result is HostEntry[] { Length: > 0 } => "主机配置变更",
            ("POST", ["hosts", "import-netcatty"]) when result is NetcattyReport { DryRun: false } import &&
                (import.HostsImported is { Length: > 0 } || import.GroupsCreated is { Length: > 0 } ||
                    import.KeysWritten is { Length: > 0 } || import.PasswordsSealed > 0) => "导入配置变更",
            ("POST", ["proxies"]) => "代理配置变更",
            ("DELETE", ["proxies", _]) when removed => "代理配置变更",
            ("POST", ["keys", "generate" or "import"]) => "密钥变更",
            ("DELETE", ["keys", "by-name", _]) when removed => "密钥变更",
            ("POST", ["forwards"]) or ("DELETE", ["forwards", _]) => "隧道规则变更",
            ("POST", ["forwards", "control"]) when body is ForwardControlRequest { Action: "save_current" } request &&
                result is ForwardSaveResult saved && saved.Rule == request.Rule && saved.AutoStart == request.AutoStart =>
                "隧道规则变更",
            _ => null
        };
    }
}
