using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using Windows.Storage.Pickers;

namespace Agent2SSHNative;

internal sealed partial class RegisteredPaletteOperation
{
    private const int MaximumContent = 5 * 1024 * 1024;

    private bool ConfigureFiles()
    {
        if (!tool.Name.StartsWith("ssh_sftp_", StringComparison.Ordinal)) return false;
        Host();
        if (tool.Name == "ssh_sftp_batch")
        {
            BatchFileForm();
            return true;
        }
        Text("Path", "远端绝对路径", target.Path ?? "", readOnly: target.Path != null);
        if (tool.Name is "ssh_sftp_upload" or "ssh_sftp_download")
        {
            if (scope.Has("sftp.browser.attach") && scope.Has("sftp.terminal.client_stream"))
                ActionButton("打开分块传输窗口…", "TransferWindow", async ct =>
                {
                    string host = Required("Host"), path = FilePath();
                    await Recheck(ct, [host]);
                    var failure = await window.NavigateFiles(scope.Binding, tool.Name, host, path);
                    if (failure != null) throw new InvalidDataException(failure);
                    status.Text = "已带入登记服务、SSH 主机和远端路径，请在传输窗口继续选择。";
                });
        }
        switch (tool.Name)
        {
            case "ssh_sftp_read": BinaryReadForm(); break;
            case "ssh_sftp_write": BinaryWriteForm(upload: false); break;
            case "ssh_sftp_upload": BinaryWriteForm(upload: true); break;
            case "ssh_sftp_download":
                ActionButton("读取并另存文件…", "Download", async ct =>
                {
                    string host = Required("Host"), path = FilePath(allowRoot: false);
                    await Recheck(ct, [host]);
                    byte[] data = await ReadComplete(host, path, ct);
                    string? file = await PickOutput(Path.GetFileName(path), ".bin", "文件");
                    if (file == null) return;
                    await File.WriteAllBytesAsync(file, data, ct);
                    status.Text = $"已下载 {data.Length} 字节 · SHA-256 {Digest(data)}";
                });
                break;
            case "ssh_sftp_ls":
                DirectoryForm();
                break;
            default:
                FileActionForm();
                break;
        }
        return true;
    }

    private void BinaryReadForm()
    {
        var mode = Choice("ReadMode", "读取方式", ["字节范围", "尾部字节", "行范围", "尾部行数"], "字节范围");
        var offset = Text("Offset", "字节位移或起始行", "0");
        Text("Count", "字节数或行数", "65536");
        ActionButton("读取当前范围", "Read", async ct =>
        {
            string host = Required("Host"), path = FilePath(allowRoot: false);
            int count = Number("Count", 1, MaximumContent);
            if (!ulong.TryParse(offset.Text, out var start)) throw new InvalidDataException("请输入有效的位移或起始行。");
            var body = new JsonObject
            {
                ["host"] = host, ["path"] = path, ["expected_route"] = JsonSerializer.SerializeToNode(Route(host), DaemonClient.ReviewJson),
                ["max_bytes"] = Value("ReadMode") is "字节范围" ? count : MaximumContent
            };
            switch (mode.SelectedItem)
            {
                case "字节范围": body["offset"] = start; break;
                case "尾部字节": body["tail_bytes"] = count; break;
                case "行范围":
                    if (start == 0) throw new InvalidDataException("行范围从第 1 行开始。");
                    body["start_line"] = start; body["line_count"] = count; break;
                case "尾部行数": body["tail_lines"] = count; break;
            }
            await Recheck(ct, [host]);
            var result = await Request(RegisteredPaletteCall.Post("sftp/read", body), ct);
            byte[] bytes = ValidContent(result, requestedPath: path);
            if (Value("ReadMode") == "字节范围") offset.Text = Field(result, "next_offset");
            Show(result);
            status.Text = $"已核对 {bytes.Length} 字节 · SHA-256 {Digest(bytes)}";
        });
    }

