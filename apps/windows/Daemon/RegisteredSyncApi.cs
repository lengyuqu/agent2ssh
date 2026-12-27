using System;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    internal async Task<RegisteredSyncPreview> ReadRegisteredSync(RegisteredManagementBinding target, CancellationToken ct)
    {
        RequireRegisteredSync(target);
        var diff = await RegisteredManagement<SshSyncDiff>(target, HttpMethod.Get, "ssh-sync/diff", ct).ConfigureAwait(false);
        return RegisteredSyncPreview.Create(target, diff);
    }

    internal async Task<RegisteredDoctorReport> ReadRegisteredDoctor(RegisteredManagementBinding target, CancellationToken ct)
    {
        RequireRegisteredSync(target);
        var report = await RegisteredManagement<RegisteredDoctorReport>(target, HttpMethod.Get, "doctor", ct).ConfigureAwait(false);
        report.Validate(target.Connection);
        return report;
    }

    internal async Task<RegisteredSyncReceipt> ExportRegisteredSync(RegisteredManagementBinding target,
        RegisteredSyncPreview reviewed, CancellationToken ct, Action sending)
    {
        RequireRegisteredSync(target);
        var latest = await ReadRegisteredSync(target, ct).ConfigureAwait(false);
        if (!latest.HasCompleteHosts || !reviewed.Matches(latest)) throw new RegisteredSyncChangedException(latest);
        var receipt = await RegisteredManagement<RegisteredSyncReceipt>(target, HttpMethod.Post, "ssh-sync/export",
            ct, new { }, sending).ConfigureAwait(false);
        reviewed.CheckReceipt(receipt);
        return receipt;
    }

    private static void RequireRegisteredSync(RegisteredManagementBinding target)
    {
        if (RegisteredSyncModel.Block(target) is { } problem) throw new InvalidOperationException(problem);
    }
}

internal sealed class RegisteredSyncChangedException(RegisteredSyncPreview latest)
    : InvalidOperationException(RegisteredSyncModel.PreviewChanged)
{
    internal RegisteredSyncPreview Latest { get; } = latest;
}
