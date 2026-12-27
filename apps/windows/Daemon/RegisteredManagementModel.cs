using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;

namespace Agent2SSHNative;

internal sealed record RegisteredManagementBinding(RegisteredConnectionBinding Connection,
    HostEntry[] Hosts, bool PrivateManagement, bool Settings, bool Trusted, bool NonFile,
    bool Advanced, bool Files, bool ServiceManagement)
{
    internal const string SettingsCapability = RegisteredSettingsBinding.Capability;
    internal const string NonFileCapability = "remote.workflow.non_file";
    internal const string AdvancedCapability = "remote.workflow.advanced";
    internal string Label => Connection.Label;
    internal bool Both(string capability) => Connection.Local.Capabilities?.Contains(capability) == true &&
        PeerSupports(capability);
    internal bool PeerSupports(string capability) => Connection.Peer.Capabilities?.Contains(capability) == true;

    internal bool CanExtendSettings => Settings && Trusted && Both(SettingsCapability) &&
        Both("remote.workflow.extended_settings");
    internal bool CanWebDav => Settings && Trusted && Both(SettingsCapability) &&
        Both("webdav.sync") && Both("webdav.expected_target");
    internal bool CanResident => NonFile && Both(NonFileCapability);
    internal bool CanLocalExec => Trusted && CanResident && Advanced &&
        Both(AdvancedCapability) && PeerSupports("local-environments.list");
    internal bool CanPolicies => Connection.CanReadStatus && PeerSupports("approval.policy_editor");
    internal bool CanProxies => Connection.CanReadStatus && PeerSupports("proxies.write");
    internal bool CanWriteProxies => CanProxies && Trusted;
    internal bool CanWritePolicies => CanPolicies && Trusted;

    internal string? RouteBlock(string tool) => tool switch
    {
        "credentials" or "prompts" or "team" or "templates" or "sync" or "ssh_doctor" when !CanExtendSettings =>
            "需要两端支持扩展设置、完整管理权限和可信连接。",
        "keys" when !PrivateManagement || !Trusted || !Both(RegisteredKeyBinding.Capability) => Unsupported,
        "connections" when !Connection.CanReadStatus => Unsupported,
        "recordings" when !Settings || !Trusted || !Both(SettingsCapability) => Unsupported,
        "snapshots" when !Settings || !Both(SettingsCapability) || !PeerSupports("config.snapshots") => Unsupported,
        "activity" or "tunnels" when !CanResident => Unsupported,
        "containers" when !ServiceManagement || !Both("remote.workflow.service_management") ||
            !PeerSupports("containers.discover") => Unsupported,
        "ssh_sftp_ls" when !Files || !PeerSupports("sftp.terminal") => Unsupported,
        "proxies" when !CanProxies => Unsupported,
        "policies" when !CanPolicies => Unsupported,
        "resident" when !CanResident => Unsupported,
        "local_exec" when !CanLocalExec => Unsupported,
        "webdav" or "webdav-push" when !CanWebDav =>
            "WebDAV 需要双方 daemon 支持目标绑定、完整管理权限以及 HTTPS 或回环登记地址。",
        _ => null
    };

    internal const string Unsupported = "该登记服务缺少此功能所需的能力或权限。";
}

internal enum RegisteredWebDavAction { Save, Test, Push, Pull, RestoreDownload, RestoreLatest }

internal sealed record RegisteredWebDavDownload(RegisteredConnectionBinding Binding,
    WebDavTarget Target, DesktopWebDavPullResult Result)
{
    internal bool Matches(RegisteredConnectionBinding binding, WebDavTarget target) =>
        Binding.SameTarget(binding) && Target == target;
}

internal static class RegisteredManagementModel
{
    internal const string Stale = "登记服务、实例、登记版本或已保存目标已变化。请重新选择并核对。";
    internal const string MenuId = "MenuRegisteredManagement";

