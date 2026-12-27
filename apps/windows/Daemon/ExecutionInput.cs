using System;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;

namespace Agent2SSHNative;

internal enum ExecutionOutputUnit { Bytes, Mebibytes }

internal static class ExecutionInput
{
    internal const int RequestBodyLimit = 2 * 1024 * 1024;
    internal const int Mebibyte = 1024 * 1024;
    internal const long MaxOutputBytes = 4096L * Mebibyte;
    internal const int BackgroundOutputLimit = Mebibyte;

    internal static bool TryParseOutputLimit(string text, ExecutionOutputUnit unit, out long? bytes)
    {
        bytes = null;
        text = text.Trim();
        if (text.Length == 0) return true;
        long multiplier = unit == ExecutionOutputUnit.Bytes ? 1 : Mebibyte;
        if (!long.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out long amount) ||
            amount < 1 || amount > MaxOutputBytes / multiplier) return false;
        bytes = amount * multiplier;
        return true;
    }

    internal static bool TryFormatOutputLimit(long? bytes, ExecutionOutputUnit unit, out string text)
    {
        text = "";
        if (bytes is not { } value) return true;
        long divisor = unit == ExecutionOutputUnit.Bytes ? 1 : Mebibyte;
        if (value % divisor != 0) return false;
        text = (value / divisor).ToString(CultureInfo.InvariantCulture);
        return true;
    }

    internal static bool RequestFits<T>(T request, JsonSerializerOptions json) =>
        JsonSerializer.SerializeToUtf8Bytes(request, json).Length <= RequestBodyLimit;
}

internal sealed class ExecutionStdinFile
{
    internal const int PreviewByteLimit = 4096;
    private static readonly UTF8Encoding Utf8 = new(false, true);
    private const FileAttributes NonRegularAttributes = FileAttributes.Directory | FileAttributes.Device;
    private readonly byte[] bytes;
    private readonly FileRevision revision;
    internal string Path { get; }
    internal string Text { get; }
    internal int ByteCount => bytes.Length;
    internal bool PreviewIsPartial => bytes.Length > PreviewByteLimit;

    internal string Preview
    {
        get
        {
            int count = Math.Min(bytes.Length, PreviewByteLimit);
            // A prefix can end inside a Unicode scalar. Exclude that scalar without
            // changing the saved text or manufacturing a replacement character.
            while (count < bytes.Length && (bytes[count] & 0xc0) == 0x80) count--;
            return Utf8.GetString(bytes, 0, count);
        }
    }

    private ExecutionStdinFile(string path, byte[] bytes, FileRevision revision)
    {
        Path = path;
        this.bytes = bytes;
        this.revision = revision;
        try { Text = Utf8.GetString(bytes); }
        catch (DecoderFallbackException)
        {
            throw new InvalidDataException("标准输入文件必须是有效的 UTF-8 文本。");
        }
    }

    internal static ExecutionStdinFile Load(string path)
    {
        string fullPath = System.IO.Path.GetFullPath(path);
        var (bytes, revision) = Read(fullPath);
        return new(fullPath, bytes, revision);
    }

    internal bool IsCurrent()
    {
        try
        {
            var (currentBytes, currentRevision) = Read(Path);
            return revision == currentRevision && currentBytes.AsSpan().SequenceEqual(bytes);
        }
        catch (IOException) { return false; }
        catch (InvalidDataException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }

    private static (byte[] Bytes, FileRevision Revision) Read(string path)
    {
        // A typed path can name device namespaces or a UNC pipe. Avoid opening those
        // before checking the handle's type, since some special files can block on open.
        if (path.StartsWith(@"\\.\", StringComparison.Ordinal) ||
            path.StartsWith(@"\\?\", StringComparison.Ordinal) ||
            (path.StartsWith(@"\\", StringComparison.Ordinal) &&
                path.Split('\\', StringSplitOptions.RemoveEmptyEntries) is [_, var share, ..] &&
                share.Equals("pipe", StringComparison.OrdinalIgnoreCase)) ||
            (File.GetAttributes(path) & NonRegularAttributes) != 0)
            throw new InvalidDataException("请选择普通文件作为标准输入。");

        using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read,
            bufferSize: 4096, FileOptions.SequentialScan);
        var before = Revision(file.SafeFileHandle);
        if (file.Length > ExecutionInput.RequestBodyLimit)
            throw new InvalidDataException("标准输入文件超过 2 MiB，请选择更小的文件。");
        byte[] bytes = new byte[(int)file.Length];
        file.ReadExactly(bytes);
        if (file.ReadByte() != -1 || before != Revision(file.SafeFileHandle))
            throw new InvalidDataException("标准输入文件在读取时已变化，请重新选择。");
        return (bytes, before);
    }

    private static FileRevision Revision(SafeFileHandle handle)
    {
        if (GetFileType(handle) != 1 || !GetFileInformationByHandle(handle, out var info) ||
            (info.Attributes & NonRegularAttributes) != 0)
            throw new InvalidDataException("请选择普通文件作为标准输入。");
        return new(info.VolumeSerialNumber, info.IndexHigh, info.IndexLow, info.CreationTime, info.LastWriteTime);
    }

    private readonly record struct FileRevision(uint Volume, uint IndexHigh, uint IndexLow,
        FileTimestamp Created, FileTimestamp Modified);

    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct FileTimestamp(uint Low, uint High);

    [StructLayout(LayoutKind.Sequential)]
    private struct FileInformation
    {
        internal FileAttributes Attributes;
        internal FileTimestamp CreationTime;
        internal FileTimestamp LastAccessTime;
        internal FileTimestamp LastWriteTime;
        internal uint VolumeSerialNumber;
        internal uint SizeHigh;
        internal uint SizeLow;
        internal uint NumberOfLinks;
        internal uint IndexHigh;
        internal uint IndexLow;
    }

    [DllImport("kernel32.dll")]
    private static extern uint GetFileType(SafeFileHandle file);

    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInformation information);
}
