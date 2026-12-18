using System;
using System.IO;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// One named command. The daemon keys snippets by name and replaces the whole entry on
/// write, so a save that omits the description clears it instead of keeping the old one.
/// </summary>
internal sealed record Snippet(string Name, string Command, string? Description)
{
    // A snippet's command often carries a credential, so the daemon keeps it out of
    // error messages; the list shows the name and description only.
    internal string Detail => string.IsNullOrWhiteSpace(Description) ? Command : Description!;

    internal string SingleLine => Command.ReplaceLineEndings(" ⏎ ");

    public override string ToString() => Name;
}

internal sealed partial class DaemonClient
{
    internal Task<Snippet[]> Snippets(CancellationToken ct) => ReadReview<Snippet[]>("snippets", ct);

    /// <summary>Writes one snippet and returns the whole list the daemon reports afterwards.</summary>
    internal Task<Snippet[]> SaveSnippet(Snippet snippet, CancellationToken ct) =>
        Manage<Snippet[]>(HttpMethod.Post, "snippets", snippet, ct);

    /// <summary>Removes one snippet; the daemon answers with whether a name was removed.</summary>
    internal Task<bool> DeleteSnippet(string name, CancellationToken ct) =>
        Manage<bool>(HttpMethod.Delete, $"snippets/{Uri.EscapeDataString(name)}", null, ct);
}
