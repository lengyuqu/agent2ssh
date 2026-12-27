using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    private sealed record RegisteredTeamImportReceipt([property: JsonRequired] int HostsAdded,
        [property: JsonRequired] int HostsSkipped, [property: JsonRequired] int HostsUpdated,
        [property: JsonRequired] bool RiskRulesImported, [property: JsonRequired] bool PlaybooksImported);

    internal async Task<JsonElement> ExportRegisteredTeam(RegisteredManagementBinding target, CancellationToken ct)
    {
        var bundle = await RegisteredTeamRequest<JsonElement>(target, HttpMethod.Get, "config/export", ct).ConfigureAwait(false);
        RegisteredTeamModel.CheckBundle(bundle, exporting: true);
        return bundle;
    }

    internal async Task<RegisteredTeamPreview> PreviewRegisteredTeam(RegisteredManagementBinding target,
        RegisteredTeamInput input, CancellationToken ct)
    {
        var before = await ExportRegisteredTeam(target, ct).ConfigureAwait(false);
        var delta = await RegisteredTeamDelta(target, input.Bundle, ct).ConfigureAwait(false);
        var after = await ExportRegisteredTeam(target, ct).ConfigureAwait(false);
        if (!JsonElement.DeepEquals(before, after))
            throw new InvalidOperationException("登记服务配置在读取差异期间已变化，请重新预览。");
        return new(input, after, delta);
    }

    internal async Task<ConfigImportResult> ImportRegisteredTeam(RegisteredManagementBinding target,
        RegisteredTeamPreview plan, CancellationToken ct, Action sending)
    {
        var wire = await RegisteredTeamRequest<RegisteredTeamImportReceipt>(target, HttpMethod.Post, "config/import", ct,
            plan.Input.Bundle, sending).ConfigureAwait(false);
        var receipt = new ConfigImportResult(wire.HostsAdded, wire.HostsSkipped, wire.HostsUpdated,
            wire.RiskRulesImported, wire.PlaybooksImported);
        if (!RegisteredTeamModel.MatchesReceipt(plan, receipt))
            throw new ManagementResultUnknownException(new InvalidDataException("导入回执与已确认差异不符。"));
        return receipt;
    }

    internal async Task<string> ObserveRegisteredTeamImport(RegisteredManagementBinding target,
        RegisteredTeamPreview plan, CancellationToken ct)
    {
        var actual = await PreviewRegisteredTeam(target, plan.Input, ct).ConfigureAwait(false);
        return RegisteredTeamModel.ObserveImport(plan, actual);
    }

    internal async Task<ConfigTemplateInfo[]> ReadRegisteredTeamTemplates(RegisteredManagementBinding target, CancellationToken ct)
    {
        RegisteredTeamModel.RequireAccess(target, templates: true);
        var items = await RegisteredTeamRequest<ConfigTemplateInfo[]>(target, HttpMethod.Get, "config/templates", ct).ConfigureAwait(false);
        if (items.Any(row => row is not { Id.Length: > 0, Name.Length: > 0, Description: not null, Files.Length: > 0 } ||
            row.Files.Any(string.IsNullOrWhiteSpace) || row.Files.Distinct(StringComparer.Ordinal).Count() != row.Files.Length) ||
            items.Select(row => row.Id).Distinct(StringComparer.Ordinal).Count() != items.Length)
            throw new InvalidDataException("登记服务返回的模板列表不完整。");
        return items;
    }

    internal async Task<ConfigSnapshotInfo[]> ReadRegisteredTeamSnapshots(RegisteredManagementBinding target, CancellationToken ct)
    {
        RegisteredTeamModel.RequireAccess(target, templates: true);
        var binding = target.Connection;
        var items = await ReadRegisteredSettings(new(binding.Alias, binding.Registry.Revision, binding.Local,
            binding.Peer, target.Settings, target.Trusted), recordings: false, ct).ConfigureAwait(false);
        return items.Snapshots;
    }

    internal async Task<ConfigTemplateApplyResponse> ApplyRegisteredTeamTemplate(RegisteredManagementBinding target,
        ConfigTemplateInfo template, CancellationToken ct, Action sending)
    {
        RegisteredTeamModel.RequireAccess(target, templates: true);
        var reply = await RegisteredTeamRequest<ConfigTemplateApplyResponse>(target, HttpMethod.Post, "config/templates/apply", ct,
            new { template_id = template.Id }, sending).ConfigureAwait(false);
        RegisteredTeamModel.CheckTemplateReceipt(template, reply);
        return reply;
    }

    private async Task<ConfigDiffPreview> RegisteredTeamDelta(RegisteredManagementBinding target, JsonElement bundle, CancellationToken ct)
    {
        var delta = await RegisteredTeamRequest<ConfigDiffPreview>(target, HttpMethod.Post, "config/import/preview", ct, bundle)
            .ConfigureAwait(false);
        RegisteredTeamModel.CheckDelta(delta, bundle);
        return delta;
    }

    private async Task<T> RegisteredTeamRequest<T>(RegisteredManagementBinding target, HttpMethod method, string path,
        CancellationToken ct, object? body = null, Action? sending = null)
    {
        RegisteredTeamModel.RequireAccess(target);
        var binding = target.Connection;
        if (!Endpoint.IsLoopback || binding.Local.InstanceId is not { } instance || binding.Peer.InstanceId == instance)
            throw new DaemonInstanceChangedException();
        bool sent = false;
        try
        {
            return await Manage<T>(method, binding.Prefix + path, body, ct, readOnly: sending == null,
                transport: filesHttp, workflowInstance: instance, sending: () =>
                {
                    ct.ThrowIfCancellationRequested();
                    sending?.Invoke();
                    sent = true;
                }).ConfigureAwait(false);
        }
        catch (Exception error) when (sent && sending != null &&
            (error is OperationCanceledException or JsonException or InvalidDataException ||
             path == "config/import" && error is DaemonApiException { StatusCode: HttpStatusCode.BadRequest }))
        {
            // Import can return 400 after writing hosts and before writing the TOML files.
            throw new ManagementResultUnknownException(error);
        }
    }
}
