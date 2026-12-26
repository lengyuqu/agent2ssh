using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

internal static class WorkspaceTransferModel
{
    internal static bool Owns(FileTransferBinding binding, FileTransferBinding? current) =>
        current != null && binding.Matches(current);

    internal static bool OnDaemon(FileTransferBinding binding, string endpoint, int pid) =>
        binding.DaemonPid == pid && string.Equals(binding.Endpoint, endpoint, StringComparison.Ordinal);

    internal static string Dispatch(TransferFile file) => file.DaemonObserved ? "daemon 已接收" :
        file.Attempts == 0 ? "未派发" : "已发出请求，尚无接收凭据";

    internal static string Dispatch(ManagedFileRow row) => row.Transfer != null ? "daemon 已接收" :
        row.State is ManagedFileState.Waiting or ManagedFileState.Cancelled ? "未派发" :
        row.State is ManagedFileState.Submitting or ManagedFileState.Unknown ? "已尝试派发，尚无接收凭据" :
        "尚无接收凭据";

    internal static int ActiveCount(IEnumerable<TransferTask> serial, IEnumerable<ManagedFileBatchRun> managed) =>
        serial.DistinctBy(task => task.Id).Count(task => task.IsRunning) +
        managed.DistinctBy(run => run.Plan.Id).Count(run => run.Running);

    internal static string Bytes(ulong? bytes, ulong? total) => bytes is null ? "" :
        total is null ? $" · {bytes:N0} B" : $" · {bytes:N0} / {total:N0} B";
}
