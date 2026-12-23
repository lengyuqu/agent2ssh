using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// One named command. The daemon keys snippets by name and replaces the whole entry on
/// write, so a save that omits the description clears it instead of keeping the old one.
/// </summary>
internal sealed record SnippetParameter(string Name, string? Description = null, string? Default = null, bool Required = false);

internal sealed record Snippet(string Name, string Command, string? Description)
{
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? Favorite { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public SnippetParameter[]? Params { get; init; }

    internal bool FavoriteOn => Favorite == true;
    internal int ParameterCount => Params?.Length ?? 0;
    // A snippet's command often carries a credential, so the daemon keeps it out of
    // error messages; the list shows the name and description only.
    internal string Detail => (FavoriteOn ? "★ " : "") +
        (string.IsNullOrWhiteSpace(Description) ? Command : Description!) +
        (ParameterCount > 0 ? $" · {ParameterCount} 个参数" : "");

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

    /// <summary>Preview or run a snippet with parameters. Preview never dispatches; run validates
    /// the expected definition and every host before executing.</summary>
    internal Task<SnippetResolution> PreviewSnippetRun(Snippet snippet, string host, IReadOnlyDictionary<string, string> parameters,
        Snippet expected, bool force, CancellationToken ct) =>
        Manage<SnippetResolution>(HttpMethod.Post, "snippets/run", SnippetRunBody(snippet.Name, [host], parameters, true, expected, force), ct, readOnly: true, filesHttp);

    internal Task<SnippetRunResponse> RunSnippet(Snippet snippet, string host, IReadOnlyDictionary<string, string> parameters,
        Snippet expected, bool force, CancellationToken ct) =>
        Manage<SnippetRunResponse>(HttpMethod.Post, "snippets/run", SnippetRunBody(snippet.Name, [host], parameters, false, expected, force), ct, transport: filesHttp);

    private static JsonObject SnippetRunBody(string name, string[] hosts, IReadOnlyDictionary<string, string> parameters,
        bool preview, Snippet expected, bool force)
    {
        var map = new JsonObject();
        foreach (var pair in parameters) map[pair.Key] = pair.Value;
        return new JsonObject
        {
            ["name"] = name,
            ["hosts"] = new JsonArray(hosts.Select(host => (JsonNode)JsonValue.Create(host)!).ToArray()),
            ["params"] = map,
            ["preview"] = preview,
            ["source"] = "native",
            ["force"] = force,
            ["expected_snippet"] = JsonSerializer.SerializeToNode(expected, ReviewJson)
        };
    }
}

internal sealed record SnippetResolution(Snippet Snippet, string Command);
internal sealed record SnippetRunResponse(Guid RunId, ExecMultiBatch Result);
