using System;
using System.Globalization;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal enum HostContextTab { Profile, Memory }

internal static class HostContextPages
{
    // The server rotates its cursor key after restore or when merging shifts existing offsets.
    // Only restart a continuation read, once, with the original binding and filters.
    internal static async Task<T> Read<T>(string? cursor, Func<string?, Task<T>> read, Action reset)
    {
        try { return await read(cursor); }
        catch (HostContextApiException ex) when (cursor != null && ex.Error.Code == "invalid_request")
        {
            reset();
            return await read(null);
        }
    }
}

internal static class HostContextCopy
{
    internal static string L(string chinese, string english) =>
        CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh" ? chinese : english;

    internal static string Identity(string value) => value switch
    {
        "root" => "root",
        "user" => L("普通用户", "regular user"),
        _ => L("未知", "unknown")
    };

    internal static string State(string value) => value switch
    {
        "available" => L("可用", "available"),
        "unavailable" => L("不可用", "unavailable"),
        _ => L("未知", "unknown")
    };

    internal static string ContextLabel => L("连接档案与共享记忆", "Connection profile and shared memory");
    internal static string ProfileLabel => L("连接档案", "Profile");
    internal static string MemoryLabel(ulong? count = null) =>
        L("共享记忆", "Memory") + (count is ulong n ? $" · {n}" : "");

    internal static string Summary(HostContextProfileSummary profile) =>
        $"{Identity(profile.Identity)} · sudo {State(profile.Sudo)} · su {State(profile.Su)}";
}

internal sealed class HostContextProfileDraft
{
    private string? draftBinding, currentBinding;
    private HostContextProfile? baseline, current;
    internal string Sudo { get; set; } = "unknown";
    internal string Su { get; set; } = "unknown";
    internal bool IsDirty => baseline is { } profile && (Sudo != profile.Sudo || Su != profile.Su);
    internal bool CanEdit => baseline != null && current != null && draftBinding == currentBinding;
    internal bool HasConflict => IsDirty && (!CanEdit || baseline?.Revision != current?.Revision);
    internal bool CanRebase => HasConflict && CanEdit;
    internal HostContextProfile? ConflictProfile => CanRebase ? current : null;

    internal void Observe(string? binding, HostContextProfile? profile)
    {
        currentBinding = binding;
        current = profile;
        if (!IsDirty) Discard();
    }

    internal void Discard()
    {
        draftBinding = currentBinding;
        baseline = current;
        Sudo = current?.Sudo ?? "unknown";
        Su = current?.Su ?? "unknown";
    }

    internal void Rebase()
    {
        if (!CanRebase) return;
        var draftSudo = Sudo != baseline?.Sudo ? Sudo : null;
        var draftSu = Su != baseline?.Su ? Su : null;
        Discard();
        Sudo = draftSudo ?? Sudo;
        Su = draftSu ?? Su;
    }

    internal HostContextProfileEdit? Prepare(string binding)
    {
        if (!IsDirty || baseline is not { } profile) return null;
        if (draftBinding != binding || draftBinding != currentBinding)
            throw new HostContextApiException(new("binding_conflict", null));
        if (!CanEdit || HasConflict)
            throw new HostContextApiException(new("revision_conflict", current?.Revision));
        return new(binding, profile.Revision, Sudo == profile.Sudo ? null : Sudo, Su == profile.Su ? null : Su);
    }
}

internal sealed record HostContextProfileEdit(string Binding, string Revision, string? Sudo, string? Su);
