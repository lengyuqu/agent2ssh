using System;
using Agent2SSHNative;

internal static class WebDavQuickSyncTests
{
    internal static void Verify()
    {
        var baseline = new DesktopWebDavStatus(true, true, "upload", true, null,
            "2026-12-27T08:00:00Z", 1200, "/fixtures/backup.json", null, null, null);
        var ready = new DesktopWebDavConfigView(true, true, "http://127.0.0.1:48001/dav",
            "fixture", "/fixtures/backup.json", true, true, baseline);

        Check(WebDavModel.UploadBlock(ready) == null, "saved upload is ready");
        Check(WebDavModel.UploadBlock(ready with { Configured = false })!.Contains("尚未配置"), "missing configuration");
        Check(WebDavModel.UploadBlock(ready with { Enabled = false })!.Contains("尚未启用"), "disabled configuration");
        Check(WebDavModel.UploadBlock(ready with { SyncPasswordConfigured = false })!.Contains("同步加密密码"), "missing sync secret");
        Check(WebDavModel.TryUploadDestination(ready.Target, out var uri) &&
            uri!.AbsoluteUri == "http://127.0.0.1:48001/dav/fixtures/backup.json", "server prefix and saved path");
        Check(!WebDavModel.TryUploadDestination(ready.Target with { Url = "http://user:secret@127.0.0.1" }, out _),
            "unsafe URL credentials");
        Check(!WebDavModel.TryUploadDestination(ready.Target with { RemotePath = "http://127.0.0.1:48002/elsewhere" }, out _),
            "absolute path must not substitute another server");
        Check(!WebDavModel.TryUploadDestination(ready.Target with { RemotePath = "/backup?t=secret" }, out _),
            "query string is not exposed as a remote file path");

        Check(!WebDavModel.FormEdited(ready.Target, ready.Target, false, false), "unchanged draft");
        foreach (var changed in new[]
        {
            ready.Target with { Url = "http://127.0.0.1:48003/dav" },
            ready.Target with { Username = "" },
            ready.Target with { RemotePath = "other.json" },
            ready.Target with { Enabled = false }
        })
            Check(WebDavModel.FormEdited(ready.Target, changed, false, false), "changed form fields");
        Check(WebDavModel.FormEdited(ready.Target, ready.Target, true, false), "typed credentials count as edits");
        Check(WebDavModel.FormEdited(ready.Target, ready.Target, false, true), "clearing credentials counts as edit");

        var latest = baseline with { LastSyncAt = "2026-12-27T08:01:00Z" };
        var same = ready with { Status = latest };
        Check(WebDavModel.SameUploadConfig(ready, same), "readback status is separate from the saved target");
        Check(!WebDavModel.SameUploadConfig(ready, same with { Username = "other" }), "credential account changed");
        Check(!WebDavModel.SameUploadConfig(ready, same with { SyncPasswordConfigured = false }), "credential availability changed");
        Check(!WebDavModel.SameUploadConfig(ready, same with { RemotePath = "/other.json" }), "saved path changed");
        Check(WebDavModel.UploadConfirmed(ready.Target, latest), "matching daemon upload response");
        Check(!WebDavModel.UploadConfirmed(ready.Target, latest with { LastRemotePath = "/other.json" }), "wrong upload path in response");
        Check(!WebDavModel.UploadConfirmed(ready.Target, latest with { LastAction = "download" }), "download is not an upload confirmation");
        Check(WebDavModel.DescribeUploadReadback(ready, ready).Contains("未发现"), "old success is not evidence of the new upload");
        Check(WebDavModel.DescribeUploadReadback(ready, same).Contains("缺少可关联的回执"), "new status cannot identify a lost response");
        Check(WebDavModel.DescribeUploadReadback(ready, same with { RemotePath = "/other.json" }).Contains("配置发生变化"),
            "readback cannot use a replacement target");
        var sync = latest with { LastAction = "sync", LastUploadedBytes = null, SyncEffect = "received", SyncState = "in_sync" };
        Check(!WebDavModel.UploadConfirmed(ready.Target, sync) && WebDavModel.SyncConfirmed(ready.Target, sync),
            "a successful sync can have no PUT");
        Check(WebDavModel.DescribeUploadReadback(ready, ready with { Status = sync }).Contains("缺少可关联的回执"),
            "sync readback does not confirm this request");
        Check(!WebDavModel.SyncConfirmed(ready.Target, sync with { LastRemotePath = "other" }) &&
            !WebDavModel.SyncConfirmed(ready.Target, sync with { LastSuccess = false }), "sync requires success and exact target");
        Check(WebDavModel.Effect(sync).Contains("云端 → 本机") &&
            WebDavModel.Effect(sync with { SyncEffect = "unchanged" }).Contains("无需上传") &&
            WebDavModel.Effect(latest with { SyncEffect = "merged" }).Contains("双向合并"), "localized sync directions");
        foreach (string state in new[] { "in_sync", "local_ahead", "diverged", "unknown" })
            Check(!WebDavModel.DescribeStatus(sync with { SyncState = state }).Contains(state), "translated state " + state);
        var conflict = new DaemonApiException("conflict", System.Net.HttpStatusCode.Conflict, "webdav_sync_conflict");
        var locked = new DaemonApiException("locked", System.Net.HttpStatusCode.Conflict, "credential_store_locked");
        Check(WebDavModel.DescribeActionError(conflict, "恢复").Contains("同步冲突") &&
            WebDavModel.DescribeActionError(locked, "恢复").Contains("已锁定") &&
            AutoBackupWrite.Refused(conflict) && AutoBackupWrite.Refused(locked), "409 conflict and vault lock are definitive");
        Check(!WebDavModel.DescribeActionError(new DaemonApiException("409", System.Net.HttpStatusCode.Conflict), "恢复")
            .Contains("已锁定"), "an unknown 409 is not a vault lock");
        var comparison = WebDavModel.DescribeComparison(new(["policy.toml"], ["hosts.json"], ["host-context.v1.json"], 2, 3));
        Check(comparison.Contains("仅本机有") && comparison.Contains("仅备份有") && comparison.Contains("档案 2") &&
            comparison.Contains("条目 3"), "download comparison report");
        Console.WriteLine("PASS WebDAV quick sync draft, target, upload response and read-only reconciliation");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"WebDAV quick sync: {message}");
    }
}
