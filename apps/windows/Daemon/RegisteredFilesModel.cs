using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

internal static class RegisteredFilesPath
{
    internal static bool IsAbsolute(string? path) => path == "/" ||
        path is { Length: > 1 } && path.StartsWith('/') &&
        path[1..].Split('/').All(part => ManagedFileNames.IsRemoteName(part) && !part.Contains('\\'));

    internal static bool IsNavigation(string path) => path == "." || IsAbsolute(path);

    internal static string Join(string directory, string name) =>
        IsAbsolute(directory) && ManagedFileNames.IsRemoteName(name) && !name.Contains('\\')
            ? directory.TrimEnd('/') + "/" + name : throw new IOException("无效的远端文件路径。");

    internal static string Parent(string path)
    {
        int slash = path.LastIndexOf('/');
        return slash <= 0 ? "/" : path[..slash];
    }
}

internal sealed record RegisteredFilesPrefill(string? Host, string? Directory, string[] Paths, bool TransferNavigation = false,
    bool Upload = false)
{
    internal bool AllowsTransfer(bool upload, string directory, TerminalFileEntry[] entries) =>
        TransferNavigation && Upload == upload && Directory == directory &&
        (Paths.Length == 0 || entries is [{ Regular: true } entry] && entry.Name == Paths[0][(Paths[0].LastIndexOf('/') + 1)..]);

    internal static RegisteredFilesPrefill Parse(string tool, string arguments)
    {
        if (string.IsNullOrWhiteSpace(arguments)) arguments = "{}";
        using var document = JsonDocument.Parse(arguments);
        var root = document.RootElement;
        if (root.ValueKind != JsonValueKind.Object || arguments.Length > 64 * 1024)
            throw new IOException("文件入口需要有效的 JSON 参数对象。");
        string? host = Text(root, "host");
        if (tool is "" or "registered_files" or "ssh_sftp_ls")
        {
            string path = DirectoryPath(Text(root, "path") ?? ".");
            if (!RegisteredFilesPath.IsNavigation(path)) throw new IOException("请选择绝对远端目录或主目录（.）。");
            return new(host, path, []);
        }

        if (tool == "ssh_sftp_batch" && root.TryGetProperty("items", out var items))
        {
            if (items.ValueKind != JsonValueKind.Array || items.GetArrayLength() is < 1 or > 32)
                throw new IOException("有序批处理需要 1 至 32 个远端文件。");
            var paths = items.EnumerateArray().Select(item =>
            {
                if (item.ValueKind != JsonValueKind.Object) throw new IOException("批处理项目无效。");
                string? candidate = Text(item, "host") ?? host;
                if (candidate == null || (host != null && candidate != host))
                    throw new IOException("请选择同一登记服务下的一个 SSH 主机。");
                host = candidate;
                return FilePath(Text(item, "path"));
            }).ToArray();
            return new(host, RegisteredFilesPath.Parent(paths[0]), paths);
        }

        if (tool is not ("ssh_sftp_batch" or "ssh_sftp_stat" or "ssh_sftp_read" or "ssh_sftp_file" or "ssh_sftp_chmod" or
            "ssh_sftp_upload" or "ssh_sftp_download" or "ssh_sftp_rename" or "ssh_sftp_mkdir" or
            "ssh_sftp_rm" or "ssh_sftp_rmdir" or "ssh_sftp_rm_rf"))
            throw new IOException("此操作没有登记文件窗口入口。");
        bool transfer = tool is "ssh_sftp_upload" or "ssh_sftp_download";
        bool upload = tool == "ssh_sftp_upload";
        var file = Text(root, "remote_path") ?? Text(root, "path") ?? Text(root, "old_path");
        if (file == null) return new(host, ".", [], transfer, upload);
        if (transfer && file.EndsWith('/') && RegisteredFilesPath.IsNavigation(DirectoryPath(file)))
            return new(host, DirectoryPath(file), [], true, upload);
        return new(host, RegisteredFilesPath.Parent(FilePath(file)), [file], transfer, upload);
    }

    private static string DirectoryPath(string path) => path.Length > 1 && path.StartsWith('/') ? path.TrimEnd('/') : path;

    private static string FilePath(string? path) => path != "/" && RegisteredFilesPath.IsAbsolute(path) ? path! :
        throw new IOException("请选择绝对远端文件路径。");

    private static string? Text(JsonElement value, string field) =>
        !value.TryGetProperty(field, out var part) || part.ValueKind == JsonValueKind.Null ? null :
        part.ValueKind == JsonValueKind.String ? part.GetString() : throw new IOException($"参数 {field} 无效。");
}

