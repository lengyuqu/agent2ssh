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
