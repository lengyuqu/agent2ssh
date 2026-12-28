using System;
using System.IO;
using System.Net.Http;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record SshAlgoPrefs(
    [property: JsonPropertyName("kex")] string Kex,
    [property: JsonPropertyName("hostkey")] string Hostkey,
    [property: JsonPropertyName("cipher_cs")] string CipherCs,
    [property: JsonPropertyName("cipher_sc")] string CipherSc,
    [property: JsonPropertyName("mac_cs")] string MacCs,
    [property: JsonPropertyName("mac_sc")] string MacSc,
    [property: JsonPropertyName("comp_cs")] string CompCs,
    [property: JsonPropertyName("comp_sc")] string CompSc);

internal sealed record AlgoPrefsState(
    [property: JsonPropertyName("prefs")] SshAlgoPrefs Prefs,
    [property: JsonPropertyName("custom")] bool Custom,
    [property: JsonPropertyName("defaults")] SshAlgoPrefs Defaults);

internal sealed record RedactRuleInfo(
    [property: JsonPropertyName("pattern")] string Pattern,
    [property: JsonPropertyName("replacement")] string Replacement,
    [property: JsonPropertyName("is_builtin")] bool IsBuiltin)
{
    internal string Origin => IsBuiltin ? "内置" : "自定义";
    public string DisplayReplacement => Replacement.Length == 0 ? "（删除）" : Replacement;
    public string DisplayOrigin => Origin;
    public override string ToString() => $"{Pattern}  →  {(Replacement.Length == 0 ? "（删除）" : Replacement)}  ·  {Origin}";
}

internal sealed record HighlightRule(
    [property: JsonPropertyName("keyword")] string Keyword,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("color")] string Color,
    [property: JsonPropertyName("enabled")] bool Enabled,
    [property: JsonPropertyName("is_regex")] bool IsRegex,
    [property: JsonPropertyName("is_case_sensitive")] bool IsCaseSensitive)
{
    internal string State => Enabled ? "已启用" : "已禁用";
    internal string Flags => (IsRegex ? "正则" : "文本") + (IsCaseSensitive ? " · 区分大小写" : " · 不区分大小写");
    public string DisplayState => State;
    public string DisplayFlags => Flags;
    public string SafeColorHex => IsValidHexColor(Color) ? Color.Trim() : "#64748B";
    public override string ToString() => $"{Name} · {Keyword} · {Color} · {State} · {Flags}";

    private static bool IsValidHexColor(string? value)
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

internal sealed record WebhookConfig(
    [property: JsonPropertyName("url")] string? Url,
    [property: JsonPropertyName("events")] string[] Events,
    [property: JsonPropertyName("secret")] string? Secret,
    [property: JsonPropertyName("revision")] string? Revision = null);

internal sealed record WebhookConfigUpdate(
    [property: JsonPropertyName("url")] string? Url,
    [property: JsonPropertyName("events")] string[] Events,
    [property: JsonPropertyName("secret")] string? Secret);

internal sealed record WebhookDeliveryRecord(
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("event")] string Event,
    [property: JsonPropertyName("at")] string At,
    [property: JsonPropertyName("result")] string Result,
    [property: JsonPropertyName("http_status")] int? HttpStatus,
    [property: JsonPropertyName("reason")] string? Reason);

internal sealed record WebhookStatusView(
    [property: JsonPropertyName("revision")] string Revision,
    [property: JsonPropertyName("configured")] bool Configured,
    [property: JsonPropertyName("last_test")] WebhookDeliveryRecord? LastTest,
    [property: JsonPropertyName("last_business")] WebhookDeliveryRecord? LastBusiness);

internal sealed record WebhookTestResponse(
    [property: JsonPropertyName("revision")] string Revision,
    [property: JsonPropertyName("delivery")] WebhookDeliveryRecord Delivery);

internal sealed class WebhookTestException(string code, string message, int? httpStatus) : Exception(message)
{
    internal string Code { get; } = code;
    internal int? HttpStatus { get; } = httpStatus;
    internal bool ConfigChanged => Code == "webhook_config_changed";
    internal bool NotSent => Code is "webhook_test_not_sent" or "webhook_not_configured" or "webhook_invalid_target"
        or "webhook_expected_revision_required" or "webhook_test_failed";
    internal bool UnknownOutcome => Code == "webhook_test_unknown";
}