    private void BinaryWriteForm(bool upload)
    {
        Choice("WriteMode", "写入方式", ["独占新建", "替换现有文件", "追加至现有文件"], "独占新建");
        if (upload)
        {
            var file = Text("LocalFile", "本机源文件（最多 5 MiB）", readOnly: true);
            ActionButton("选择本机文件…", "ChooseFile", async ct =>
            {
                if (await PickInput("*") is { } picked)
                {
                    file.Text = picked;
                    dirty = true;
                }
            });
        }
        else Text("Base64", "Base64 数据（最多 5 MiB）", multiline: true);
        ActionButton(upload ? "预览并上传…" : "预览并写入…", "Submit", async ct =>
        {
            string host = Required("Host"), path = FilePath(allowRoot: false), mode = Required("WriteMode");
            byte[] bytes;
            if (upload)
            {
                await using var input = new FileStream(Required("LocalFile"), FileMode.Open, FileAccess.Read, FileShare.Read);
                if (input.Length > MaximumContent)
                    throw new InvalidDataException("此文件超过 5 MiB，无法通过内容接口上传。");
                bytes = new byte[checked((int)input.Length)];
                await input.ReadExactlyAsync(bytes, ct);
            }
            else bytes = Decode(Value("Base64"));
            await Recheck(ct, [host]);
            byte[]? old = mode == "独占新建" ? null : await ReadComplete(host, path, ct);
            bool append = mode == "追加至现有文件";
            int resultSize = bytes.Length + (append ? old?.Length ?? 0 : 0);
            if (resultSize > MaximumContent) throw new InvalidDataException("写入后的内容超过 5 MiB。");
            string inputDigest = Digest(bytes);
            string? expected = old == null ? null : Digest(old);
            string digest = append ? Digest(old!.Concat(bytes).ToArray()) : inputDigest;
            var body = new
            {
                host, path, expected_route = Route(host), content_base64 = Convert.ToBase64String(bytes),
                expected_sha256 = expected, append, verify = true
            };
            var call = RegisteredPaletteCall.Post("sftp/write", body, mutation: true);
            string summary = $"SSH 主机：{host}\n远端路径：{path}\n写入方式：{mode}\n" +
                $"输入：{bytes.Length} 字节\n输入 SHA-256：{inputDigest}\n" +
                $"原文件 SHA-256：{expected ?? "不适用"}\n预期：{resultSize} 字节\n预期 SHA-256：{digest}";
            await Change(call, summary, ct, [host], receipt: row =>
                Field(row, "path") == path && Field(row, "size") == resultSize.ToString() && Field(row, "sha256") == digest &&
                Member(row, "verified").ValueKind == JsonValueKind.True &&
                Member(row, "replaced").ValueKind == (old == null ? JsonValueKind.False : JsonValueKind.True));
        }, mutation: true);
        ActionButton("只读核对目标…", "Read", async ct =>
        {
            string host = Required("Host"), path = FilePath(allowRoot: false);
            await Recheck(ct, [host]);
            byte[] data = await ReadComplete(host, path, ct);
            Show(JsonSerializer.SerializeToElement(new { host, path, size = data.Length, sha256 = Digest(data) }));
        });
    }

    private async Task<byte[]> ReadComplete(string host, string path, CancellationToken ct)
    {
        var result = await Request(RegisteredPaletteCall.Post("sftp/read", new
        {
            host, path, expected_route = Route(host), offset = 0, max_bytes = MaximumContent
        }), ct);
        var bytes = ValidContent(result, path);
        if (Member(result, "truncated").ValueKind != JsonValueKind.False ||
            Field(result, "offset") != "0" || Field(result, "size") != bytes.Length.ToString())
            throw new InvalidDataException("文件内容不完整，无法核对写入基线或保存下载。");
        return bytes;
    }

    private static byte[] ValidContent(JsonElement result, string requestedPath)
    {
        if (Field(result, "path") != requestedPath || Field(result, "encoding") != "base64" ||
            Member(result, "content_base64").ValueKind != JsonValueKind.String)
            throw new InvalidDataException("远端文件回执与选定路径不符。");
        byte[] data = Decode(Field(result, "content_base64"));
        if (Digest(data) != Field(result, "sha256"))
            throw new InvalidDataException("远端文件内容与摘要不符。");
        return data;
    }