    internal static bool Delegated(string tool) => tool is "keys" or "connections" or "recordings" or
        "snapshots" or "activity" or "tunnels" or "containers" or "ssh_sftp_ls" or "palette" or "team" or "templates" or "sync" or "ssh_doctor" or "credentials" or "prompts";

    internal static string? WebDavBlock(DesktopWebDavConfigView view, RegisteredWebDavAction action)
    {
        if (action == RegisteredWebDavAction.Save) return null;
        if (!view.Configured) return "请先保存登记服务的 WebDAV 地址和路径。";
        if (!WebDavModel.TryUploadDestination(view.Target, out var destination) ||
            !TrustedDestination(destination))
            return "WebDAV 备份地址需要 HTTPS 或回环 HTTP。";
        return action == RegisteredWebDavAction.Test ? null : WebDavModel.UploadBlock(view);
    }

    internal static bool TrustedDestination(Uri? destination) => destination != null &&
        (destination.Scheme == "https" || destination.Scheme == "http" && destination.IsLoopback);

    internal static void CheckWebDavView(DesktopWebDavConfigView view)
    {
        if (view.Url == null || view.RemotePath == null || view.Status == null)
            throw new InvalidDataException("登记服务返回的 WebDAV 配置不完整。");
    }

    internal static string? StringArgument(JsonElement arguments, string key)
    {
        if (arguments.ValueKind == JsonValueKind.Undefined || !arguments.TryGetProperty(key, out var value))
            return null;
        if (value.ValueKind != JsonValueKind.String || string.IsNullOrWhiteSpace(value.GetString()))
            throw new ArgumentException($"无效的 {key} 参数。");
        return value.GetString();
    }

    internal static JsonElement Arguments(string raw)
    {
        if (raw.Length == 0) return default;
        using var document = JsonDocument.Parse(raw);
        var value = document.RootElement;
        if (value.ValueKind != JsonValueKind.Object ||
            value.EnumerateObject().GroupBy(property => property.Name, StringComparer.Ordinal).Any(group => group.Count() > 1))
            throw new ArgumentException("导航参数应为字段唯一的 JSON 对象。");
        return value.Clone();
    }

    internal static HostProxy? FindProxy(HostProxy[] proxies, HostEntry[] hosts, string? id, string? host)
    {
        if (host != null)
        {
            var hostId = hosts.FirstOrDefault(item => item.Name == host)?.ProxyId;
            if (string.IsNullOrEmpty(hostId) || id != null && id != hostId)
                throw new InvalidOperationException("该主机的代理关联已变化。");
            id = hostId;
        }
        if (id == null) return null;
        return proxies.FirstOrDefault(proxy => proxy.Id == id) ??
            throw new InvalidOperationException("该代理已从登记服务移除。");
    }

    internal static bool LocalTarget(string? id) => id == "local" ||
        id is { Length: > 6 } && id.StartsWith("local:", StringComparison.Ordinal);

    internal static bool AuditMatches(AuditEntry entry, ExecRequest request) =>
        request.ChangeId != null && entry.ChangeId == request.ChangeId && entry.Host == request.Host &&
        entry.Command == request.Command && entry.Source == "native-remote";

    internal static bool DefinitiveRefusal(Exception error)
    {
        if (error is not HttpRequestException { StatusCode: >= HttpStatusCode.BadRequest and < HttpStatusCode.InternalServerError })
            return false;
        if (error is not DaemonApiException api) return true;
        if (api.Details is { ValueKind: JsonValueKind.Object } info)
        {
            if (info.TryGetProperty("outcome_unknown", out var outcome) && outcome.ValueKind == JsonValueKind.True)
                return false;
            if (info.TryGetProperty("dispatched", out var dispatched)) return dispatched.ValueKind == JsonValueKind.False;
        }
        return api.Code is not ("exec_outcome_unknown" or "exec_timeout" or "process_stopped");
    }
}
