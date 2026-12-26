using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed class HealthCollectionUnknownException : IOException;

internal sealed partial class DaemonClient
{
    private const string HealthCollectionCapability = "health.collect.bound_routes";
    private const string HealthSnapshotPath = "health-snapshot";
    private const string HealthAccessPath = "remote-workflow/access";

    private sealed record HealthAccess(bool NonFile, [property: JsonRequired] HealthTarget[] Routes);
    private sealed record HealthPostFailure(string? Code);

    internal async Task<HealthServiceBinding> BindHealthService(string? alias, string? revision,
        HealthServiceBinding? prior, CancellationToken ct)
    {
        var local = await ReadLocalMonitorHealth(ct, prior?.Local).ConfigureAwait(false);
        if (alias == null) return new(null, null, "", local, local);
        if (local.InstanceId is not { } instance || instance == Guid.Empty)
            throw new MonitorReadException(MonitorIssue.Unsupported);
        if (revision == null || prior != null && (alias != prior.Alias || revision != prior.RegistryRevision))
            throw new MonitorReadException(MonitorIssue.Changed);
        if (prior == null)
        {
            var bound = await BindMonitor(local, alias, revision, ct).ConfigureAwait(false);
            return new(alias, revision, bound.Prefix, local, bound.Remote);
        }

        var remote = await MonitorGet<MonitorHealth>(prior.Prefix + "health", local.InstanceId, ct).ConfigureAwait(false);
        ValidateMonitorHealth(remote);
        var current = new HealthServiceBinding(alias, revision, prior.Prefix, local, remote);
        if (!prior.Matches(current)) throw new MonitorReadException(MonitorIssue.Changed);
        return current;
    }

    internal async Task<HealthSnapshot> ReadHealthSnapshot(HealthServiceBinding binding, CancellationToken ct)
    {
        var snapshot = await MonitorGet<HealthSnapshot>(binding.Prefix + HealthSnapshotPath, binding.Local.InstanceId, ct)
            .ConfigureAwait(false);
        if (!snapshot.IsAbsent && !snapshot.IsValid) throw new MonitorReadException(MonitorIssue.InvalidResponse);
        await ReadLocalMonitorHealth(ct, binding.Local).ConfigureAwait(false);
        return snapshot;
    }

    internal async Task<HealthCollectionOptions> ReadHealthCollectionOptions(HealthServiceBinding binding, CancellationToken ct)
    {
        if (binding.Local.Capabilities?.Contains(HealthCollectionCapability) != true ||
            binding.Target.Capabilities?.Contains(HealthCollectionCapability) != true ||
            binding.Local.InstanceId is not { } localId || localId == Guid.Empty ||
            binding.Target.InstanceId is not { } targetId || targetId == Guid.Empty)
            throw new MonitorReadException(MonitorIssue.Unsupported);
        var path = binding.Alias == null ? HealthAccessPath : binding.Prefix + "access";
        var access = await MonitorGet<HealthAccess>(path, localId, ct).ConfigureAwait(false);
        if (!access.NonFile) throw new MonitorReadException(MonitorIssue.Refused);
        if (access.Routes == null || access.Routes.Any(route => route == null || string.IsNullOrWhiteSpace(route.Host) ||
            route.Profiles is not { Length: > 0 and <= 5 } || route.Profiles.Any(profile => profile == null ||
                string.IsNullOrWhiteSpace(profile.Name) || string.IsNullOrWhiteSpace(profile.Host)) ||
            route.Profiles[0].Name != route.Host || route.Proxies == null || route.Proxies.Any(proxy => proxy == null)) ||
            access.Routes.Select(route => route.Host).Distinct(StringComparer.Ordinal).Count() != access.Routes.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        return new(binding, access.Routes.OrderBy(route => route.Host, StringComparer.Ordinal).ToArray());
    }

    internal async Task ValidateHealthCollectionPlan(HealthCollectionPlan plan, CancellationToken ct)
    {
        var previous = plan.Binding;
        var binding = await BindHealthService(previous.Alias, previous.RegistryRevision, previous, ct)
            .ConfigureAwait(false);
        var current = await ReadHealthCollectionOptions(binding, ct).ConfigureAwait(false);
        if (!plan.Matches(current)) throw new MonitorReadException(MonitorIssue.Changed);
    }

    internal async Task<HealthSnapshot> CollectHealth(HealthCollectionPlan plan)
    {
        var binding = plan.Binding;
        using var budget = new CancellationTokenSource(TimeSpan.FromSeconds(plan.TimeoutSecs + 25));
        using var request = new HttpRequestMessage(HttpMethod.Post, binding.Prefix + HealthSnapshotPath)
        {
            Content = JsonContent.Create(plan.Request(), options: ReviewJson)
        };
        request.Headers.Add("x-agent2ssh-workflow-instance", binding.Local.InstanceId!.Value.ToString("D"));
        try
        {
            // The timeout is per probe. The ordinary management transport has a 45-second budget.
            using var response = await filesHttp.SendAsync(request, budget.Token).ConfigureAwait(false);
            if (!response.IsSuccessStatusCode)
            {
                var error = await response.Content.ReadFromJsonAsync<HealthPostFailure>(ReviewJson, budget.Token)
                    .ConfigureAwait(false);
                if (HealthRejection(response.StatusCode, error?.Code) is { } issue)
                    throw new MonitorReadException(issue);
                throw new HealthCollectionUnknownException();
            }

            var snapshot = await response.Content.ReadFromJsonAsync<HealthSnapshot>(ReviewJson, budget.Token).ConfigureAwait(false);
            if (snapshot == null || !snapshot.Matches(plan)) throw new HealthCollectionUnknownException();
            return snapshot;
        }
        catch (Exception error) when (error is HttpRequestException or OperationCanceledException or ObjectDisposedException or
            JsonException or NotSupportedException || error is IOException and not (MonitorReadException or HealthCollectionUnknownException))
        {
            throw new HealthCollectionUnknownException();
        }
    }

    // A relay can report remote_registry_changed after forwarding and collecting.
    internal static MonitorIssue? HealthRejection(HttpStatusCode status, string? code) => (status, code) switch
    {
        (HttpStatusCode.Conflict, "route_changed" or "instance_changed") => MonitorIssue.Changed,
        (HttpStatusCode.Forbidden or HttpStatusCode.Unauthorized, _) => MonitorIssue.Refused,
        (HttpStatusCode.NotImplemented or HttpStatusCode.NotFound or HttpStatusCode.MethodNotAllowed, _) => MonitorIssue.Unsupported,
        _ => null
    };

    internal static async Task<HealthDoctorCheck[]> RunLocalDoctor(CancellationToken ct)
    {
        var cli = Path.Combine(AppContext.BaseDirectory, "tools", "agent2ssh.exe");
        if (!File.Exists(cli)) throw new FileNotFoundException("找不到随包 CLI");
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budget.CancelAfter(TimeSpan.FromSeconds(20));
        var json = await Cli(cli, budget.Token, "doctor", "--json").ConfigureAwait(false);
        return HealthDoctorSummary.Parse(json);
    }
}
