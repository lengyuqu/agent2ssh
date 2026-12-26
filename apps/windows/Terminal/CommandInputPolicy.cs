using System;
using System.Collections.Generic;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal enum CommandKeyRoute { PassToTerminal, OpenHistory }

internal static class CommandShortcutPolicy
{
    /// <summary>Ctrl+R only opens history in a confirmed shell input line. Alternate screen
    /// (vim/less/top), mouse-reporting apps, unknown input context, IME composition and an
    /// unfocused/inactive window all keep the original terminal byte (0x12).</summary>
    internal static CommandKeyRoute RouteCtrlR(bool composing, bool isPrimaryScreen, bool historyReady,
        bool mouseTracking, bool focused, bool active, bool acceptInput)
    {
        if (!isPrimaryScreen || composing || !historyReady || mouseTracking || !focused || !active || !acceptInput)
            return CommandKeyRoute.PassToTerminal;
        return CommandKeyRoute.OpenHistory;
    }

    /// <summary>Strips every trailing line terminator so inserting a history item can never
    /// submit it. Returns null when nothing but line breaks remains. Interior line breaks are
    /// left to Ghostty's paste encoder, which refuses multi-line paste without bracketed paste
    /// and wraps it in bracketed-paste markers otherwise. Never appends CR or LF.</summary>
    internal static string? PrepareHistoryInsertion(string? text)
    {
        if (text == null) return null;
        int end = text.Length;
        while (end > 0 && IsLineTerminator(text[end - 1])) end--;
        string trimmed = text[..end];
        return trimmed.Length == 0 ? null : trimmed;
    }

    private static bool IsLineTerminator(char c) =>
        c is '\r' or '\n' or '\u0085' or '\u2028' or '\u2029' or '\v' or '\f';

    internal static string Summary(string? command, int limit = 90)
    {
        if (string.IsNullOrEmpty(command)) return "(命令文本未提供)";
        string flat = command.Replace("\r\n", "⏎").Replace('\n', '⏎').Replace('\r', '⏎');
        return flat.Length <= limit ? flat : flat[..limit] + "…";
    }
}

internal enum ClipboardCopyStatus { Copied, Failed, Superseded }

internal sealed record ClipboardCopyResult(ClipboardCopyStatus Status, string Message, int OriginalBytes = 0, int RedactedBytes = 0)
{
    internal bool Wrote => Status == ClipboardCopyStatus.Copied;
}

/// <summary>Fail-closed clipboard copy coordinator shared by selection and command-block
/// copy. Only text returned by /redact/clipboard can reach the clipboard writer. Replies are
/// discarded when a newer copy starts, the source pane cancels/closes, or the daemon changes.
/// Raw text is never stored on this object and never appears in error messages.</summary>
internal sealed class ClipboardCopyCoordinator
{
    internal const int MaxUtf8Bytes = 1_048_576;

    private readonly object gate = new();
    private Guid? latestToken;
    private readonly Dictionary<Guid, Guid> sourceTokens = new();
    private readonly Dictionary<Guid, CancellationTokenSource> cancellations = new();

    internal bool HasPendingRequest
    {
        get { lock (gate) return latestToken != null || sourceTokens.Count > 0; }
    }

    internal void Cancel(Guid sourceId)
    {
        lock (gate)
        {
            if (cancellations.Remove(sourceId, out var cts))
            {
                try { cts.Cancel(); } catch (ObjectDisposedException) { }
                cts.Dispose();
            }
            if (sourceTokens.Remove(sourceId, out var token) && latestToken == token)
                latestToken = null;
        }
    }

    internal void CancelAll()
    {
        foreach (var key in SnapshotKeys()) Cancel(key);
    }

    private List<Guid> SnapshotKeys()
    {
        lock (gate)
        {
            var keys = new List<Guid>(sourceTokens.Keys);
            return keys;
        }
    }

