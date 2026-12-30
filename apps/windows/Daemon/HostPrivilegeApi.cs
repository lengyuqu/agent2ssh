using System;
using System.IO;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    internal IDesktopHostPrivilegeAdapter? CreateHostPrivilegeAdapter() =>
        Endpoint.IsLoopback && DiscoveryInstanceId is { } instance && Supports(DesktopPrivilege.Hosts)
            ? new LocalHostPrivilegeAdapter(this, instance) : null;

    private sealed class LocalHostPrivilegeAdapter(DaemonClient client, Guid instance) : IDesktopHostPrivilegeAdapter
    {
        private const string Route = "desktop/host-privileges";

        public string Instance { get; } = instance.ToString("D");

        public async Task<DesktopHostCredentials> ReadHost(string host, CancellationToken ct) =>
            new(await client.Manage<HostPrivilegeStateV1>(HttpMethod.Post, Route + "/state", new { host }, ct,
                readOnly: true, workflowInstance: instance, serializer: DesktopPrivilege.Json,
                redactDiagnostics: true, verify: Verify).ConfigureAwait(false));

        public async Task<HostEntry> SaveHost(HostEntry? original, HostEntry profile, string? password, string? passphrase,
            string? expectedRevision, SuPasswordActionV1 action, string? replacement, CancellationToken ct)
        {
            var saved = await client.Manage<HostEntry>(HttpMethod.Put, Route, new
            {
                write = HostWrite(original, profile, password, passphrase),
                action,
                expectedRevision,
                replacement
            }, ct, workflowInstance: instance, serializer: DesktopPrivilege.Json,
                redactDiagnostics: true, verify: Verify).ConfigureAwait(false);
            if (saved.Name != profile.Name || saved.Host != profile.Host)
                throw new ManagementResultUnknownException(new InvalidDataException("主机凭据写入回执与提交不符。"));
            client.BackupConfigurationChanged?.Invoke(client, "主机配置变更");
            return saved;
        }

        private Task Verify(CancellationToken ct) => client.VerifyDesktopPrivilege(this, DesktopPrivilege.Hosts, ct);
    }
}
