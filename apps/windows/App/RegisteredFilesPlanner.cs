using System;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed class RegisteredFilesPlanner(DaemonClient source, RegisteredFilesTarget target,
    RegisteredFilesLink link) : IManagedFilePlannerApi
{
    internal SharedHostRoute Route { get; } = SharedHostRoute.Create(target.Host.Name,
        target.Route.Profiles, target.Route.Proxies) ?? throw new IOException("没有完整的登记 SSH 路由。");

    public bool Supports(string capability) => capability switch
    {
        ManagedFilePlanner.PreviewCapability => target.Inventory.CanStream,
        "sftp.mkdir_exclusive" => target.Inventory.CanCreateDirectories,
        _ => false
    };

    public async Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid revision, CancellationToken ct)
    {
        if (revision != target.Binding.Peer.InstanceId || routes.Length != 1 ||
            !RegisteredConnectionOperation.SameRoute(routes[0].Expectation, target.Route))
            throw new DaemonInstanceChangedException();
        await target.Check(source, ct).ConfigureAwait(false);
    }

    public Task<TerminalFileListing> ListRemoteDirectoryAsync(string host, string path, Guid revision, CancellationToken ct)
    {
        if (host != target.Host.Name || revision != target.Binding.Peer.InstanceId)
            throw new DaemonInstanceChangedException();
        return link.List(path, ct);
    }

    public Task<string> FingerprintAsync(SharedHostRoute route, string path, Guid revision, CancellationToken ct)
    {
        if (revision != target.Binding.Peer.InstanceId ||
            !RegisteredConnectionOperation.SameRoute(route.Expectation, target.Route))
            throw new DaemonInstanceChangedException();
        return link.Fingerprint(path, ct);
    }
}

internal sealed record RegisteredTransferFile(Guid Id, bool Upload, string RelativePath, string RemotePath,
    string LocalPath, ulong Size, bool Replace, ManagedDirectoryCopy Condition)
{
    internal static RegisteredTransferFile From(ManagedFileUnit unit)
    {
        var request = unit.Request;
        if (request.Operation is not ("upload" or "download") || request.LocalPath is not { } path ||
            !RegisteredFilesPath.IsAbsolute(request.Path) || unit.Size is not { } size ||
            size > long.MaxValue || request.DirectoryCopy is not { } condition || condition.Source.Size != size)
            throw new IOException($"缺少文件的绑定版本或长度 · {unit.RelativePath}");
        return new(unit.Id, request.Operation == "upload", unit.RelativePath, request.Path, path, size,
            request.Replace == true, condition);
    }
}

internal sealed record RegisteredTransferPlan(RegisteredFilesTarget Target, bool Upload, string HostKey,
    string Source, string Destination, string[] Directories, RegisteredTransferFile[] Files)
{
    internal static RegisteredTransferPlan From(RegisteredFilesTarget target, ManagedFileBatchPlan plan, string hostKey)
    {
        if (plan.Source.IsRemote == plan.Destination.IsRemote || plan.Revision != target.Binding.Peer.InstanceId ||
            plan.Routes.Length != 1 || !RegisteredConnectionOperation.SameRoute(plan.Routes[0].Expectation, target.Route) ||
            hostKey.Length == 0)
            throw new DaemonInstanceChangedException();
        return new(target, plan.Destination.IsRemote, hostKey, plan.SourceDirectory, plan.DestinationDirectory,
            plan.Directories, plan.Files.Select(RegisteredTransferFile.From).ToArray());
    }

    internal async Task CreateDirectory(DaemonClient source, RegisteredFilesLink? link, string path, CancellationToken ct,
        Action sending)
    {
        if (!Upload)
        {
            await Task.Run(() =>
            {
                ct.ThrowIfCancellationRequested();
                string parent = Path.GetDirectoryName(path)!;
                if (!StringComparer.OrdinalIgnoreCase.Equals(ManagedFilePlanner.CheckedLocalDirectory(parent), parent))
                    throw DirectoryMergePlan.Changed(parent);
                WindowsTerminalFiles.Change(new("mkdir", path, Directory: true));
            }, ct);
            return;
        }
        var parentPath = RegisteredFilesPath.Parent(path);
        if (link == null || (await link.List(parentPath, ct)).Path != parentPath)
            throw new IOException($"远端目录位置已变化 · {parentPath}");
        var response = await source.RegisteredFileRequest<JsonElementResult>(Target, HttpMethod.Post, "sftp/mkdir",
            new { host = Target.Host.Name, path, exclusive = true, expected_route = DaemonClient.PublicConnectionRoute(Target.Route) },
            ct, sending);
        if (response.ExitCode != 0) throw new IOException("未收到创建目录的有效回执。");
    }

    private sealed record JsonElementResult([property: System.Text.Json.Serialization.JsonRequired] int ExitCode);
}