    internal async Task<ClipboardCopyResult> CopyAsync(
        string? raw,
        Guid sourceId,
        Func<string, CancellationToken, Task<string>>? redact,
        Action<string> writeClipboard,
        CancellationToken externalToken = default)
    {
        Guid token = Guid.NewGuid();
        CancellationTokenSource linked = new();
        lock (gate)
        {
            if (cancellations.TryGetValue(sourceId, out var previous))
            {
                try { previous.Cancel(); } catch (ObjectDisposedException) { }
                previous.Dispose();
                cancellations.Remove(sourceId);
            }
            latestToken = token;
            sourceTokens[sourceId] = token;
            cancellations[sourceId] = linked;
        }

        try
        {
            if (string.IsNullOrEmpty(raw))
                return Failure("没有可复制的终端文本，原有剪贴板内容保持不变。");
            int rawBytes = Encoding.UTF8.GetByteCount(raw);
            if (rawBytes > MaxUtf8Bytes)
                return Failure("所选内容超过 1 MiB 上限，未写入剪贴板；原有剪贴板内容保持不变。");
            if (redact == null)
                return Failure("复制脱敏服务不可用，未写入剪贴板；原有剪贴板内容保持不变。");

            string redacted;
            try
            {
                redacted = await redact(raw, linked.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return IsCurrent(token, sourceId)
                    ? Failure("复制脱敏已取消，未写入剪贴板；原有剪贴板内容保持不变。")
                    : Superseded();
            }
            catch (Exception error)
            {
                if (!IsCurrent(token, sourceId)) return Superseded();
                return Failure(FailureMessage(error));
            }

            lock (gate)
            {
                if (!IsCurrentLocked(token, sourceId)) return Superseded();
                if (linked.IsCancellationRequested || externalToken.IsCancellationRequested)
                    return Failure("复制已取消，未写入剪贴板；原有剪贴板内容保持不变。");
                if (redacted == null || Encoding.UTF8.GetByteCount(redacted) > MaxUtf8Bytes)
                    return Failure("脱敏结果超过 1 MiB 上限，未写入剪贴板；原有剪贴板内容保持不变。");
                try
                {
                    writeClipboard(redacted);
                }
                catch
                {
                    return Failure("写入剪贴板失败，原有剪贴板内容保持不变。");
                }
                return new ClipboardCopyResult(ClipboardCopyStatus.Copied,
                    redacted == raw ? "已按复制脱敏规则检查，内容未变化" : "已按复制脱敏规则替换敏感内容",
                    rawBytes, Encoding.UTF8.GetByteCount(redacted));
            }
        }
        finally
        {
            lock (gate)
            {
                if (cancellations.TryGetValue(sourceId, out var current) && ReferenceEquals(current, linked))
                {
                    cancellations.Remove(sourceId);
                    if (sourceTokens.TryGetValue(sourceId, out var t) && t == token)
                        sourceTokens.Remove(sourceId);
                    if (latestToken == token) latestToken = null;
                }
            }
            linked.Dispose();
        }
    }

    private bool IsCurrent(Guid token, Guid sourceId)
    {
        lock (gate) return IsCurrentLocked(token, sourceId);
    }

    private bool IsCurrentLocked(Guid token, Guid sourceId) =>
        latestToken == token && sourceTokens.TryGetValue(sourceId, out var current) && current == token;

    private static ClipboardCopyResult Failure(string message) =>
        new(ClipboardCopyStatus.Failed, message);

    private static ClipboardCopyResult Superseded() =>
        new(ClipboardCopyStatus.Superseded, "已有更新的复制或窗格已关闭，本次结果已忽略，剪贴板保持不变。");

    private static string FailureMessage(Exception error)
    {
        string text = error.Message;
        if (text.Contains("413") || text.Contains("too large", StringComparison.OrdinalIgnoreCase) ||
            text.Contains("payload_too_large", StringComparison.OrdinalIgnoreCase))
            return "所选内容超过 1 MiB 上限，未写入剪贴板；原有剪贴板内容保持不变。";
        if (text.Contains("redact_rules", StringComparison.OrdinalIgnoreCase) ||
            text.Contains("redaction rules", StringComparison.OrdinalIgnoreCase) ||
            text.Contains("500", StringComparison.Ordinal) ||
            (error is DaemonApiException apiError &&
             (apiError.Code == "redact_rules_unavailable" || (apiError.StatusCode.HasValue && (int)apiError.StatusCode.Value >= 500))))
            return "复制脱敏规则或服务异常；为保证安全未写入剪贴板，原有剪贴板内容保持不变。";
        if (error is System.Net.Http.HttpRequestException)
            return "无法连接 daemon 验证复制脱敏；未写入剪贴板，原有剪贴板内容保持不变。";
        return "复制脱敏失败或结果未知；未写入剪贴板，原有剪贴板内容保持不变。";
    }
}
