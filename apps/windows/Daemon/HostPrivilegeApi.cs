using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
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

        public async Task<DesktopHostCredentials> ReadHost(string host, CancellationToken ct)
        {
            var state = await client.Manage<HostPrivilegeStateV1>(HttpMethod.Post, Route + "/state", new { host }, ct,
                readOnly: true, workflowInstance: instance, serializer: DesktopPrivilege.Json,
                redactDiagnostics: true, verify: Verify).ConfigureAwait(false);
            if (state.Host != host || string.IsNullOrWhiteSpace(state.Revision))
                throw new InvalidDataException("无法核对当前主机的 su 密码状态。");
            return new(state);
        }

        public async Task<HostEntry> SaveHost(HostEntry? original, HostEntry profile, string? password, string? passphrase,
            string? expectedRevision, SuPasswordActionV1 action, string? replacement, CancellationToken ct)
        {
            HostEntry saved;
            try
            {
                saved = await client.Manage<HostEntry>(HttpMethod.Put, Route, new
                {
                    write = HostWrite(original, profile, password, passphrase),
                    action,
                    expectedRevision,
                    replacement
                }, ct, workflowInstance: instance, serializer: DesktopPrivilege.Json,
                    redactDiagnostics: true, verify: Verify).ConfigureAwait(false);
                if (saved.Name != profile.Name || saved.Host != profile.Host)
                    throw new ManagementResultUnknownException(new InvalidDataException("主机凭据写入回执与提交不符。"));
            }
            catch (ManagementResultUnknownException error)
            {
                var observation = await ObserveAfterUncertainWrite(original, profile, expectedRevision, ct).ConfigureAwait(false);
                throw new ManagementResultUnknownException(error, observation);
            }

            try { await Verify(ct).ConfigureAwait(false); }
            catch (Exception error) when (ReadbackUnavailable(error, ct))
            {
                throw new ManagementResultUnknownException(new IOException("主机凭据写入回执的原实例无法复核。"),
                    "无法核对原 daemon，未确认这次写入。");
            }
            client.BackupConfigurationChanged?.Invoke(client, "主机配置变更");
            return saved;
        }

        private async Task<string> ObserveAfterUncertainWrite(HostEntry? original, HostEntry submitted,
            string? revision, CancellationToken ct)
        {
            using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
            budget.CancelAfter(TimeSpan.FromSeconds(8));
            try
            {
                // Bind the inventory read at the daemon too, in case it restarts after health.
                var hosts = await client.Manage<HostEntry[]>(HttpMethod.Get, "hosts", null, budget.Token,
                    readOnly: true, workflowInstance: instance, redactDiagnostics: true, verify: Verify).ConfigureAwait(false);
                bool renamed = original != null && original.Name != submitted.Name;
                string target = await ObserveHost(hosts, submitted, renamed ? null : revision, "目标别名", "提交的资料", budget.Token)
                    .ConfigureAwait(false);
                string? previous = renamed
                    ? await ObserveHost(hosts, original!, revision, "原别名", "提交前的资料", budget.Token).ConfigureAwait(false) : null;
                await Verify(budget.Token).ConfigureAwait(false);
                return previous == null ? target : $"{target}\n{previous}";
            }
            catch (Exception error) when (ReadbackUnavailable(error, ct))
            {
                return "暂时无法从原 daemon 核对主机清单和 su 状态。";
            }
        }

        private async Task<string> ObserveHost(HostEntry[] hosts, HostEntry reference, string? revision, string label,
            string comparison, CancellationToken ct)
        {
            var profile = hosts.SingleOrDefault(host => host.Name == reference.Name);
            HostPrivilegeStateV1? state;
            try { state = (await ReadHost(reference.Name, ct).ConfigureAwait(false)).Privilege; }
            catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.NotFound) { state = null; }
            if (state == null && profile == null) return $"{label}当前不存在。";
            if (state == null || profile == null) return $"{label}的清单和 su 状态暂不一致。";

            bool sameProfile = (profile with { Tags = null }) == (reference with { Tags = null }) &&
                (profile.Tags ?? []).SequenceEqual(reference.Tags ?? []);
            string stateLabel = state.SuPassword switch
            {
                CredentialStateV1.Configured => "已配置",
                CredentialStateV1.NotConfigured => "未配置",
                _ => "不可用"
            };
            string revisionLabel = revision == null ? "" : state.Revision == revision ? "，修订未变" : "，修订已变化";
            return $"{label}当前资料与{comparison}{(sameProfile ? "一致" : "不同")}，su 密码{stateLabel}{revisionLabel}。";
        }

        private static bool ReadbackUnavailable(Exception error, CancellationToken ct) => !ct.IsCancellationRequested &&
            error is not DaemonInstanceChangedException &&
            error is HttpRequestException or IOException or JsonException or InvalidDataException or KeyNotFoundException or
                InvalidOperationException or OperationCanceledException;

        private Task Verify(CancellationToken ct) => client.VerifyDesktopPrivilege(this, DesktopPrivilege.Hosts, ct);
    }
}
