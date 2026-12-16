using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;

namespace Agent2SSHNative;

// libghostty-vt 1.1.0, include/ghostty/vt/{build_info,terminal,formatter}.h.
// Shared by the WinUI host and the headless VT tests.
internal static partial class Ghostty
{
    private const string Library = "ghostty-vt.dll";
    internal const string ExpectedVersion = "1.1.0";
    internal const int OutOfSpace = -3;

    [LibraryImport(Library, EntryPoint = "ghostty_version")]
    internal static partial nint Version();

    [LibraryImport(Library, EntryPoint = "ghostty_terminal_new")]
    internal static partial int Create(nint allocator, out nint terminal, ushort columns, ushort rows);

    [LibraryImport(Library, EntryPoint = "ghostty_terminal_free")]
    internal static partial void Free(nint terminal);

    [LibraryImport(Library, EntryPoint = "ghostty_terminal_vt_write")]
    internal static unsafe partial void Write(nint terminal, byte* data, nuint length);

    [LibraryImport(Library, EntryPoint = "ghostty_formatter_terminal_new")]
    internal static partial int CreateFormatter(nint allocator, out nint formatter, nint terminal);

    [LibraryImport(Library, EntryPoint = "ghostty_formatter_format_buf")]
    internal static unsafe partial int Format(nint formatter, byte* buffer, nuint capacity, out nuint length);

    [LibraryImport(Library, EntryPoint = "ghostty_formatter_free")]
    internal static partial void FreeFormatter(nint formatter);

    internal static (string Version, string Path) Inspect()
    {
        string localPath = Path.Combine(AppContext.BaseDirectory, Library);
        if (!File.Exists(localPath))
            throw new FileNotFoundException($"缺少终端库  {localPath}");

        string? version = Marshal.PtrToStringUTF8(Version());
        using var current = Process.GetCurrentProcess();
        string path = current.Modules.Cast<ProcessModule>().Single(module =>
            Library.Equals(module.ModuleName, StringComparison.OrdinalIgnoreCase)).FileName;
        if (!StringComparer.OrdinalIgnoreCase.Equals(path, localPath))
            throw new InvalidOperationException($"终端库加载位置异常  {path}");
        if (version != ExpectedVersion)
            throw new InvalidOperationException($"终端库版本为 {version}，需要 {ExpectedVersion}。");
        return (version, path);
    }

    internal static string[] ReadSample()
    {
        using var terminal = new VtSession(48, 2);
        terminal.Feed("Loading...\r\u001b[2KHello, Windows 11!\r\n你好，原生终端！"u8);
        string screen = terminal.Text();
        string[] lines = screen.TrimEnd().Split('\n').Select(line => line.TrimEnd()).ToArray();
        if (lines is not ["Hello, Windows 11!", "你好，原生终端！"])
            throw new InvalidDataException($"Ghostty 回读内容不符  {screen}");
        return lines;
    }

    internal static void Check(int status, string operation)
    {
        if (status != 0)
            throw new InvalidOperationException($"{operation}失败（Ghostty {status}）");
    }
}