    private static byte[] Decode(string value)
    {
        if (value.Length > 8 * 1024 * 1024) throw new InvalidDataException("Base64 数据超过 5 MiB。");
        byte[] bytes;
        try { bytes = Convert.FromBase64String(value); }
        catch (FormatException error) { throw new InvalidDataException("请输入有效的 Base64 数据。", error); }
        if (bytes.Length > MaximumContent) throw new InvalidDataException("Base64 数据超过 5 MiB。");
        return bytes;
    }

    private static string Digest(byte[] bytes) => Convert.ToHexStringLower(SHA256.HashData(bytes));

    private void DirectoryForm()
    {
        if (scope.Has("sftp.browser.attach"))
            ActionButton("打开登记文件窗口…", "Browse", async ct =>
            {
                string host = Required("Host");
                string path = Optional("Path") == null ? "." : FilePath();
                await Recheck(ct, [host]);
                var failure = await window.NavigateFiles(scope.Binding, tool.Name, host, path);
                if (failure != null) throw new InvalidDataException(failure);
                status.Text = "已带入登记服务、SSH 主机和目录。请在文件窗口连接。";
            });
        var offset = Text("Offset", "目录条目位移", "0");
        Text("Count", "每页条目数", "100");
        Text("Filter", "文件名过滤");
        ActionButton("列出目录", "Read", async ct =>
        {
            string host = Required("Host"), path = FilePath();
            int start = Number("Offset", 0, int.MaxValue), limit = Number("Count", 1, 1000);
            await Recheck(ct, [host]);
            var result = await Request(RegisteredPaletteCall.Post("sftp/entries", new
            {
                host, path, expected_route = Route(host), offset = start, limit
            }), ct);
            var rows = Rows(result, "entries");
            if (!int.TryParse(Field(result, "next_offset"), out int next) || next != start + rows.Length)
                throw new InvalidDataException("目录分页回执与读取位置不符。");
            string filter = Value("Filter");
            Show(JsonSerializer.SerializeToElement(new
            {
                host, path, offset = start, next_offset = next, total = Member(result, "total"),
                entries = rows.Where(row => Field(row, "name").Contains(filter, StringComparison.OrdinalIgnoreCase))
            }));
            offset.Text = next.ToString();
            status.Text = $"已读取 {rows.Length} 项，下一页从 {next} 开始。";
        });
    }

    private void FileActionForm()
    {
        if (tool.Name == "ssh_sftp_chmod") Text("Parameter", "权限八进制值（如 600）");
        if (tool.Name == "ssh_sftp_file")
        {
            Choice("FileAction", "高级文件操作", ["home", "resolve", "chmod", "readlink", "copy", "checksum", "fingerprint", "search"], "checksum");
            Text("Destination", "复制的目标绝对路径");
            Text("Parameter", "权限八进制值或搜索模式");
        }
        if (tool.Name == "ssh_sftp_rename") Text("Destination", "重命名目标绝对路径");
        ActionButton("读取路径属性", "Read", ct =>
        {
            string host = Required("Host"), path = FilePath();
            return Inspect(BatchCall([FileItem(host, path, "stat")], mutation: false), ct, [host]);
        });
        if (tool.Name == "ssh_sftp_stat") return;
        ActionButton("预览并继续…", "Submit", async ct =>
        {
            string host = Required("Host");
            string action = tool.Name switch
            {
                "ssh_sftp_chmod" => "chmod", "ssh_sftp_mkdir" => "mkdir", "ssh_sftp_rename" => "rename", "ssh_sftp_rm" => "rm",
                "ssh_sftp_rmdir" => "rmdir", "ssh_sftp_rm_rf" => "rm-rf", _ => Required("FileAction")
            };
            bool destructive = action is "mkdir" or "rename" or "rm" or "rmdir" or "rm-rf" or "chmod" or "copy";
            string path = action == "home" ? "." : FilePath(allowRoot: !destructive);
            var item = FileItem(host, path, action,
                action is "rename" or "copy" ? FilePath("Destination", allowRoot: false) : null,
                action is "chmod" or "search" ? Required("Parameter") : null);
            var call = BatchCall([item], destructive);
            if (!destructive) await Inspect(call, ct, [host]);
            else
            {
                await Recheck(ct, [host]);
                string? destination = (item["new_path"] ?? item["target_path"])?.GetValue<string>();
                string? original = action == "mkdir" ? null : await FileFingerprint(host, path, ct);
                string? originalDestination = destination == null ? null : await OptionalFileFingerprint(host, destination, ct);
                await Change(call, $"{host} · {action}\n{path}" +
                    (destination == null ? "" : $"\n→ {destination}"), ct, [host], validateTarget: RecheckPaths);

                async Task RecheckPaths(CancellationToken token)
                {
                    if (original != null && await FileFingerprint(host, path, token) != original ||
                        destination != null && await OptionalFileFingerprint(host, destination, token) != originalDestination)
                        throw new InvalidDataException("选定文件或目标路径已变化，请重新核对后再提交。");
                }
            }
        }, mutation: true);
    }

