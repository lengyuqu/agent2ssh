using System;
using System.IO;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record IndependentFileLocation(DaemonClient? Client, ManagedFileEndpoint Endpoint,
    string Directory, long Navigation, long DraftVersion)
{
    internal bool VerifyListing(TerminalFileListing listing, TerminalFileEntry[] selected, string? newName = null)
    {
        var comparer = FileDragSnapshot.NameComparer(Endpoint.IsRemote);
        if (!comparer.Equals(listing.Path, Directory)) return false;
        if (newName != null && listing.Entries.Any(item => comparer.Equals(item.Name, newName))) return false;
        return selected.All(listing.Entries.Contains);
    }

    internal string Join(string name) => WindowsTerminalFiles.Join(Endpoint.IsRemote, Directory, name);
}

internal enum IndependentFileChange { Mkdir, Rename, Delete }

internal sealed record IndependentFileEdit(IndependentFileChange Change, IndependentFileLocation Location,
    TerminalFileEntry[] Entries, long SelectionVersion)
{
    internal bool NeedsName => Change != IndependentFileChange.Delete;

    internal bool ValidName(string value) => !NeedsName ||
        ((Location.Endpoint.IsRemote ? WindowsTerminalFiles.IsRemoteName(value) : WindowsTerminalFiles.IsWindowsName(value)) &&
         (Change != IndependentFileChange.Rename ||
          !FileDragSnapshot.NameComparer(Location.Endpoint.IsRemote).Equals(value, Entries[0].Name)));

    internal TerminalFileRequest[] Requests(string name)
    {
        if (!ValidName(name)) throw new IOException("请输入有效且未使用的名称。");
        return Change switch
        {
            IndependentFileChange.Mkdir => [new("mkdir", Location.Join(name), Directory: true)],
            IndependentFileChange.Rename =>
                [new("rename", Location.Join(Entries[0].Name), Location.Join(name), Entries[0].Directory)],
            _ => Entries.Select(item =>
                new TerminalFileRequest("remove", Location.Join(item.Name), Directory: item.Directory,
                    Recursive: item.Directory)).ToArray()
        };
    }

    internal IndependentSftpBatch RemoteBatch(TerminalFileRequest[] requests)
    {
        var route = Location.Endpoint.Route ?? throw new InvalidOperationException("缺少 SSH 路由。");
        var items = requests.Select(request =>
        {
            string operation = request.Operation == "remove" ? request.Directory == true ? "rm-rf" : "rm" :
                request.Operation;
            return new IndependentSftpItem(Guid.NewGuid().ToString("D"), route.Host.Name, operation, request.Path,
                route.Expectation, OldPath: request.To != null ? request.Path : null, NewPath: request.To,
                Exclusive: operation == "mkdir");
        }).ToArray();
        return new(Guid.NewGuid(), items);
    }
}

internal enum IndependentFileType { All, Directory, File }

internal static class IndependentFileCopy
{
    internal static bool MatchesType(TerminalFileEntry entry, IndependentFileType type) => type switch
    {
        IndependentFileType.Directory => entry.Directory,
        IndependentFileType.File => entry.Regular,
        _ => true
    };

    internal static string? Rejection(IndependentFileLocation origin, IndependentFileLocation target,
        TerminalFileEntry[] entries)
    {
        if (!origin.Endpoint.IsRemote && !target.Endpoint.IsRemote) return "请选择 SSH 传输目标。";
        if (entries.Any(entry => !entry.Transferable)) return "请选择普通文件或目录。链接与特殊文件无法复制。";
        if (!ManagedFilePlanner.SameHost(origin.Endpoint, target.Endpoint)) return null;
        if (origin.Directory == target.Directory) return "源和目标是同一个目录。";
        foreach (var entry in entries.Where(entry => entry.Directory))
        {
            string root = origin.Join(entry.Name);
            if (target.Directory == root || target.Directory.StartsWith(root + "/", StringComparison.Ordinal))
                return "不能将目录复制到自身或其子目录。";
        }
        return null;
    }

    internal static ManagedFileSourceGroup[] PickSources(string[] paths)
    {
        var names = new System.Collections.Generic.Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var sources = paths.Select(path =>
        {
            string absolute = WindowsTerminalFiles.Absolute(path);
            string parent = Path.GetDirectoryName(absolute) ?? throw new IOException("无效的本机文件。");
            string name = Path.GetFileName(absolute);
            if (!WindowsTerminalFiles.IsWindowsName(name)) throw new IOException($"无效的本机文件名：{name}");
            if (!names.TryAdd(name, absolute))
                throw new IOException($"选中的本机文件重名，请分开选择：{names[name]} · {absolute}");
            return (Parent: parent, Name: name);
        }).ToArray();

        return sources.GroupBy(item => item.Parent, StringComparer.Ordinal).Select(group =>
        {
            string parent = ManagedFilePlanner.CheckedLocalDirectory(group.Key);
            var listing = WindowsTerminalFiles.List(parent);
            var entries = group.Select(item =>
                listing.Entries.SingleOrDefault(entry => string.Equals(entry.Name, item.Name, StringComparison.Ordinal))
                ?? throw new IOException($"找不到本机文件：{Path.Combine(parent, item.Name)}")).ToArray();
            if (entries.FirstOrDefault(entry => !entry.Regular) is { } rejected)
                throw new IOException($"只能加入本机普通文件：{Path.Combine(parent, rejected.Name)}");
            return new ManagedFileSourceGroup(parent, entries);
        }).ToArray();
    }
}
