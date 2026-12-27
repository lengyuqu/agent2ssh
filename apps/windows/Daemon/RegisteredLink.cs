using System;
using System.Text.Json;

namespace Agent2SSHNative;

internal static class RegisteredLink
{
    // Plain strings are exact aliases. A structured link must identify its
    // intended field; a misspelling must never silently select the first item.
    internal static string Field(string arguments, string field)
    {
        if (!arguments.AsSpan().TrimStart().StartsWith("{", StringComparison.Ordinal)) return arguments;
        using var document = JsonDocument.Parse(arguments);
        string? value = null;
        foreach (var property in document.RootElement.EnumerateObject())
        {
            if (!property.NameEquals(field)) continue;
            if (value != null || property.Value.ValueKind != JsonValueKind.String)
                throw new FormatException("登记服务定位参数无效。");
            value = property.Value.GetString();
        }
        return !string.IsNullOrWhiteSpace(value) ? value : throw new FormatException("缺少登记服务定位目标。");
    }
}