    private async Task<string> FileFingerprint(string host, string path, CancellationToken ct) =>
        await OptionalFileFingerprint(host, path, ct) ??
        throw new InvalidDataException("所选远端对象已不存在。");

    private async Task<string?> OptionalFileFingerprint(string host, string path, CancellationToken ct)
    {
        var result = await Request(BatchCall([FileItem(host, path, "stat")], mutation: false), ct);
        var row = Rows(result, "results").Single();
        if (Member(row, "ok").ValueKind == JsonValueKind.True)
        {
            var metadata = Member(row, "result");
            if (metadata.ValueKind != JsonValueKind.Object)
                throw new InvalidDataException("服务未返回文件属性。");
            return metadata.GetRawText();
        }
        var error = Member(row, "error");
        if (Field(error, "code") == "sftp_not_found" || Field(row, "status") == "404") return null;
        throw new InvalidDataException(Field(error, "error") is { Length: > 0 } detail ? detail : "无法核对远端路径。");
    }

    private void BatchFileForm()
    {
        var draft = Text("BatchItems", "有序文件操作（JSON 数组，不填写主机和路由）",
            "[\n  { \"operation\": \"stat\", \"path\": \"/absolute/path\" }\n]", multiline: true);
        Text("BatchId", "批次回执 UUID");
        ActionButton("预览有序步骤", "Preview", ct =>
        {
            var plan = Plan();
            Show(JsonSerializer.SerializeToElement(plan.Items.Select(row => new { operation = row["operation"], path = row["path"] })));
            status.Text = $"主机「{plan.Host}」共 {plan.Items.Length} 步，首项失败时停止。";
            return Task.CompletedTask;
        });
        ActionButton("提交批次…", "Submit", ct =>
        {
            var plan = Plan();
            var id = Guid.NewGuid();
            var expected = new RegisteredBatchRequest(id, plan.Items.Select(item => new RegisteredBatchItem(
                item["id"]!.GetValue<string>(), plan.Host, item["operation"]!.GetValue<string>(),
                item["path"]!.GetValue<string>(), item["expected_route"]!)).ToArray());
            ((Microsoft.UI.Xaml.Controls.TextBox)inputs["BatchId"]).Text = id.ToString("D");
            return Change(BatchCall(plan.Items, mutation: true, id), $"{plan.Host}\n" +
                string.Join("\n", expected.Items.Select(item => $"{item.Operation} {item.Path}")), ct, [plan.Host],
                receipt: row => ValidReceipt(row, expected));
        }, mutation: true);
        ActionButton("读取批次回执", "Read", ct => Inspect(RegisteredPaletteCall.Get(
            $"sftp/batch/{Guid.ParseExact(Required("BatchId"), "D"):D}"), ct, [Required("Host")]));

        (string Host, JsonObject[] Items) Plan()
        {
            string host = Required("Host");
            var rows = Rows(Json(draft.Text, JsonValueKind.Array));
            if (rows.Length is 0 or > 32) throw new InvalidDataException("每批需有 1 到 32 项。");
            return (host, rows.Select(row =>
            {
                string operation = Field(row, "operation");
                string path = Field(row, "path");
                if (!RegisteredPaletteModel.AbsolutePath(path)) throw new InvalidDataException("每项需要远端绝对路径。");
                if (operation is not ("read" or "ls" or "stat" or "mkdir" or "rename" or "rm" or "rmdir" or "rm-rf" or
                    "create" or "replace" or "append" or "home" or "resolve" or "chmod" or "readlink" or "copy" or "checksum" or "fingerprint" or "search"))
                    throw new InvalidDataException($"不支持批处理操作「{operation}」。");
                string? destination = Field(row, "destination") is { Length: > 0 } to ? to : null;
                var result = FileItem(host, path, operation, destination, Field(row, "parameter"));
                if (operation is "create" or "replace" or "append")
                {
                    string content = Field(row, "content_base64");
                    result["content_base64"] = Convert.ToBase64String(Decode(content));
                    result["verify"] = true;
                    result["append"] = operation == "append";
                    if (operation != "create")
                    {
                        string digest = Field(row, "expected_sha256");
                        if (digest.Length != 64 || digest.Any(x => !Uri.IsHexDigit(x)))
                            throw new InvalidDataException("替换与追加需要完整的原文件 SHA-256。");
                        result["expected_sha256"] = digest.ToLowerInvariant();
                    }
                }
                return result;
            }).ToArray());
        }

        static bool ValidReceipt(JsonElement row, RegisteredBatchRequest expected)
        {
            if (row.ValueKind != JsonValueKind.Object) return false;
            SftpBatchReport? report;
            try { report = row.Deserialize<SftpBatchReport>(DaemonClient.ReviewJson); }
            catch (JsonException) { return false; }
            return report is { Finished: true } && expected.Matches(report) &&
                report.Results.All(item => item.Ok || item.Status is >= 400 and < 500 &&
                    item.Error?.Code is not ("result_unknown" or "sftp_write_unverified"));
        }
    }