/// <summary>
/// PW22 / F55, F56, F57, F22. SSH algorithm preferences, redaction rules, webhook notification
/// settings and terminal highlight rules. Every mutation returns the daemon's full stored list
/// or state, so the console renders the read-back rather than assuming the request landed.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<AlgoPrefsState> AlgoPrefs(CancellationToken ct) => ReadReview<AlgoPrefsState>("algo/prefs", ct);

    internal Task<AlgoPrefsState> SaveAlgoPrefs(SshAlgoPrefs prefs, CancellationToken ct) =>
        Manage<AlgoPrefsState>(HttpMethod.Put, "algo/prefs", prefs, ct);

    internal Task<AlgoPrefsState> ResetAlgoPrefs(CancellationToken ct) =>
        Manage<AlgoPrefsState>(HttpMethod.Delete, "algo/prefs", null, ct);

    internal Task<RedactRuleInfo[]> RedactRules(CancellationToken ct) =>
        ReadReview<RedactRuleInfo[]>("redact/rules", ct);

    internal Task<RedactRuleInfo[]> AddRedactRule(string pattern, string replacement, CancellationToken ct) =>
        Manage<RedactRuleInfo[]>(HttpMethod.Post, "redact/rules", new { pattern, replacement }, ct);

    internal Task<RedactRuleInfo[]> UpdateRedactRule(string pattern, string replacement, string? newPattern,
        CancellationToken ct)
    {
        var body = new JsonObject
        {
            ["pattern"] = pattern,
            ["replacement"] = replacement
        };
        if (!string.IsNullOrEmpty(newPattern) && newPattern != pattern) body["new_pattern"] = newPattern;
        return Manage<RedactRuleInfo[]>(HttpMethod.Post, "redact/rules/update", body, ct);
    }

    internal Task<RedactRuleInfo[]> DeleteRedactRule(string pattern, CancellationToken ct) =>
        Manage<RedactRuleInfo[]>(HttpMethod.Post, "redact/rules/delete", new { pattern, force = true }, ct);

    internal Task<RedactRuleInfo[]> ResetRedactRules(CancellationToken ct) =>
        Manage<RedactRuleInfo[]>(HttpMethod.Post, "redact/rules/reset", new JsonObject(), ct);

    internal Task<HighlightRule[]> HighlightRules(CancellationToken ct) =>
        ReadReview<HighlightRule[]>("highlight/rules", ct);

    internal Task<HighlightRule[]> AddHighlightRule(HighlightRule rule, CancellationToken ct) =>
        Manage<HighlightRule[]>(HttpMethod.Post, "highlight/rules", rule, ct);

    internal Task<HighlightRule[]> UpdateHighlightRule(string keyword, HighlightRule rule, CancellationToken ct) =>
        Manage<HighlightRule[]>(HttpMethod.Post, "highlight/rules/update", new { keyword, rule }, ct);

    internal Task<HighlightRule[]> DeleteHighlightRule(string keyword, CancellationToken ct) =>
        Manage<HighlightRule[]>(HttpMethod.Post, "highlight/rules/delete", new { keyword, force = true }, ct);

    internal Task<HighlightRule[]> ResetHighlightRules(CancellationToken ct) =>
        Manage<HighlightRule[]>(HttpMethod.Post, "highlight/rules/reset", new JsonObject(), ct);

    internal Task<WebhookConfig> Webhook(CancellationToken ct) => ReadReview<WebhookConfig>("webhook/config", ct);

    internal Task<WebhookConfig> SaveWebhook(WebhookConfigUpdate config, CancellationToken ct) =>
        Manage<WebhookConfig>(HttpMethod.Put, "webhook/config", config, ct);

    internal Task<WebhookStatusView> WebhookStatus(CancellationToken ct) =>
        ReadReview<WebhookStatusView>("webhook/status", ct);

    /// <summary>
    /// U5: one explicitly confirmed synthetic delivery to the saved target. A 4xx carries a
    /// controlled daemon error code (config changed, not configured, invalid target); transport
    /// failures are split into "not sent" (could not reach the daemon) and "unknown" (the
    /// request may have gone out and the daemon may already have sent it) so the UI never
    /// claims a test did not run when it might have.
    /// </summary>
    internal async Task<WebhookTestResponse> TestWebhook(string expectedRevision, CancellationToken ct)
    {
        if (ct == CancellationToken.None && DialogCancellation.Value is { CanBeCanceled: true } dialogToken)
            ct = dialogToken;
        await Verify(ct).ConfigureAwait(false);
        using var request = new HttpRequestMessage(HttpMethod.Post, "webhook/test")
        {
            Content = JsonContent.Create(new WebhookTestRequest(expectedRevision), options: ReviewJson)
        };
        request.Headers.ExpectContinue = false;
        try
        {
            using var response = await managementHttp.SendAsync(request, ct).ConfigureAwait(false);
            string text = await response.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            if (!response.IsSuccessStatusCode)
            {
                string code = "";
                string message = $"daemon 返回 {(int)response.StatusCode}";
                try
                {
                    using var document = JsonDocument.Parse(text);
                    var root = document.RootElement;
                    if (root.ValueKind == JsonValueKind.Object)
                    {
                        if (root.TryGetProperty("code", out var coded) && coded.ValueKind == JsonValueKind.String)
                            code = coded.GetString() ?? "";
                        if (root.TryGetProperty("error", out var detail) && detail.ValueKind == JsonValueKind.String)
                            message = detail.GetString() ?? message;
                    }
                }
                catch (JsonException) { }
                throw new WebhookTestException(code, message, (int)response.StatusCode);
            }
            return JsonSerializer.Deserialize<WebhookTestResponse>(text, ReviewJson)
                ?? throw new InvalidDataException("daemon 返回空测试结果");
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (OperationCanceledException)
        {
            throw new WebhookTestException("webhook_test_unknown",
                "等待 daemon 测试响应超时；测试请求可能已发送并生效，结果未知。", null);
        }
        catch (HttpRequestException error) when (error.StatusCode is null)
        {
            bool notSent = error.HttpRequestError is HttpRequestError.ConnectionError
                or HttpRequestError.NameResolutionError or HttpRequestError.SecureConnectionError;
            throw new WebhookTestException(notSent ? "webhook_test_not_sent" : "webhook_test_unknown",
                notSent ? "无法连接 daemon，测试未发送。"
                    : "与 daemon 的连接在测试过程中中断；测试请求可能已发送并生效，结果未知。", null);
        }
        catch (JsonException)
        {
            throw new WebhookTestException("webhook_test_unknown",
                "daemon 返回了无法解析的测试结果；测试请求可能已发送并生效，结果未知。", null);
        }
    }

    private sealed record WebhookTestRequest([property: JsonPropertyName("expected_revision")] string ExpectedRevision);
}
