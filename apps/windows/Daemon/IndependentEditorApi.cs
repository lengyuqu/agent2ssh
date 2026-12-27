using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record IndependentSftpWrite(string Path, ulong Size, string Sha256, bool Replaced,
    bool? Verified, string? VerificationError)
{
    internal bool Confirms(string path, byte[] bytes) => Path == path && Size == (ulong)bytes.Length &&
        Replaced && Verified == true && VerificationError == null &&
        string.Equals(Sha256, IndependentEditorText.Digest(bytes), StringComparison.OrdinalIgnoreCase);
}

internal sealed partial class DaemonClient
{
    internal bool SupportsIndependentEditor => SupportsIndependentSftp && Supports("sftp.content.bound_route");

    internal async Task VerifyIndependentEditorDirectory(SharedHostRoute route, string directory, CancellationToken ct)
    {
        var result = await Manage<SftpResolvedPath>(HttpMethod.Post, "sftp/file", new
        {
            host = route.Host.Name, path = directory, expectedRoute = route.Expectation,
            action = "resolve", source = "native"
        }, ct, readOnly: true).ConfigureAwait(false);
        if (result.Path != directory)
            throw new IOException("原 SSH 目录已变化。请刷新文件列表后重新打开。");
    }

    internal Task<IndependentSftpWrite> WriteIndependentEditor(SharedHostRoute route, string path, byte[] bytes,
        string expectedSha256, Action sending, CancellationToken ct)
    {
        if (!SupportsIndependentEditor || bytes.Length > IndependentSftpRead.Limit)
            throw new IOException("当前 daemon 不支持此编辑请求，或内容超过 1 MiB。");
        return Manage<IndependentSftpWrite>(HttpMethod.Post, "sftp/write", new
        {
            host = route.Host.Name, path, expectedRoute = route.Expectation, expectedSha256,
            contentBase64 = Convert.ToBase64String(bytes), append = false, verify = true,
            timeoutSecs = 30, source = "native"
        }, ct, transport: filesHttp, sending: sending);
    }

    internal static bool IndependentEditorWriteRefused(Exception error) =>
        error is TerminalFileRateLimitException ||
        error is DaemonApiException api &&
        (api.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or HttpStatusCode.Locked
            or HttpStatusCode.TooManyRequests ||
            api.StatusCode == HttpStatusCode.Conflict && api.Code == "route_changed" ||
            api.StatusCode == HttpStatusCode.BadRequest &&
            (api.Code is "sftp_conflict" or "sftp_not_found" ||
             api.Message.StartsWith("remote file content conflict:", StringComparison.Ordinal) ||
             api.Message.StartsWith("remote file creation or replacement conflict:", StringComparison.Ordinal) ||
             api.Message.StartsWith("remote file parent changed before replacement", StringComparison.Ordinal)));
}
