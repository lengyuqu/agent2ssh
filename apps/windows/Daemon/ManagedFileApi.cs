using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>File-name rules shared by the daemon API layer and the WinUI workspace, so the
/// shared-core live harness compiles without pulling the whole App UI.</summary>
internal static class ManagedFileNames
{
    internal static bool IsRemoteName(string name) =>
        name.Length > 0 && name is not ("." or "..") && !name.Contains('/') && !name.Any(char.IsControl);
}

/// <summary>One entry of a remote directory page (`POST /sftp/entries`). `file_type` is the
/// daemon's SFTP attribute vocabulary: directory / file / symlink / fifo / character device /
/// block device / socket / unknown.</summary>
internal sealed record SftpRemoteEntry(string Name, string FileType, string? Path = null, ulong? Size = null,
    ulong? ModifiedUnix = null)
{
    internal TerminalFileEntry ToFileEntry()
    {
        string kind = FileType switch
        {
            "directory" => "directory",
            "file" => "regular",
            "symlink" => "symlink",
            _ => "other"
        };
        long? modified = ModifiedUnix is { } value && value <= (ulong)long.MaxValue ? (long)value : null;
        return new TerminalFileEntry(Name, kind, kind == "regular" ? Size : null, modified);
    }
}

/// <summary>One page of `POST /sftp/entries`; offsets are entry counts, not bytes.</summary>
internal sealed record SftpListPage(string Path, int Offset, int NextOffset, int Total, bool Truncated,
    SftpRemoteEntry[] Entries);

internal sealed record SftpResolveRequest(string Host, string Path, string Action = "resolve", string Source = "native",
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ExpectedExecRoute? ExpectedRoute = null);

internal sealed record SftpResolvedPath(string Path);

internal sealed record SftpEntriesRequest(string Host, string Path, int Offset, int Limit = 1000,
    string Source = "native",
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ExpectedExecRoute? ExpectedRoute = null);

internal sealed record SftpMkdirBody(string Host, string Path, bool Exclusive = true, string Source = "native",
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ExpectedExecRoute? ExpectedRoute = null);

internal sealed partial class DaemonClient
{
    /// <summary>Canonicalizes a remote directory (`sftp.file_ops`). The daemon audits this as a
    /// read-only resolve; it never lists or changes files.</summary>
    internal async Task<string> ResolveRemotePath(string host, string path, CancellationToken ct,
        ExpectedExecRoute? route = null)
    {
        if (!Supports("sftp.file_ops"))
            throw new IOException("当前 daemon 未声明 sftp.file_ops，无法解析远端目录。");
        var resolved = await Manage<SftpResolvedPath>(HttpMethod.Post, "sftp/file",
            new SftpResolveRequest(host, path, ExpectedRoute: route), ct, readOnly: true).ConfigureAwait(false);
        if (string.IsNullOrEmpty(resolved.Path) || !resolved.Path.StartsWith('/'))
            throw new IOException("远端目录路径无效。");
        return resolved.Path;
    }

    /// <summary>Reads one bounded page of a remote directory (`sftp.metadata`).</summary>
    internal Task<SftpListPage> RemoteEntries(string host, string path, int offset, CancellationToken ct,
        ExpectedExecRoute? route = null) =>
        Manage<SftpListPage>(HttpMethod.Post, "sftp/entries", new SftpEntriesRequest(host, path, offset, ExpectedRoute: route), ct,
            readOnly: true);

    /// <summary>Plans against a canonicalized remote directory: resolves the path, then walks
    /// every entry page. Any offset/total drift refuses the listing so a changing directory is
    /// re-previewed instead of silently copied in a different shape.</summary>
    internal async Task<TerminalFileListing> ListRemoteTerminalFiles(string host, string path, CancellationToken ct,
        ExpectedExecRoute? route = null)
    {
        if (!Supports("sftp.metadata"))
            throw new IOException("当前 daemon 未声明 sftp.metadata，无法读取远端目录。");
        string directory = await ResolveRemotePath(host, path, ct, route).ConfigureAwait(false);
        var entries = new List<TerminalFileEntry>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        int? expectedTotal = null;
        while (true)
        {
            ct.ThrowIfCancellationRequested();
            var page = await RemoteEntries(host, directory, entries.Count, ct, route).ConfigureAwait(false);
            if (page.Path != directory || page.Offset != entries.Count || page.NextOffset != page.Offset + page.Entries.Length ||
                page.NextOffset > page.Total || (expectedTotal != null && expectedTotal != page.Total))
                throw new IOException("目录内容已变化，请重新预览。");
            expectedTotal = page.Total;
            foreach (var entry in page.Entries)
            {
                if (!ManagedFileNames.IsRemoteName(entry.Name) || !seen.Add(entry.Name))
                    throw new IOException("目录内容已变化，请重新预览。");
                entries.Add(entry.ToFileEntry());
            }
            if (page.NextOffset == page.Total) break;
            if (page.Entries.Length == 0) throw new IOException("目录内容已变化，请重新预览。");
        }
        return new TerminalFileListing(directory, entries.ToArray());
    }

    /// <summary>Creates a remote directory without merging an existing one (`sftp.mkdir_exclusive`).
    /// A 5xx or lost reply is wrapped as unknown rather than replayed as a second exclusive mkdir.</summary>
    internal async Task MkdirExclusive(string host, string path, CancellationToken ct,
        ExpectedExecRoute? route = null)
    {
        if (!Supports("sftp.mkdir_exclusive"))
            throw new IOException("当前 daemon 未声明 sftp.mkdir_exclusive，无法并行创建目录。");
        var result = await Manage<ExecResult>(HttpMethod.Post, "sftp/mkdir",
            new SftpMkdirBody(host, path, ExpectedRoute: route), ct, transport: filesHttp).ConfigureAwait(false);
        if (result.ExitCode != 0)
            throw new IOException(string.IsNullOrWhiteSpace(result.Stderr) ? "创建目录失败。" : result.Stderr.Trim());
    }

    internal async Task<string> ManagedRemoteFingerprint(SharedHostRoute route, string path, CancellationToken ct)
    {
        var result = await Manage<TerminalDirectoryFingerprint>(HttpMethod.Post, "sftp/file",
            new SftpResolveRequest(route.Host.Name, path, Action: "fingerprint", ExpectedRoute: route.Expectation),
            ct, transport: filesHttp, readOnly: true).ConfigureAwait(false);
        return result.Sha256 ?? throw new IOException("目标文件缺少内容摘要。");
    }

    /// <summary>Re-reads the daemon's live host/jump/proxy configuration and refuses when any
    /// frozen route no longer resolves to the same connection. Runs before every batch dispatch.</summary>
    internal async Task VerifySharedHostRoutes(SharedHostRoute[] routes, CancellationToken ct)
    {
        await Verify(ct).ConfigureAwait(false);
        var hosts = await Hosts(ct).ConfigureAwait(false);
        var proxies = routes.Any(route => route.Proxies.Length > 0)
            ? await Proxies(ct).ConfigureAwait(false) : [];
        if (!routes.All(route => route.Matches(hosts, proxies)))
            throw new IOException("主机、跳板或代理配置已变化，请重新选择目标。");
    }
}
