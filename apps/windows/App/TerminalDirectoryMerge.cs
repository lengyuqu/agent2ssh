using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

namespace Agent2SSHNative;

internal enum DirectoryMergeChoice { Skip, Overwrite, KeepBoth }

internal sealed record DirectoryMergeRow(int? Parent, string Relative, string Source, TerminalFileEntry Entry,
    DirectoryCopyVersion Version, TerminalFileEntry? Existing, string? OverwriteHash, bool Empty)
{
    internal bool ReusesDirectory => Entry.Directory && Existing?.Directory == true;
    internal bool Conflict => !Entry.Transferable || (Existing != null && !ReusesDirectory);
    internal bool Allows(DirectoryMergeChoice choice) => choice switch
    {
        DirectoryMergeChoice.Skip => true,
        DirectoryMergeChoice.Overwrite => OverwriteHash != null,
        DirectoryMergeChoice.KeepBoth => Entry.Transferable && Conflict,
        _ => false
    };
}

internal sealed record DirectoryMergeStep(int Row, int? Parent, string Destination, TerminalFileEntry? Expected,
    DirectoryMergeChoice? Choice);

/// <summary>Read-only recursive inventory followed by deterministic resolution of the reviewed choices.</summary>
internal sealed class DirectoryMergePlan(bool upload, string source, string destination,
    IReadOnlyList<DirectoryMergeRow> rows, Dictionary<int, HashSet<string>> reservations)
{
    internal bool Upload { get; } = upload;
    internal string Source { get; } = source;
    internal string Destination { get; } = destination;
    internal IReadOnlyList<DirectoryMergeRow> Rows { get; } = rows;

    internal static async Task<DirectoryMergePlan> Build(bool upload, string source, string destination,
        TerminalFileEntry[] selected, Func<bool, string, Task<TerminalFileListing>> list,
        Func<bool, string, Task<string>> fingerprint, Func<string, Task<DirectoryCopyVersion>> localVersion)
    {
        var names = Comparer(upload);
        var rows = new List<DirectoryMergeRow>();
        var reservations = new Dictionary<int, HashSet<string>>();
        var sourceListing = await list(!upload, source);
        var chosen = sourceListing.Entries.Where(selected.Contains).ToArray();
        if (chosen.Length != selected.Length) throw Changed(source);
        await Walk(-1, source, destination, "", chosen, 0);
        return new(upload, source, destination, rows, reservations);

        async Task Walk(int parent, string from, string? into, string relative, TerminalFileEntry[] entries, int depth)
        {
            if (depth >= 64) throw new IOException("目录深度超过 64 层");
            var existing = new Dictionary<string, TerminalFileEntry>(names);
            if (into != null)
                foreach (var entry in (await list(upload, into)).Entries)
                    if (!existing.TryAdd(entry.Name, entry)) throw Changed(into);
            var siblings = new HashSet<string>(names);
            foreach (var entry in entries)
            {
                if (!siblings.Add(entry.Name)) throw new IOException($"多个源项目对应同一个目标名 · {entry.Name}");
                if (entry.Transferable) _ = WindowsTerminalFiles.Join(upload, into ?? destination, entry.Name);
            }
            reservations[parent] = new HashSet<string>(existing.Keys.Concat(siblings), names);
            foreach (var entry in entries.OrderBy(entry => entry.Name, StringComparer.Ordinal))
            {
                if (rows.Count >= 10_000) throw new IOException("每次最多合并 10,000 项");
                string path = relative.Length == 0 ? entry.Name : relative + "/" + entry.Name;
                string sourcePath = WindowsTerminalFiles.Join(!upload, from, entry.Name);
                existing.TryGetValue(entry.Name, out var match);
                string? target = match == null ? null : WindowsTerminalFiles.Join(upload, into!, match.Name);
                string? hash = entry.Regular && match?.Regular == true ? await fingerprint(upload, target!) : null;
                var version = upload && entry.Regular ? await localVersion(sourcePath) : Version(entry);
                var children = entry.Directory ? (await list(!upload, sourcePath)).Entries : [];
                int row = rows.Count;
                rows.Add(new(parent == -1 ? null : parent, path, sourcePath, entry, version, match, hash, children.Length == 0));
                if (entry.Directory)
                    await Walk(row, sourcePath, match?.Directory == true ? target : null, path, children, depth + 1);
            }
        }
    }

    internal IReadOnlyList<DirectoryMergeStep> Resolve(IReadOnlyDictionary<int, DirectoryMergeChoice> choices)
    {
        var steps = new List<DirectoryMergeStep>();
        var destinations = new Dictionary<int, string>();
        var reserved = reservations.ToDictionary(pair => pair.Key, pair => new HashSet<string>(pair.Value, pair.Value.Comparer));
        for (int index = 0; index < Rows.Count; index++)
        {
            var row = Rows[index];
            if (row.Parent is int ancestor && !destinations.ContainsKey(ancestor)) continue;
            var choice = row.Conflict ? choices.GetValueOrDefault(index, DirectoryMergeChoice.Skip) : (DirectoryMergeChoice?)null;
            if (choice == DirectoryMergeChoice.Skip) continue;
            if (choice is { } selected && !row.Allows(selected)) throw new IOException($"此项目无法使用所选处理方式 · {row.Relative}");
            var used = reserved[row.Parent ?? -1];
            string name = choice == DirectoryMergeChoice.KeepBoth
                ? AvailableCopy(row.Entry, used, Upload) : row.Existing?.Name ?? row.Entry.Name;
            used.Add(name);
            string directory = row.Parent is int parent ? destinations[parent] : Destination;
            string target = WindowsTerminalFiles.Join(Upload, directory, name);
            if (row.Entry.Directory) destinations[index] = target;
            steps.Add(new(index, row.Parent, target, choice == DirectoryMergeChoice.KeepBoth ? null : row.Existing, choice));
        }
        return steps;
    }

    internal static StringComparer Comparer(bool remote) => remote ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase;
    internal static DirectoryCopyVersion Version(TerminalFileEntry entry) => new(entry.Size, entry.ModifiedUnix);
    internal static IOException Changed(string path) => new DirectoryMergeChangedException($"源或目标已变化，请复核 · {path}");

    internal static string AvailableCopy(TerminalFileEntry entry, HashSet<string> reserved, bool remote)
    {
        int dot = entry.Regular ? entry.Name.LastIndexOf('.') : -1;
        string stem = dot > 0 ? entry.Name[..dot] : entry.Name;
        string extension = dot > 0 ? entry.Name[dot..] : "";
        for (int index = 1; index <= 10_001; index++)
        {
            string marker = $" ({index})";
            int budget = 255 - Length(marker) - Length(extension);
            if (budget < 1) break;
            var prefix = new StringBuilder();
            foreach (var rune in stem.EnumerateRunes())
            {
                int width = remote ? rune.Utf8SequenceLength : rune.Utf16SequenceLength;
                if (width > budget) break;
                prefix.Append(rune.ToString());
                budget -= width;
            }
            string candidate = prefix + marker + extension;
            if (!reserved.Contains(candidate) && (remote ? WindowsTerminalFiles.IsRemoteName(candidate) : WindowsTerminalFiles.IsWindowsName(candidate)))
                return candidate;
        }
        throw new IOException($"无法找到可用的副本名称 · {entry.Name}");

        int Length(string value) => remote ? Encoding.UTF8.GetByteCount(value) : value.Length;
    }
}

