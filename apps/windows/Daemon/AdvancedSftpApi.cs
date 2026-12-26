using System;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record AdvancedSftpMetadata(string Path, string Name, string FileType, uint? Mode,
    string Permissions, string? LinkTarget, bool? LinkDangling, string? LinkError);
internal sealed record AdvancedSftpTarget(string Path, string CanonicalPath, string FileType, uint Mode,
    ulong? Size, uint? Uid, uint? Gid, ulong? ModifiedUnix);
internal sealed record AdvancedSftpStat(AdvancedSftpMetadata Metadata, AdvancedSftpTarget? Target);
internal sealed record AdvancedSftpStatReply(AdvancedSftpStat[] Entries);
internal sealed record AdvancedSftpSearchReply(string Path, string Pattern, bool Truncated, AdvancedSftpMetadata[] Entries);
internal sealed record AdvancedSftpResolveReply(string Path);
internal sealed record AdvancedSftpGrant(Guid Grant);
internal sealed record AdvancedSftpCommitReply(AdvancedSftpCommitItem[] Items);
internal sealed record AdvancedSftpCommitItem(string Path, AdvancedSftpMetadata? Metadata, bool Verified, string? Problem);

internal sealed class AdvancedSftpApi(DaemonClient daemon, Guid terminal)
{
    internal const string Capability = "sftp.terminal.advanced";
    private string Route => $"sftp/terminal/{terminal:D}/advanced";

    internal Task<AdvancedSftpStatReply> Stat(string[] paths, CancellationToken ct) =>
        daemon.AdvancedSftp<AdvancedSftpStatReply>(Route, new { operation = "stat", paths }, ct);

    internal Task<AdvancedSftpSearchReply> Search(string path, string pattern, CancellationToken ct) =>
        daemon.AdvancedSftp<AdvancedSftpSearchReply>(Route, new { operation = "search", path, pattern }, ct);

    internal Task<AdvancedSftpMetadata> ReadLink(string path, CancellationToken ct) =>
        daemon.AdvancedSftp<AdvancedSftpMetadata>(Route, new { operation = "readlink", path }, ct);

    internal Task<AdvancedSftpResolveReply> Resolve(string path, CancellationToken ct) =>
        daemon.AdvancedSftp<AdvancedSftpResolveReply>(Route, new { operation = "resolve", path }, ct);

    internal Task<AdvancedSftpGrant> Prepare(AdvancedSftpTarget[] targets, uint mode, CancellationToken ct) =>
        daemon.AdvancedSftp<AdvancedSftpGrant>(Route, new { operation = "prepare_chmod", targets, mode }, ct);

    internal Task<AdvancedSftpCommitReply> Commit(Guid grant, CancellationToken ct) =>
        daemon.AdvancedSftp<AdvancedSftpCommitReply>(Route, new { operation = "commit_chmod", grant }, ct, readOnly: false);
}

internal sealed partial class DaemonClient
{
    internal Task<T> AdvancedSftp<T>(string path, object body, CancellationToken ct, bool readOnly = true) =>
        Manage<T>(HttpMethod.Post, path, body, ct, readOnly, filesHttp);
}
