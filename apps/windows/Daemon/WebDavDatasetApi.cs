using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record DatasetRoute(Guid LocalInstance, Guid ServiceInstance, string Prefix, string ServiceBinding, string Label)
{
    internal bool Local => Prefix.Length == 0;
}

internal sealed partial class DaemonClient
{
    internal static bool SupportsDataset(MonitorHealth health) =>
        health.Capabilities?.Contains(DatasetModel.Capability) == true && health.InstanceId.GetValueOrDefault() != Guid.Empty;

    internal async Task<DatasetRoute> BindLocalDataset(CancellationToken ct, MonitorHealth? expected = null)
    {
        var health = await ReadLocalMonitorHealth(ct, expected).ConfigureAwait(false);
        if (!SupportsDataset(health)) throw new MonitorReadException(MonitorIssue.Unsupported);
        var instance = health.InstanceId!.Value;
        return new(instance, instance, "", DatasetModel.Fingerprint(health.ConfigDir), "本机 daemon");
    }

    internal static DatasetRoute BindRegisteredDataset(RegisteredManagementBinding binding)
    {
        var selected = binding.Connection;
        if (!binding.Settings || !binding.Trusted) throw new MonitorReadException(MonitorIssue.Refused);
        if (!SupportsDataset(selected.Local) || !SupportsDataset(selected.Peer))
            throw new MonitorReadException(MonitorIssue.Unsupported);
        return new(selected.Local.InstanceId!.Value, selected.Peer.InstanceId!.Value, selected.Prefix,
            DatasetModel.Fingerprint(new { selected.Alias, selected.Registry.Revision, selected.Peer.ConfigDir }), binding.Label);
    }

    internal async Task<DatasetConfig?> DatasetConfigView(DatasetRoute route, CancellationToken ct)
    {
        try
        {
            var value = await DatasetRequest<DatasetConfig>(route, HttpMethod.Get, "config", null, ct).ConfigureAwait(false);
            value.ExpectedTarget.Check(route.ServiceInstance);
            return value;
        }
        catch (DaemonApiException error) when (error is { StatusCode: HttpStatusCode.PreconditionFailed, Code: "unsupported" })
        {
            return null;
        }
    }

    internal async Task<DatasetConfig> SaveDataset(DatasetRoute route, DatasetSettings settings, CancellationToken ct)
    {
        if (!route.Local) throw new MonitorReadException(MonitorIssue.Refused);
        var value = await DatasetRequest<DatasetConfig>(route, HttpMethod.Put, "config", settings, ct, mutating: true).ConfigureAwait(false);
        value.ExpectedTarget.Check(route.ServiceInstance);
        return value;
    }

    internal async Task<DatasetPlan> PlanDataset(DatasetRoute route, DatasetPlanRequest request, CancellationToken ct)
    {
        request.ExpectedTarget.Check(route.ServiceInstance);
        if (!DatasetModel.ValidScope(request.Scope)) throw new ArgumentException("至少选择一项同步范围。");
        var plan = await DatasetRequest<DatasetPlan>(route, HttpMethod.Post, "plan", request, ct).ConfigureAwait(false);
        plan.Check(request);
        return plan;
    }

    internal Task<DatasetReceipt> ApplyDataset(DatasetRoute route, DatasetApply request, Action sending, CancellationToken ct) =>
        DatasetRequest<DatasetReceipt>(route, HttpMethod.Post, "apply", request, ct, mutating: true, sending);

    internal Task<DatasetReceipt> ReadDatasetOperation(DatasetRoute route, Guid operation, CancellationToken ct) =>
        DatasetRequest<DatasetReceipt>(route, HttpMethod.Get, $"operations/{operation:D}", null, ct);

    internal async Task<DatasetStatus> ReadDatasetStatus(DatasetRoute route, CancellationToken ct)
    {
        var value = await DatasetRequest<DatasetStatus>(route, HttpMethod.Get, "status", null, ct).ConfigureAwait(false);
        value.ExpectedTarget?.Check(route.ServiceInstance);
        return value;
    }

    internal async Task<DatasetDownload> DownloadDataset(DatasetRoute route, DatasetDownloadRequest request, CancellationToken ct)
    {
        request.ExpectedTarget.Check(route.ServiceInstance);
        var value = await DatasetRequest<DatasetDownload>(route, HttpMethod.Post, "download", request, ct).ConfigureAwait(false);
        if (value.DownloadId == Guid.Empty || value.DatasetId == Guid.Empty || value.Objects < 0 || value.NeedsCredentials < 0)
            throw new InvalidDataException("WebDAV V2 下载回执无效。");
        return value;
    }

    internal async Task<DatasetLocalHistory> LocalDatasetHistory(DatasetRoute route, DatasetTarget target,
        CancellationToken ct, int? limit = null)
    {
        if (!route.Local) throw new MonitorReadException(MonitorIssue.Refused);
        target.Check(route.ServiceInstance);
        if (limit is < 1 or > 100) throw new ArgumentOutOfRangeException(nameof(limit));
        var result = await DatasetRequest<DatasetLocalHistory>(route, limit.HasValue ? HttpMethod.Put : HttpMethod.Get,
            "local-backups", limit.HasValue ? new { ExpectedTarget = target, Limit = limit } : null,
            ct, mutating: limit.HasValue).ConfigureAwait(false);
        if (result.Limit is < 1 or > 100 || result.Backups == null ||
            result.Backups.Any(row => row.DownloadId == Guid.Empty || !DatasetModel.ValidScope(row.Scope)))
            throw new InvalidDataException("WebDAV V2 本机备份列表无效。");
        return result;
    }

    internal async Task<DatasetBackups> ListDatasetBackups(DatasetRoute route, CancellationToken ct)
    {
        var result = await DatasetRequest<DatasetBackups>(route, HttpMethod.Get, "backups", null, ct).ConfigureAwait(false);
        if (result.Backups == null || result.Backups.Any(item => item.BackupId == Guid.Empty))
            throw new InvalidDataException("WebDAV V2 备份列表无效。");
        return result;
    }

    internal Task<DatasetUndo> UndoDataset(DatasetRoute route, DatasetUndoRequest request, Action sending, CancellationToken ct)
    {
        request.ExpectedTarget.Check(route.ServiceInstance);
        return DatasetRequest<DatasetUndo>(route, HttpMethod.Post, "undo", request, ct, mutating: true, sending);
    }

    private Task<T> DatasetRequest<T>(DatasetRoute route, HttpMethod method, string path, object? body,
        CancellationToken ct, bool mutating = false, Action? sending = null)
    {
        if (!Endpoint.IsLoopback) throw new MonitorReadException(MonitorIssue.Refused);
        return Manage<T>(method, route.Prefix + "webdav/v2/" + path, body, ct, readOnly: !mutating,
            workflowInstance: route.LocalInstance, sending: sending, serializer: DatasetModel.Json);
    }
}
