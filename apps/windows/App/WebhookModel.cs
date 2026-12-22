using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record WebhookResultText(string Text, string Tone);

/// <summary>
/// U5 / W3R-13 pure rules for the webhook settings pane: draft detection, target redaction,
/// delivery wording and the three distinct surfaces (saved configuration, this test result,
/// latest business delivery). A disabled or unsubscribed configuration can never render as a
/// green success.
/// </summary>
internal static class WebhookModel
{
    internal static readonly string[] KnownEvents =
        ["approval_required", "exec_completed", "exec_blocked", "anomaly_detected", "diagnostic_error"];

    /// <summary>Recognisable but redacted target: scheme, host and port only. Userinfo, path,
    /// query and fragment never appear in dialogs, logs or result text.</summary>
    internal static string RedactedTarget(string? url)
    {
        string trimmed = (url ?? "").Trim();
        if (trimmed.Length == 0) return "（未配置 URL）";
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri) ||
            (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps))
            return "（无法解析的 URL，已隐藏）";
        string port = uri.IsDefaultPort ? "" : ":" + uri.Port;
        return $"{uri.Scheme}://{uri.Host}{port}/…（路径与参数已隐藏）";
    }

    internal static string RevisionPrefix(string? revision)
    {
        string trimmed = (revision ?? "").Trim();
        if (trimmed.Length == 0) return "（无修订标识）";
        return trimmed[..Math.Min(8, trimmed.Length)];
    }

    internal static string[] BuildEvents(bool approval, bool completed, bool blocked, bool anomaly, bool diagnostic,
        string[]? savedEvents)
    {
        var events = new List<string>();
        if (approval) events.Add("approval_required");
        if (completed) events.Add("exec_completed");
        if (blocked) events.Add("exec_blocked");
        if (anomaly) events.Add("anomaly_detected");
        if (diagnostic) events.Add("diagnostic_error");
        foreach (var evt in savedEvents ?? [])
        {
            if (!KnownEvents.Contains(evt) && !events.Contains(evt)) events.Add(evt);
        }
        return events.Distinct().ToArray();
    }

    internal static bool IsDraftDirty(WebhookConfig saved, string urlText, bool approval, bool completed,
        bool blocked, bool anomaly, bool diagnostic, string typedSecret)
    {
        if ((saved.Url ?? "").Trim() != (urlText ?? "").Trim()) return true;
        if (!string.IsNullOrEmpty(typedSecret)) return true;
        var draft = BuildEvents(approval, completed, blocked, anomaly, diagnostic, saved.Events);
        var stored = new HashSet<string>(saved.Events ?? [], StringComparer.Ordinal);
        return !stored.SetEquals(draft);
    }

    internal static string DescribeConfigSaved(WebhookConfig config)
    {
        string target = string.IsNullOrWhiteSpace(config.Url)
            ? "URL 留空（已停用通知）"
            : $"URL 已保存（{RedactedTarget(config.Url)}）";
        string secret = string.IsNullOrEmpty(config.Secret) ? "密钥未设置" : "密钥已设置（不回显）";
        string events = config.Events.Length == 0
            ? "未订阅任何事件（不会发送业务通知）"
            : $"已订阅 {config.Events.Length} 个事件";
        return $"配置已保存：{target} · {events} · {secret} · 修订 {RevisionPrefix(config.Revision)}。保存只写入配置，不触发投递。";
    }

    internal static string TestConfirmation(WebhookConfig config)
    {
        string events = config.Events.Length == 0
            ? "当前未订阅任何事件（不影响测试投递，但业务通知不会发送）"
            : $"当前订阅 {config.Events.Length} 个事件（不影响测试投递）";
        return string.Join("\n",
            "将向已保存的目标发送一次标识为测试的合成通知（webhook_test），不会伪造真实审批、命令或审计事件，也不会自动重试。",
            $"目标：{RedactedTarget(config.Url)}",
            $"配置修订：{RevisionPrefix(config.Revision)}",
            $"{events}。测试只验证接收端连通性、签名与格式；结果以接收端实际响应为准。",
            "若确认期间他端修改了配置，daemon 会拒绝本次测试且不发送，需要重新读取并再次确认。");
    }

    internal static WebhookResultText DescribeTest(WebhookDeliveryRecord? record, bool configured, string? notice)
    {
        if (!string.IsNullOrEmpty(notice))
            return new("本次测试结果：" + notice, NoticeTone(notice));
        if (!configured)
            return new("本次测试结果：未配置保存的 Webhook URL（已停用），无法发送测试投递。", "muted");
        if (record == null)
            return new("本次测试结果：尚无测试记录（未发送过测试，或 daemon 重启后记录清空）。", "neutral");
        var detail = DescribeRecord(record);
        return new($"本次测试结果：{detail.Text} · 时间 {FormatTime(record.At)} · 事件 {record.Event}。", detail.Tone);
    }

    internal static WebhookResultText DescribeBusiness(WebhookStatusView? status, WebhookConfig? config, string? statusNotice)
    {
        bool configured = config != null && !string.IsNullOrWhiteSpace(config.Url);
        if (!configured)
            return new("最近一次业务投递：未配置保存的 Webhook URL（已停用），不会发送业务通知。", "muted");
        if (!string.IsNullOrEmpty(statusNotice))
            return new("最近一次业务投递：" + statusNotice, "muted");
        if (config!.Events.Length == 0)
            return new("最近一次业务投递：当前未订阅任何事件，不会发送业务通知。", "muted");
        var record = status?.LastBusiness;
        if (record == null)
            return new("最近一次业务投递：尚无业务投递记录（当前订阅事件尚未发生，或 daemon 重启后记录清空）。", "neutral");
        if (!config.Events.Contains(record.Event))
            return new($"最近一次业务投递：事件 {record.Event} 当前未订阅，不会发送业务通知。", "muted");
        var detail = DescribeRecord(record);
        return new($"最近一次业务投递：{detail.Text} · 事件 {record.Event} · 时间 {FormatTime(record.At)}。", detail.Tone);
    }

    internal static WebhookResultText DescribeRecord(WebhookDeliveryRecord record)
    {
        string reason = string.IsNullOrWhiteSpace(record.Reason) ? "" : $"（{record.Reason}）";
        return record.Result switch
        {
            "delivered" when record.HttpStatus is >= 200 and < 300 =>
                new($"成功：接收端返回 HTTP {record.HttpStatus}（2xx）。", "success"),
            "delivered" => new(
                $"结果未知：daemon 报告 delivered，但 HTTP 状态 {record.HttpStatus?.ToString() ?? "缺失"} 不在 2xx 范围。", "unknown"),
            "http_error" => new($"失败：接收端返回 HTTP {record.HttpStatus?.ToString() ?? "未知"}{reason}。", "error"),
            "connect_failed" => new($"失败：无法连接接收端{reason}。", "error"),
            "timeout" => new($"失败：投递超时（10 秒内未收到接收端响应）{reason}。", "error"),
            "unknown" => new(
                $"结果未知：请求可能已发送并生效，无法确认接收端是否处理{reason}；不会自动重试。", "unknown"),
            _ => new($"结果未知：daemon 返回了无法识别的投递结果 [{record.Result}]。", "unknown")
        };
    }

    internal static string DescribeTestFailure(WebhookTestException error) => error.Code switch
    {
        "webhook_not_configured" => "未配置保存的 Webhook URL，测试未发送。",
        "webhook_invalid_target" => "已保存的 Webhook URL 不是有效的 http(s) 目标，测试未发送。",
        "webhook_expected_revision_required" => "缺少配置修订标识，测试未发送；请刷新后重试。",
        "webhook_config_changed" => "配置已被他端更改，本次测试未发送；请核对最新配置后重新确认。",
        "webhook_test_failed" => $"daemon 未能构造测试请求（HTTP {error.HttpStatus?.ToString() ?? "?"}），测试未发送：{error.Message}",
        "webhook_test_not_sent" => "无法连接 daemon，测试未发送；不会自动重试。",
        "webhook_test_unknown" => "结果未知：测试请求可能已发送并生效，但未收到 daemon 结果；不会自动重试。",
        _ => error.HttpStatus is { } status
            ? $"测试被 daemon 拒绝（HTTP {status}）：{error.Message}；未自动重试。"
            : $"测试失败：{error.Message}；未自动重试。"
    };

    internal static string FormatTime(string? at)
    {
        if (string.IsNullOrWhiteSpace(at)) return "未知";
        return DateTimeOffset.TryParse(at, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var parsed)
            ? parsed.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss")
            : at;
    }

    private static string NoticeTone(string notice)
    {
        if (notice.Contains("结果未知", StringComparison.Ordinal) || notice.Contains("可能已发送", StringComparison.Ordinal))
            return "unknown";
        if (notice.Contains("投递中", StringComparison.Ordinal) || notice.Contains("等待确认", StringComparison.Ordinal))
            return "neutral";
        return "error";
    }
}
