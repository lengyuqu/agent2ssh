using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record IndependentSftpItem(string Id, string Host, string Operation, string Path,
    ExpectedExecRoute ExpectedRoute,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? OldPath = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? NewPath = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] bool Exclusive = false);

internal sealed record IndependentSftpBatch(Guid BatchId, IndependentSftpItem[] Items,
    string Source = "native", bool StopOnError = true)
{
    internal const int ItemLimit = 32;

    internal string? Outcome(SftpBatchReport report)
    {
        if (report.BatchId != BatchId || !report.Finished || report.Total != Items.Length ||
            report.Completed != report.Results.Length || report.Completed > Items.Length ||
            report.Successful != report.Results.Count(row => row.Ok) ||
            report.Failed != report.Completed - report.Successful ||
            report.Results.Where((row, index) => row.Index != index || row.Id != Items[index].Id ||
                row.Host != Items[index].Host || row.Operation != Items[index].Operation).Any() ||
            (report.Failed == 0 && report.Completed != Items.Length) || report.Failed > 1 ||
            report.Results.SkipLast(1).Any(row => !row.Ok))
            return null;

        var failure = report.Results.LastOrDefault(row => !row.Ok);
        if (report.Results.Any(row => row.Ok && (row.Result is not { ValueKind: System.Text.Json.JsonValueKind.Object } result ||
                !result.TryGetProperty("exit_code", out var code) || !code.TryGetInt32(out int exit) || exit != 0)))
            return null;
        if (failure == null) return $"操作已完成 · {report.Successful} 项";
        if (failure.Status >= 500 || failure.Error?.Code == "result_unknown")
            return null;
        return $"已完成 {report.Successful}/{Items.Length} 项 · {Items[failure.Index].Path} · {failure.Outcome}";
    }
}

internal sealed record IndependentSftpRead(string Path, ulong Offset, ulong NextOffset, bool Truncated,
    ulong? Size, ulong? ModifiedUnix, string ContentBase64, string Encoding, bool Utf8Text, string Sha256)
{
    internal const int Limit = 1024 * 1024;

    internal string Text(string expectedPath, TerminalFileEntry entry)
    {
        var bytes = Convert.FromBase64String(ContentBase64);
        if (Path != expectedPath || Offset != 0 || Encoding != "base64" ||
            bytes.Length > Limit || (ulong)bytes.Length != NextOffset ||
            !string.Equals(Convert.ToHexStringLower(SHA256.HashData(bytes)), Sha256, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("文件预览回执无效。");
        if (Truncated) throw new IOException("文件超过 1 MiB 预览上限。");
        if (Size != (ulong)bytes.Length || (entry.Size.HasValue && entry.Size != Size) ||
            (entry.ModifiedUnix is >= 0 && (ulong)entry.ModifiedUnix.Value != ModifiedUnix))
            throw new IOException("文件已变化，请刷新后重新选择。");
        if (!Utf8Text || bytes.AsSpan().Contains((byte)0))
            throw new IOException("只能预览普通 UTF-8 文本。");
        return new UTF8Encoding(false, true).GetString(bytes);
    }
}

internal sealed partial class DaemonClient
{
    internal bool SupportsIndependentSftp => Supports("sftp.managed_exchange_tree") &&
        Supports("sftp.file_ops") && Supports("sftp.metadata");
    internal bool SupportsIndependentSftpChanges => SupportsIndependentSftp &&
        Supports("sftp.batch.bound_route") && Supports("sftp.batch.stop_on_error");

    internal async Task<TerminalFileListing> ListIndependentSftp(SharedHostRoute route, string path,
        CancellationToken ct)
    {
        if (!SupportsIndependentSftp)
            throw new IOException("当前 daemon 不支持绑定 SSH 路由的独立文件浏览。");
        string host = route.Host.Name;
        var expectedRoute = route.Expectation;
        var resolved = await Manage<SftpResolvedPath>(HttpMethod.Post, "sftp/file",
            new { host, path, expectedRoute, action = "resolve", source = "native" }, ct, readOnly: true)
            .ConfigureAwait(false);
        if (string.IsNullOrEmpty(resolved.Path) || !resolved.Path.StartsWith('/'))
            throw new IOException("远端目录路径无效。");

        var entries = new List<TerminalFileEntry>();
        var names = new HashSet<string>(StringComparer.Ordinal);
        int? total = null;
        while (true)
        {
            var page = await Manage<SftpListPage>(HttpMethod.Post, "sftp/entries",
                new { host, path = resolved.Path, expectedRoute, offset = entries.Count, limit = 1000, source = "native" },
                ct, readOnly: true).ConfigureAwait(false);
            if (page.Path != resolved.Path || page.Offset != entries.Count ||
                page.NextOffset != entries.Count + page.Entries.Length || page.NextOffset > page.Total ||
                (total.HasValue && total != page.Total) ||
                (page.Entries.Length == 0 && page.NextOffset != page.Total))
                throw new IOException("远端目录内容已变化，请刷新。");
            total = page.Total;
            foreach (var entry in page.Entries)
            {
                if (!ManagedFileNames.IsRemoteName(entry.Name) || !names.Add(entry.Name))
                    throw new IOException("远端目录内容已变化，请刷新。");
                entries.Add(entry.ToFileEntry());
            }
            if (page.NextOffset == total) return new(resolved.Path, entries.ToArray());
        }
    }

    internal Task<IndependentSftpRead> ReadIndependentSftp(SharedHostRoute route, string path, CancellationToken ct)
    {
        if (!Supports("sftp.content.bound_route"))
            throw new IOException("当前 daemon 不支持绑定 SSH 路由的文件预览。");
        return Manage<IndependentSftpRead>(HttpMethod.Post, "sftp/read", new
        {
            host = route.Host.Name, path, expectedRoute = route.Expectation, offset = 0,
            maxBytes = IndependentSftpRead.Limit, timeoutSecs = 30, source = "native"
        }, ct, readOnly: true);
    }

    internal Task<SftpBatchReport> ChangeIndependentSftp(IndependentSftpBatch batch, Action sending,
        CancellationToken ct)
    {
        if (!SupportsIndependentSftpChanges)
            throw new IOException("当前 daemon 不支持绑定 SSH 路由的独立文件操作。");
        return Manage<SftpBatchReport>(HttpMethod.Post, "sftp/batch", batch, ct, transport: filesHttp,
            sending: sending);
    }
}