internal sealed class DirectoryMergeChangedException(string message) : IOException(message);

internal static partial class DirectoryMergeLocal
{
    // Rust canonicalize uses Windows extended-length paths. Preserve exactly the same spelling
    // on the wire so its parent-location check works for drive-letter and UNC paths.
    internal static string CanonicalDirectory(string path)
    {
        string absolute = WindowsTerminalFiles.Absolute(path);
        for (DirectoryInfo? directory = new(absolute); directory != null; directory = directory.Parent)
            if ((File.GetAttributes(directory.FullName) & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != FileAttributes.Directory)
                throw DirectoryMergePlan.Changed(directory.FullName);
        using var handle = OpenDirectory(absolute);
        if (handle.IsInvalid) throw DirectoryMergePlan.Changed(absolute);
        char[] buffer = new char[512];
        for (;;)
        {
            uint written = GetFinalPathNameByHandle(handle, buffer, (uint)buffer.Length, 0);
            if (written == 0) throw DirectoryMergePlan.Changed(absolute);
            if (written < buffer.Length) return new string(buffer, 0, (int)written);
            buffer = new char[written + 1];
        }
    }

    internal static TerminalFileListing List(string path)
    {
        RequireDirectory(path);
        var result = WindowsTerminalFiles.List(path) with { Path = path };
        RequireDirectory(path);
        return result;
    }

    internal static void RequireDirectory(string path)
    {
        if (!string.Equals(CanonicalDirectory(path), path, StringComparison.Ordinal))
            throw DirectoryMergePlan.Changed(path);
    }

    internal static DirectoryCopyVersion Version(string path)
    {
        RequireDirectory(Path.GetDirectoryName(path)!);
        var file = new FileInfo(path);
        if ((file.Attributes & (FileAttributes.ReparsePoint | FileAttributes.Directory | FileAttributes.Device)) != 0)
            throw DirectoryMergePlan.Changed(path);
        long ticks = file.LastWriteTimeUtc.Ticks - DateTime.UnixEpoch.Ticks;
        return new((ulong)file.Length, ticks < 0 ? null : ticks / (double)TimeSpan.TicksPerSecond);
    }

    internal static string Fingerprint(string path)
    {
        var before = Version(path);
        using var handle = CreateFile(path, 0x80000000, 1, IntPtr.Zero, 3, 0x00200000, IntPtr.Zero);
        if (handle.IsInvalid) throw DirectoryMergePlan.Changed(path);
        using var file = new FileStream(handle, FileAccess.Read);
        string result = Convert.ToHexStringLower(SHA256.HashData(file));
        if (Version(path) != before) throw DirectoryMergePlan.Changed(path);
        return result;
    }

    private static SafeFileHandle OpenDirectory(string path) => CreateFile(path, 0, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);

    [LibraryImport("kernel32.dll", EntryPoint = "CreateFileW", StringMarshalling = StringMarshalling.Utf16)]
    private static partial SafeFileHandle CreateFile(string name, uint access, uint sharing, IntPtr security,
        uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", EntryPoint = "GetFinalPathNameByHandleW", CharSet = CharSet.Unicode)]
    private static extern uint GetFinalPathNameByHandle(SafeFileHandle file, [Out] char[] path, uint length, uint flags);
}

internal static class DirectoryMergeRecovery
{
    internal static bool IsFinalized(TransferItem item) => item switch
    {
        TransferFile file => file.IsDone,
        TransferDirectory directory => directory.IsCreated || directory.State == TransferDirectoryState.Skipped,
        _ => false
    };

    internal static void RecordCopyRejection(TransferFile file, Exception error)
    {
        // These responses precede the copy worker. Every other attempt must have its
        // outcome reconciled before the original id can be submitted again.
        if (error is TerminalFileRateLimitException or DaemonApiException
            { StatusCode: HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or HttpStatusCode.Locked })
            file.Attempts--;
    }

    internal static void ApplyReceipt(TransferFile file, TerminalTransferLookup found)
    {
        if (file.IsDone) return;
        var receipt = found.Transfer;
        if (receipt != null && (receipt.TransferId != file.Id || receipt.TerminalId != file.Binding.TerminalId ||
            receipt.Host != file.Binding.Host || receipt.Operation.Path != file.RemotePath ||
            receipt.Operation.LocalPath != file.LocalPath || receipt.Operation.Operation != (file.Upload ? "upload" : "download")))
        {
            file.State = TransferFileState.Unconfirmed;
            file.Reason = "daemon 回执的目标绑定与原合并不一致";
            return;
        }
        string? status = receipt?.Status ?? found.PreviousStatus;
        switch (status)
        {
            case "succeeded":
                file.Complete(0, receipt?.Bytes ?? file.KnownSize);
                return;
            case "failed":
            case "paused":
                file.State = file.ResumeCapable ? TransferFileState.Resumable : TransferFileState.Failed;
                file.Reason = "daemon 已确认上次写入未完成";
                return;
            default:
                file.State = TransferFileState.Unconfirmed;
                file.Reason = status is "running" or "active" ? "上次写入仍在进行，请稍后核对" : "无法确认上次写入";
                return;
        }
    }
}