internal sealed record RegisteredBatchItem(string Id, string Host, string Operation, string Path, object ExpectedRoute,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Action = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? MaxBytes = null);

internal sealed record RegisteredBatchRequest(Guid BatchId, RegisteredBatchItem[] Items, bool StopOnError = true)
{
    internal static RegisteredBatchRequest Build(RegisteredFilesTarget target, string[] paths, string operation,
        Func<string, bool> isDirectory) => Build(target, paths.Select(path => (path, operation)).ToArray(), isDirectory);

    internal static RegisteredBatchRequest Build(RegisteredFilesTarget target, (string Path, string Operation)[] steps,
        Func<string, bool> isDirectory)
    {
        if (steps.Length is < 1 or > 32 || steps.Any(step => step.Path == "/" || !RegisteredFilesPath.IsAbsolute(step.Path)) ||
            steps.Select(step => step.Path).Distinct(StringComparer.Ordinal).Count() != steps.Length)
            throw new IOException("请选择 1 至 32 个远端文件。");
        if (steps.Any(step => step.Operation is not ("stat" or "read" or "checksum" or "delete")))
            throw new ArgumentException("不支持所选批处理操作。", nameof(steps));
        var route = DaemonClient.PublicConnectionRoute(target.Route);
        return new(Guid.NewGuid(), steps.Select((step, index) => new RegisteredBatchItem(
            (index + 1).ToString(System.Globalization.CultureInfo.InvariantCulture), target.Host.Name,
            step.Operation switch { "delete" => isDirectory(step.Path) ? "rm-rf" : "rm", "checksum" => "file", _ => step.Operation },
            step.Path, route, step.Operation == "checksum" ? "checksum" : null, step.Operation == "read" ? 32768 : null)).ToArray());
    }

    internal bool Matches(SftpBatchReport report) => report.BatchId == BatchId && report.Total == Items.Length &&
        report.Results != null && report.Completed == report.Results.Length && report.Completed <= Items.Length &&
        report.Successful == report.Results.Count(row => row.Ok) && report.Failed == report.Completed - report.Successful &&
        report.Failed <= 1 && report.Results.SkipLast(1).All(row => row.Ok) &&
        (!report.Finished || report.Failed > 0 || report.Completed == Items.Length) &&
        report.Results.Select((row, index) => row.Index == index && row.Id == Items[index].Id &&
            row.Host == Items[index].Host && row.Operation == Items[index].Operation).All(match => match);
}

internal static class RegisteredFilesError
{
    internal static bool Uncertain(Exception error) => error switch
    {
        DaemonApiException { Code: "sftp_stream_result_unknown" or "result_unknown" } => true,
        DaemonApiException { StatusCode: { } status } => (int)status >= 500,
        TerminalFileRateLimitException => false,
        _ => true
    };

    internal static string Describe(Exception error) => error switch
    {
        DaemonInstanceChangedException or DaemonApiException { Code: "remote_registry_changed" or "remote_instance_changed" or "route_changed" } =>
            "登记版本、daemon 实例或 SSH 路由已变化。请重新选择并预览。",
        MonitorReadException selected => selected.Issue.Message(),
        DaemonApiException { StatusCode: HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden } =>
            "登记、令牌或 SSH 文件操作权限不足 · " + error.Message,
        DaemonApiException { StatusCode: HttpStatusCode.Gone or HttpStatusCode.NotFound } =>
            "所选文件连接或回执已失效 · " + error.Message,
        DaemonApiException { StatusCode: HttpStatusCode.MethodNotAllowed or HttpStatusCode.PreconditionFailed } =>
            "当前 daemon 版本缺少登记文件功能 · " + error.Message,
        TerminalFileRateLimitException limit => $"SSH 文件操作达到服务限额，{limit.Seconds} 秒后可继续 · {error.Message}",
        OperationCanceledException => "操作等待已结束。",
        _ => error.Message
    };
}
