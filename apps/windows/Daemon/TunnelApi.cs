using System;
using System.Collections.Generic;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// One port-forward rule as the daemon stores it. <see cref="BindPort"/> is the port the rule
/// was created with, not the port it listens on: a rule created with 0 keeps the 0 after the OS
/// or the server assigned a real one, and no HTTP route reports the assigned port.
/// </summary>
internal sealed record ForwardRule(Guid Id, string Host, string Direction, int BindPort,
    string TargetHost, int TargetPort, string? Name, string? GroupId, string? Via)
{
    internal bool Remote => Direction == "remote";

    /// <summary>The direction as an SSH flag, which is how a rule is usually described.</summary>
    internal string Arrow => Remote ? $"远端 -R {BindPort} → {TargetHost}:{TargetPort}"
        : $"本机 -L {BindPort} → {TargetHost}:{TargetPort}";

    internal string Detail => $"{Host} · {Arrow}{(Via == null ? "" : $" · 跳板 {Via}")}";

    internal string Label => string.IsNullOrWhiteSpace(Name) ? $"{Host} · {BindPort}" : Name!;
}

/// <summary>
/// The create body. The daemon deserializes into its own ForwardRule, so `id` is required by the
/// handler even though the documented minimum is five fields — a request without it answers 422.
/// A fresh id is therefore always sent, and the daemon replaces it with the rule it creates.
/// </summary>
internal sealed record ForwardRequest(Guid Id, string Host, string Direction, int BindPort,
    string TargetHost, int TargetPort,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Name = null);

/// <summary>
/// PW01. `/forwards` covers create, list, start, stop and delete. Live counters are a separate,
/// unimplemented contract: `forward_stats` is desktop-only and has no HTTP route, so the console
/// never infers a state or a byte count from the rule's presence.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<ForwardRule[]> Forwards(CancellationToken ct) => ReadReview<ForwardRule[]>("forwards", ct);

    /// <summary>Creates one rule. `via` is a query parameter; a `via` in the body is ignored.</summary>
    internal Task<ForwardRule> AddForward(ForwardRequest request, string? via, CancellationToken ct) =>
        Manage<ForwardRule>(HttpMethod.Post,
            via == null ? "forwards" : "forwards?via=" + Uri.EscapeDataString(via), request, ct);

    internal Task<JsonElement> StartForward(Guid id, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Post, $"forwards/{id:D}/start", null, ct);

    internal Task<JsonElement> StopForward(Guid id, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Post, $"forwards/{id:D}/stop", null, ct);

    internal Task<JsonElement> RemoveForward(Guid id, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Delete, $"forwards/{id:D}", null, ct);
}
