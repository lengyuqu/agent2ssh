using System;
using System.IO;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record IndependentEditorTarget(IndependentFileLocation Location, TerminalFileEntry Entry, string Path)
{
    internal string Label => Location.Endpoint.Route is { } route
        ? $"{route.Host.Name} · {route.Address} · {Path}" : $"本机 Windows · {Path}";

    internal async Task<IndependentEditorContent> Read(bool verifySelection, CancellationToken ct)
    {
        if (!Entry.Regular)
            throw new IOException("只能编辑普通文件。链接和目录不能写入。");
        if (Location.Endpoint.Route is not { } route)
            return await Task.Run(() => IndependentLocalEditor.Read(Path, verifySelection ? Entry : null), ct)
                .ConfigureAwait(false);

        var client = Location.Client ?? throw new IOException("原 daemon 已失效。");
        await client.VerifyIndependentEditorDirectory(route, Location.Directory, ct).ConfigureAwait(false);
        var reply = await client.ReadIndependentSftp(route, Path, ct).ConfigureAwait(false);
        if (reply.Truncated || reply.Size > IndependentSftpRead.Limit) throw IndependentEditorText.TooLarge();
        if (reply.Path != Path || reply.Offset != 0 || reply.Encoding != "base64")
            throw new IOException("SSH 文件读取回执无效。");
        var bytes = Convert.FromBase64String(reply.ContentBase64);
        var result = new IndependentEditorContent(bytes);
        if (bytes.Length > IndependentSftpRead.Limit || reply.NextOffset != (ulong)bytes.Length ||
            reply.Size != (ulong)bytes.Length || !string.Equals(reply.Sha256, result.Sha256, StringComparison.OrdinalIgnoreCase))
            throw new IOException("SSH 文件读取回执不完整或摘要不符。");
        if (verifySelection && (Entry.Size is { } size && size != reply.Size ||
            Entry.ModifiedUnix is >= 0 && (ulong)Entry.ModifiedUnix.Value != reply.ModifiedUnix))
            throw new IOException("文件已变化，请刷新后重新选择。");
        if (!reply.Utf8Text) throw new IOException("文件含二进制数据或编码无效。只能编辑 UTF-8 文本。");
        await client.VerifyIndependentEditorDirectory(route, Location.Directory, ct).ConfigureAwait(false);
        return result;
    }

    internal async Task<bool> Write(IndependentEditorDraft draft, IndependentEditorContent attempt,
        Action checkCurrent, Action writing, CancellationToken ct)
    {
        checkCurrent();
        if (Location.Endpoint.Route is not { } route)
        {
            await Task.Run(() => IndependentLocalEditor.Write(Path, draft.Baseline, attempt, checkCurrent, writing), ct)
                .ConfigureAwait(false);
            return true;
        }

        var client = Location.Client ?? throw new IOException("原 daemon 已失效。");
        var latest = await Read(false, ct).ConfigureAwait(false);
        draft.RequireBaseline(latest);
        var reply = await client.WriteIndependentEditor(route, Path, attempt.Bytes, draft.Baseline.Sha256, () =>
        {
            checkCurrent();
            writing();
        }, ct).ConfigureAwait(false);
        return reply.Confirms(Path, attempt.Bytes);
    }
}
