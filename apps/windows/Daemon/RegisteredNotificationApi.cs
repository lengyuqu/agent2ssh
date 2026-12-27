using System;
using System.Linq;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    internal async Task VerifyRegisteredNotificationAccess(RegisteredActivityBinding scope, string? host,
        ExpectedExecRoute? expectedRoute, CancellationToken ct)
    {
        if (scope.EventIssue != null)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
        var target = scope.Target;
        var access = ValidateActivityInventory(await MonitorGet<RegisteredActivityInventory>(target.Prefix + "access",
            target.Local.InstanceId, ct).ConfigureAwait(false));
        if (access.NonFile != true)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
        if (host != null && expectedRoute != null &&
            (RegisteredConnectionSnapshot.Create(target, access.SshHosts, access.Routes, null).Find(host)?.Route is not { } route ||
                !RegisteredConnectionOperation.SameRoute(route, expectedRoute)))
            throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
        await VerifyActivityBinding(target, ct).ConfigureAwait(false);
    }

    internal async Task<Approval[]> ReadRegisteredNotificationApprovals(RegisteredActivityBinding scope, string? host,
        ExpectedExecRoute? expectedRoute, CancellationToken ct)
    {
        await VerifyRegisteredNotificationAccess(scope, host, expectedRoute, ct).ConfigureAwait(false);
        var target = scope.Target;
        var rows = await MonitorGet<Approval[]>(target.Prefix + "approvals", target.Local.InstanceId, ct).ConfigureAwait(false);
        if (rows.Any(row => row is not { Host.Length: > 0, Command: not null, Status.Length: > 0 } ||
            row.Id == Guid.Empty || row.RequestedAt == default || row.TtlSecs < 0))
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        return rows;
    }

    internal async Task<bool> RegisteredNotificationGatePaused(RegisteredActivityBinding scope, CancellationToken ct)
    {
        var target = scope.Target;
        return (await MonitorGet<GateStatus>(target.Prefix + "gate", target.Local.InstanceId, ct).ConfigureAwait(false)).Paused;
    }

    private sealed record RegisteredNotificationReceipt([property: JsonRequired] bool Ok);

    internal async Task DecideRegisteredNotification(RegisteredActivityBinding scope, Guid id, bool approve,
        CancellationToken ct, Action sending)
    {
        if (scope.EventIssue != null || !scope.PeerSupports("approval.notification_instance"))
            throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
        var target = scope.Target;
        var reply = await Manage<RegisteredNotificationReceipt>(HttpMethod.Post,
            $"{target.Prefix}approvals/{id:D}/{(approve ? "approve" : "reject")}", new { }, ct,
            workflowInstance: target.Local.InstanceId, approvalInstance: target.Peer.InstanceId, sending: sending).ConfigureAwait(false);
        if (!reply.Ok) throw new RegisteredNotificationException(RegisteredNotificationProblem.Unavailable);
    }
}