    private RegisteredPaletteCall BatchCall(JsonObject[] items, bool mutation, Guid? id = null) =>
        RegisteredPaletteCall.Post("sftp/batch", new { batch_id = id ?? Guid.NewGuid(), items, stop_on_error = true }, mutation);

    private JsonObject FileItem(string host, string path, string action, string? destination = null, string? parameter = null)
    {
        string operation = action switch
        {
            "home" or "resolve" or "chmod" or "readlink" or "copy" or "checksum" or "fingerprint" or "search" => "file",
            "create" or "replace" or "append" => "write",
            _ => action
        };
        if (operation is "mkdir" or "rename" or "rm" or "rmdir" or "rm-rf" or "write" || action is "chmod" or "copy")
        {
            if (path.TrimEnd('/').Length == 0)
                throw new InvalidDataException("请选择根目录下的具体对象。");
        }
        var body = new JsonObject
        {
            ["id"] = Guid.NewGuid().ToString("D"), ["host"] = host, ["path"] = action == "home" ? "." : path,
            ["operation"] = operation, ["expected_route"] = JsonSerializer.SerializeToNode(Route(host), DaemonClient.ReviewJson)
        };
        if (operation == "file") body["action"] = action;
        if (operation == "mkdir") body["exclusive"] = true;
        if (operation is "read") body["max_bytes"] = 65536;
        if (operation is "ls" || action is "search") body["limit"] = 500;
        if (action is "rename" or "copy")
        {
            if (destination == null || !RegisteredPaletteModel.AbsolutePath(destination) || destination.TrimEnd('/').Length == 0 || path == destination)
                throw new InvalidDataException("源和目标需要不同的绝对路径。");
            if (action == "rename") { body["old_path"] = path; body["new_path"] = destination; }
            else body["target_path"] = destination;
        }
        if (action == "chmod")
        {
            if (parameter is not { Length: 3 or 4 } || parameter.Any(c => c is < '0' or > '7'))
                throw new InvalidDataException("权限应为 3 或 4 位八进制。");
            body["mode"] = Convert.ToInt32(parameter, 8);
        }
        if (action == "search") body["pattern"] = parameter is { Length: > 0 } && !parameter.Contains('/')
            ? parameter : throw new InvalidDataException("请填写文件名通配符。");
        return body;
    }

    private async Task<string?> PickInput(string extension)
    {
        var picker = new FileOpenPicker();
        picker.FileTypeFilter.Add(extension);
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(window));
        return (await picker.PickSingleFileAsync())?.Path;
    }

    private async Task<string?> PickOutput(string name, string extension, string title)
    {
        var picker = new FileSavePicker { SuggestedFileName = name };
        picker.FileTypeChoices.Add(title, new List<string> { extension });
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(window));
        return (await picker.PickSaveFileAsync())?.Path;
    }
}
