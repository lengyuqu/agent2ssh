using System;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal enum TerminalCredentialKind { LoginPassword, SuPassword }
internal enum TerminalCredentialReceipt { Pending, Missing, Unavailable, Stale, Expired, Cancelled, NotSent, Sent, Unknown }

internal sealed record TerminalCredentialBinding(Guid NativeSession, Guid DaemonInstance, Guid Window,
    Guid Pane, Guid Terminal, ulong ConnectionGeneration, ulong PresentationGeneration, string Host,
    string Login, string Route, string CredentialRevision);

internal sealed record TerminalCredentialIntent(TerminalCredentialBinding Binding, Guid Gesture,
    ulong Sequence, TerminalCredentialKind Kind);

internal sealed record TerminalCredentialAvailability(TerminalCredentialBinding? Binding, string? Reason)
{
    internal static TerminalCredentialAvailability Ready(TerminalCredentialBinding binding) => new(binding, null);
    internal static TerminalCredentialAvailability Blocked(string reason) => new(null, reason);
}

// AUTH-13 attaches this only through the verified native session and protected terminal owner.
internal sealed record TerminalCredentialAdapter(Func<TerminalCredentialAvailability> Current,
    Func<TerminalCredentialIntent, Task<TerminalCredentialReceipt>> Send,
    Func<TerminalCredentialIntent, string, Task<TerminalCredentialReceipt>>? SendManual = null,
    Action<TerminalCredentialIntent>? CancelManual = null);

internal sealed class TerminalCredentialActions(TimeProvider? clock = null)
{
    internal sealed record Choice(TerminalCredentialBinding Binding, Guid Gesture, ulong Sequence, long Timestamp);

    private readonly TimeProvider time = clock ?? TimeProvider.System;
    private ulong sequence;
    private Guid? armed;
    private bool inFlight;
    private (TerminalCredentialIntent Intent, long Timestamp)? missing;
    internal bool OffersFallback(Choice choice) => missing?.Intent.Gesture == choice.Gesture;

    internal TerminalCredentialAvailability Availability(Func<TerminalCredentialAvailability> read) =>
        inFlight || missing != null ? TerminalCredentialAvailability.Blocked("终端输入或验证仍在处理，密码未发送。") : read();

    internal Choice? Prepare(Func<TerminalCredentialAvailability> read)
    {
        if (Availability(read).Binding is not { } binding) return null;
        var id = Guid.NewGuid();
        armed = id;
        return new Choice(binding, id, ++sequence, time.GetTimestamp());
    }

    internal void Invalidate() => armed = null;

    internal async Task Submit(Choice choice, TerminalCredentialKind kind,
        Func<TerminalCredentialAvailability> current, Func<TerminalCredentialIntent, Task<TerminalCredentialReceipt>> send,
        Action<string> show)
    {
        if (armed != choice.Gesture) return;
        Invalidate();
        if (time.GetElapsedTime(choice.Timestamp) >= TimeSpan.FromSeconds(20))
        {
            show(Message(TerminalCredentialReceipt.Expired));
            return;
        }
        var live = Availability(current);
        if (live.Binding != choice.Binding)
        {
            show(live.Reason ?? Message(TerminalCredentialReceipt.Stale));
            return;
        }

        inFlight = true;
        show(Message(TerminalCredentialReceipt.Pending));
        var request = new TerminalCredentialIntent(choice.Binding, choice.Gesture, choice.Sequence, kind);
        TerminalCredentialReceipt result;
        try { result = await send(request); }
        catch (Exception) { result = TerminalCredentialReceipt.Unknown; }
        finally { inFlight = false; }

        if (result == TerminalCredentialReceipt.Missing)
        {
            if (ValidateContinuation(request, choice.Timestamp, current, show))
                missing = (request, choice.Timestamp);
            else
                return;
        }
        show(Message(result == TerminalCredentialReceipt.Pending ? TerminalCredentialReceipt.Unknown : result));
    }

    internal async Task SubmitMissing(Choice choice, string value,
        Func<TerminalCredentialAvailability> current, Func<TerminalCredentialIntent, string, Task<TerminalCredentialReceipt>> send,
        Action<TerminalCredentialIntent>? cancel, Action<string> show)
    {
        if (ConsumeMissing(choice) is not { } original) return;
        if (string.IsNullOrEmpty(value) || !ValidateContinuation(original.Intent, original.Timestamp, current, show))
        {
            cancel?.Invoke(original.Intent);
            return;
        }
        inFlight = true;
        show(Message(TerminalCredentialReceipt.Pending));
        TerminalCredentialReceipt result;
        try { result = await send(original.Intent, value); }
        catch (Exception) { result = TerminalCredentialReceipt.Unknown; }
        finally { inFlight = false; }
        show(Message(result is TerminalCredentialReceipt.Pending or TerminalCredentialReceipt.Missing ?
            TerminalCredentialReceipt.Unknown : result));
    }

    internal void CloseMissing(Choice choice, Func<TerminalCredentialAvailability> current,
        Action<TerminalCredentialIntent>? cancel, Action<string> show, Func<TerminalCredentialBinding, bool>? edit = null)
    {
        if (ConsumeMissing(choice) is not { } original) return;
        cancel?.Invoke(original.Intent);
        if (edit == null) show(Message(TerminalCredentialReceipt.Cancelled));
        else if (ValidateContinuation(original.Intent, original.Timestamp, current, show))
            show(Message(edit(original.Intent.Binding) ? TerminalCredentialReceipt.NotSent : TerminalCredentialReceipt.Stale));
    }

    private (TerminalCredentialIntent Intent, long Timestamp)? ConsumeMissing(Choice choice)
    {
        if (!OffersFallback(choice)) return null;
        var original = missing;
        missing = null;
        return original;
    }

    private bool ValidateContinuation(TerminalCredentialIntent intent, long timestamp,
        Func<TerminalCredentialAvailability> current, Action<string> show)
    {
        if (time.GetElapsedTime(timestamp) >= TimeSpan.FromSeconds(20))
        {
            show(Message(TerminalCredentialReceipt.Expired));
            return false;
        }
        var live = current();
        if (live.Binding == intent.Binding) return true;
        show(live.Reason ?? Message(TerminalCredentialReceipt.Stale));
        return false;
    }

    internal static TerminalCredentialKind? Shortcut(bool ctrl, bool shift, bool alt, bool altGr, char key) =>
        ctrl && shift && alt && !altGr ? key switch
        {
            'P' => TerminalCredentialKind.LoginPassword,
            'U' => TerminalCredentialKind.SuPassword,
            _ => null
        } : null;

    internal static string Message(TerminalCredentialReceipt outcome) => outcome switch
    {
        TerminalCredentialReceipt.Pending => "正在发送密码…",
        TerminalCredentialReceipt.Missing => "未保存所选密码。",
        TerminalCredentialReceipt.Unavailable => "所选密码不可用，未发送。",
        TerminalCredentialReceipt.Stale => "原终端或凭据已变化，密码未发送。",
        TerminalCredentialReceipt.Expired => "此次操作已过期，密码未发送。",
        TerminalCredentialReceipt.Cancelled => "已取消，密码未发送。",
        TerminalCredentialReceipt.Sent => "已发送，请查看终端结果。",
        TerminalCredentialReceipt.Unknown => "发送结果未知，请查看原终端。",
        _ => "密码未发送。"
    };
}
