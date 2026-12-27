using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Agent2SSHNative;

internal static class IndependentLocalEditor
{
    private const uint ReadData = 0x00000001;
    private const uint GenericRead = 0x80000000;
    private const uint GenericWrite = 0x40000000;
    private const uint OpenExisting = 3;
    private const uint OpenReparsePoint = 0x00200000;
    private const uint BackupSemantics = 0x02000000;
    private const uint Disk = 1;
    private const FileAttributes Unsupported = FileAttributes.ReparsePoint | FileAttributes.Device;

    internal static IndependentEditorContent Read(string path, TerminalFileEntry? openedFrom = null) =>
        WithLockedFile(path, false, (stream, info, identity) =>
        {
            if (openedFrom != null && (!openedFrom.Regular ||
                openedFrom.Size is { } listedSize && listedSize != (ulong)stream.Length ||
                openedFrom.ModifiedUnix is { } listedTime && listedTime != info.ModifiedUnix))
                throw new IOException("文件已变化，请刷新后重新选择。");
            return ReadLocked(stream, identity);
        });

    internal static void Write(string path, IndependentEditorContent expected, IndependentEditorContent content,
        Action checkCurrent, Action writing)
    {
        WithLockedFile(path, true, (stream, _, identity) =>
        {
            var current = ReadLocked(stream, identity);
            if (current.Sha256 != expected.Sha256 || current.FileIdentity != expected.FileIdentity)
                throw new IOException("文件已被外部修改或替换。草稿已保留，可重新读取原文件。");

            checkCurrent();
            writing();
            stream.Position = 0;
            stream.Write(content.Bytes);
            stream.SetLength(content.Bytes.Length);
            stream.Flush(flushToDisk: true);
            stream.Position = 0;
            if (ReadLocked(stream, identity).Sha256 != content.Sha256)
                throw new IOException("保存后读回的内容与草稿不同。");
            return true;
        });
    }

    private static IndependentEditorContent ReadLocked(FileStream stream, string identity)
    {
        long size = stream.Length;
        if (size > IndependentSftpRead.Limit) throw IndependentEditorText.TooLarge();
        var bytes = new byte[(int)size];
        stream.ReadExactly(bytes);
        if (stream.ReadByte() != -1) throw new IOException("文件在读取期间发生变化。");
        return new(bytes, identity);
    }

    private static T WithLockedFile<T>(string path, bool writable, Func<FileStream, FileInformation, string, T> operation)
    {
        // Keep the parent chain stable and inspect each reparse point itself.
        // The file handle then denies concurrent writers and replacement from the
        // digest comparison through the write/read-back.
        string absolute = Path.GetFullPath(path);
        if (absolute.StartsWith(@"\\.\", StringComparison.Ordinal) || absolute.StartsWith(@"\\?\", StringComparison.Ordinal))
            throw new IOException("只能编辑普通 Windows 文件路径。");
        var names = new Stack<string>();
        for (var parent = Directory.GetParent(absolute); parent != null; parent = parent.Parent)
            names.Push(parent.FullName);

        var parents = new Stack<SafeFileHandle>();
        try
        {
            foreach (var directory in names)
            {
                var handle = Open(directory, ReadData, FileShare.ReadWrite, OpenReparsePoint | BackupSemantics);
                parents.Push(handle);
                var directoryInfo = Info(handle);
                if ((directoryInfo.Attributes & (FileAttributes.Directory | Unsupported)) != FileAttributes.Directory)
                    throw new IOException("文件路径包含链接或不可用的目录。");
            }

            using var file = Open(absolute, writable ? GenericRead | GenericWrite : GenericRead,
                FileShare.Read, OpenReparsePoint | BackupSemantics);
            var info = Info(file);
            if ((info.Attributes & (FileAttributes.Directory | Unsupported)) != 0 || info.NumberOfLinks != 1 ||
                GetFileType(file) != Disk)
                throw new IOException("只能编辑普通文件。链接和设备不能写入。");
            using var stream = new FileStream(file, writable ? FileAccess.ReadWrite : FileAccess.Read);
            return operation(stream, info, info.Identity);
        }
        finally
        {
            while (parents.TryPop(out var handle)) handle.Dispose();
        }
    }

    private static SafeFileHandle Open(string path, uint access, FileShare share, uint flags)
    {
        string extended = path.StartsWith(@"\\", StringComparison.Ordinal) ? @"\\?\UNC\" + path[2..] : @"\\?\" + path;
        var handle = CreateFile(extended, access, share, IntPtr.Zero, OpenExisting, flags, IntPtr.Zero);
        if (!handle.IsInvalid) return handle;
        int error = Marshal.GetLastWin32Error();
        handle.Dispose();
        throw new IOException($"无法打开本机文件路径 · {new Win32Exception(error).Message}");
    }

    private static FileInformation Info(SafeFileHandle handle)
    {
        if (GetFileInformationByHandle(handle, out var info)) return info;
        throw new IOException($"无法读取本机文件标识 · {new Win32Exception(Marshal.GetLastWin32Error()).Message}");
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct FileInformation
    {
        internal FileAttributes Attributes;
        internal uint CreatedLow, CreatedHigh, AccessLow, AccessHigh, ModifiedLow, ModifiedHigh;
        internal uint VolumeSerial, SizeHigh, SizeLow, NumberOfLinks, FileIndexHigh, FileIndexLow;

        internal readonly string Identity => $"{VolumeSerial:x8}/{FileIndexHigh:x8}{FileIndexLow:x8}";
        internal readonly long ModifiedUnix =>
            DateTimeOffset.FromFileTime(((long)ModifiedHigh << 32) | ModifiedLow).ToUnixTimeSeconds();
    }

    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", ExactSpelling = true, CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string name, uint desiredAccess, FileShare shareMode,
        IntPtr securityAttributes, uint creationDisposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInformation information);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern uint GetFileType(SafeFileHandle file);
}
