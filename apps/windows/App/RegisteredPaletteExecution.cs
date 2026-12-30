using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class RegisteredPaletteOperation
{
    private bool ConfigureExecution()
    {
        switch (tool.Name)
        {
            case "ssh_exec":
            case "ssh_preview_exec":
            case "ssh_exec_multi":
            case "ssh_exec_compare":
            case "ssh_task_start":
            case "ssh_task_start_multi":
                ExecutionForm();
                return true;
            case "ssh_risk_check":
                Host();
                Text("Command", "待检查的命令", multiline: true);
                ActionButton("检查风险", "CheckRisk", ct =>
                {
                    var command = Required("Command");
                    var host = Optional("Host");
                    return host == null
                        ? Inspect(RegisteredPaletteCall.Post("risk/check", new { command }), ct)
                        : Inspect(RegisteredPaletteCall.Post("exec/preview", new { host, command }), ct, [host]);
                });
                return true;
            case "ssh_ping":
                Hosts();
                Text("Timeout", "超时秒数", "10");
                ActionButton("检查连通性", "Ping", ct =>
                {
                    string[] hosts = HostSelection();
                    return Inspect(RegisteredPaletteCall.Post("ping", new
                    {
                        hosts, timeout_secs = Number("Timeout", 1, 60), expected_routes = Routes(hosts)
                    }), ct, hosts);
                });
                return true;
            case "local_task":
                status.Text = "请在所选服务所在的机器使用 agent2ssh local task list 查看后台任务，或通过 MCP local_task 管理任务。";
                return true;
            case "local_environment_inspect":
                ReadAction("local-environments", "读取环境目录");
                return true;
            case "local_exec":
                EnvironmentForm(resident: false);
                return true;
            case "resident_session_open":
                EnvironmentForm(resident: true);
                return true;
            case "ssh_task_list":
            case "ssh_task_poll":
            case "ssh_task_status":
            case "ssh_task_result":
            case "ssh_task_stop":
                TaskForm();
                return true;
            case "ssh_session_open":
                Host();
                ActionButton("新建会话…", "Submit", ct =>
                {
                    string host = Required("Host");
                    return Change(RegisteredPaletteCall.Post("sessions", new { host, expected_route = Route(host) }, mutation: true),
                        $"SSH 主机：{host}", ct, [host], receipt: row => Guid.TryParse(Field(row, "id"), out _));
                }, mutation: true);
                return true;
            case "ssh_session_list":
            case "ssh_session_read":
            case "ssh_session_write":
            case "ssh_session_close":
            case "resident_session_exec":
            case "resident_session_close":
                SessionForm();
                return true;
            case "ssh_session_usage":
                ReadAction("sessions/usage");
                return true;
            default:
                return false;
        }
    }

    private void ExecutionForm()
    {
        bool multiple = tool.Name is "ssh_exec_multi" or "ssh_exec_compare" or "ssh_task_start_multi";
        if (multiple) Hosts(); else Host();
        Text("Command", "命令", target.Command ?? "", multiline: true);
        Text("Timeout", "超时秒数", "30");
        if (tool.Name != "ssh_preview_exec")
        {
            if (tool.Name is "ssh_exec" or "ssh_task_start")
                Text("Stdin", "标准输入（可选）", multiline: true);
            Text("Reason", "执行原因（可选）");
            Text("Change", "变更编号（可选）");
        }
        ActionButton("预览风险与策略", "Preview", async ct =>
        {
            var (hosts, command, timeout, body) = Inputs();
            await Inspect(RegisteredPaletteCall.Post("exec/preview", body), ct, hosts);
        });
        if (tool.Name == "ssh_preview_exec") return;
        ActionButton(tool.Name.StartsWith("ssh_task_start", StringComparison.Ordinal) ? "启动后台任务…" : "运行命令…", "Submit", async ct =>
        {
            var (hosts, command, timeout, body) = Inputs();
            await Recheck(ct, hosts);
            var preview = await Request(RegisteredPaletteCall.Post("exec/preview", body), ct);
            Show(preview);
            if (RowsSafe(Member(preview, "targets")).Any(row => Member(row, "blocked").ValueKind == JsonValueKind.True))
                throw new InvalidDataException("审批策略阻止执行所选命令。");
            string endpoint = tool.Name switch
            {
                "ssh_task_start" => "tasks",
                "ssh_task_start_multi" => "tasks/multi",
                "ssh_exec_multi" or "ssh_exec_compare" => "exec-multi",
                _ => "exec"
            };
            string requestId = Guid.NewGuid().ToString("D");
            object request = multiple
                ? new { hosts, command, timeout_secs = timeout, force = false, expected_routes = Routes(hosts),
                    reason = Optional("Reason"), change_id = Optional("Change"), request_id = requestId, strict_preflight = true }
                : new { host = hosts[0], command, timeout_secs = timeout, force = false, expected_route = Route(hosts[0]),
                    stdin = Optional("Stdin"), reason = Optional("Reason"), change_id = Optional("Change"), request_id = requestId };
            string summary = $"SSH 主机：{string.Join("、", hosts)}\n风险：{Field(preview, "overall_risk")}\n" +
                $"需要审批：{Field(preview, "requires_approval")}\n超时：{timeout} 秒\n\n{command}";
            if (endpoint != "exec-multi" || tool.Name != "ssh_exec_compare")
            {
                await Change(RegisteredPaletteCall.Post(endpoint, request, mutation: true), summary, ct, hosts, receipt: endpoint switch
                {
                    "exec" => row => Field(row, "host") == hosts[0] &&
                        Member(row, "exit_code").ValueKind is JsonValueKind.Number or JsonValueKind.Null &&
                        Member(row, "stdout").ValueKind == JsonValueKind.String && Member(row, "stderr").ValueKind == JsonValueKind.String,
                    "tasks" => row => Field(row, "host") == hosts[0] && RegisteredPaletteModel.TaskId(Field(row, "task_id")),
                    "exec-multi" => raw => ReadExecutionBatch(raw, hosts) != null,
                    _ => null
                });
                return;
            }
            if (!await Confirm("执行并比较结果？", summary)) return;
            await Recheck(ct, hosts);
            var raw = await Request(RegisteredPaletteCall.Post(endpoint, request, mutation: true), ct);
            var result = ReadExecutionBatch(raw, hosts) ?? throw new ManagementResultUnknownException(
                new InvalidDataException("执行回执与提交的主机列表不一致。"));
            if (result.Results.Any(row => row.ErrorDetails?.OutcomeUnknown == true))
                throw new ManagementResultUnknownException(new InvalidDataException("至少一台主机的结果待确认。"));
            Show(JsonSerializer.SerializeToElement(new { comparison = ExecutionModel.Compare(result.Results), result }));
            status.Text = "已比较此次实际执行结果。";
            dirty = false;
        }, mutation: true);

        (string[] Hosts, string Command, int Timeout, object Body) Inputs()
        {
            string[] hosts = multiple ? HostSelection() : [Required("Host")];
            if (tool.Name == "ssh_exec_compare" && hosts.Length < 2)
                throw new InvalidDataException("请选择至少两台主机进行比较。");
            string command = Required("Command");
            int timeout = Number("Timeout", 1, 600);
            object body = multiple ? new { hosts, command, timeout_secs = timeout }
                : new { host = hosts[0], command, timeout_secs = timeout };
            return (hosts, command, timeout, body);
        }
    }

    private static ExecMultiBatch? ReadExecutionBatch(JsonElement raw, string[] hosts)
    {
        if (raw.ValueKind != JsonValueKind.Object) return null;
        ExecMultiBatch batch;
        try { batch = ExecMultiParser.Parse(raw); }
        catch (Exception error) when (error is InvalidOperationException or InvalidDataException or JsonException)
        { return null; }
        var names = batch.Results.Select(row => row.Host).ToHashSet(StringComparer.Ordinal);
        return batch.TotalHosts == hosts.Length && names.Count == batch.Results.Length && names.All(host => hosts.Contains(host, StringComparer.Ordinal)) &&
            batch.Results.All(row => row.Result?.Host == row.Host || row.Result == null && row.Error != null) &&
            batch.Results.Length + batch.Skipped == hosts.Length ? batch : null;
    }

    private void EnvironmentForm(bool resident)
    {
        var environment = Choice("Environment", "所选服务的环境", [], fixedValue: target.Object != null);
        var sources = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        var containers = new Dictionary<string, ContainerDiscoveryTarget>(StringComparer.Ordinal);
        bool discover = !resident && scope.Service && scope.Trusted && scope.Has("containers.discover") &&
            scope.Has("containers.capture-target") && scope.Binding.Local.Capabilities?.Contains("remote.workflow.service_management") == true;
        loading.Add(async ct =>
        {
            var environments = Rows(await Read("local-environments", ct), "environments");
            foreach (var row in environments.Where(row => Member(row, "valid").ValueKind == JsonValueKind.True))
            {
                string id = Field(row, "id");
                if (id.StartsWith("local:", StringComparison.Ordinal)) sources.Add(id, row);
            }
            if (discover)
            {
                var discovered = await Read(RemoteContainerService.ContainersPath(false, null), ct);
                foreach (var item in Rows(discovered, "containers"))
                {
                    var container = item.Deserialize<ContainerDiscoveryTarget>(DaemonClient.ReviewJson);
                    if (container is { Platform: "docker" or "wslc" or "apple", ContainerId.Length: > 0, ExecArgs: not null })
                        containers.Add(ContainerCaptureTarget.From(container).Host, container);
                }
            }
            var ids = new[] { "local" }.Concat(sources.Keys).Concat(containers.Keys).ToArray();
            environment.ItemsSource = ids;
            if (target.Object != null && !ids.Contains(target.Object, StringComparer.Ordinal))
                throw new InvalidDataException("所选服务上没有这个可用环境或运行中的容器。");
            environment.SelectedItem = target.Object;
        });
        if (!resident)
        {
            Text("Command", "命令", multiline: true);
            Text("Timeout", "超时秒数", "30");
            ActionButton("检查命令风险", "Preview", ct => Inspect(RegisteredPaletteCall.Post("risk/check", new
            {
                host = Required("Environment"), command = Required("Command")
            }), ct));
        }
        ActionButton(resident ? "打开常驻 Shell…" : "在所选服务执行…", "Submit", async ct =>
        {
            string host = Required("Environment");
            await Recheck(ct);
            if (resident)
            {
                await Change(RegisteredPaletteCall.Post("resident-sessions", new { host, force = false }, mutation: true),
                    $"常驻环境：{host}", ct, validateTarget: RecheckEnvironment);
                return;
            }
            string command = Required("Command");
            var request = new ExecRequest(host, command, Force: false, TimeoutSecs: Number("Timeout", 1, 600));
            var summary = $"远端服务环境：{host}\n\n{command}";
            if (containers.TryGetValue(host, out var container))
            {
                var selection = new ContainerSelection(container,
                    new RemoteContainerService(scope.Binding.Alias, scope.Binding.Registry.Revision,
                        scope.Binding.Local, scope.Binding.Peer, true, true));
                request = selection.BindRequest(request);
                summary = selection.Confirmation(command);
            }
            await Change(RegisteredPaletteCall.Post("local-exec", request, mutation: true), summary, ct,
                receipt: row => Field(row, "host") == request.Host && Field(row, "command") == request.Command,
                validateTarget: RecheckEnvironment);

            async Task RecheckEnvironment(CancellationToken token)
            {
                if (sources.TryGetValue(host, out var previous))
                {
                    var current = Rows(await Read("local-environments", token), "environments")
                        .SingleOrDefault(row => Field(row, "id") == host);
                    if (current.ValueKind == JsonValueKind.Undefined || current.GetRawText() != previous.GetRawText())
                        throw new InvalidDataException("登记服务的环境已变化，请重新选择。");
                }
                if (containers.TryGetValue(host, out var expected))
                {
                    var current = Rows(await Read(RemoteContainerService.ContainersPath(false, null), token), "containers")
                        .Where(row => Field(row, "id") == expected.Id).ToArray();
                    var input = current.Length == 1
                        ? current[0].Deserialize<ContainerDiscoveryTarget>(DaemonClient.ReviewJson) : null;
                    if (input == null ||
                        JsonSerializer.Serialize(ContainerCaptureTarget.From(input)) != JsonSerializer.Serialize(ContainerCaptureTarget.From(expected)))
                        throw new InvalidDataException("登记服务的容器身份已变化，请重新选择。");
                }
            }
        }, mutation: true);
    }

    private void TaskForm()
    {
        if (tool.Name == "ssh_task_list" && target.Object == null)
        {
            ReadAction("tasks", "读取后台任务");
            return;
        }
        ObjectList("Task", "后台任务 ID", "tasks", "task_id", "tasks");
        string Path() => $"tasks/{Part(Required("Task"))}";
        if (tool.Name == "ssh_task_poll")
        {
            var stdout = Text("Stdout", "标准输出字节位移", "0");
            var stderr = Text("Stderr", "标准错误字节位移", "0");
            Text("MaxBytes", "每个输出的最大字节数", "65536");
            ActionButton("读取增量并前移", "Read", async ct =>
            {
                if (!ulong.TryParse(stdout.Text, out var outAt) || !ulong.TryParse(stderr.Text, out var errAt))
                    throw new InvalidDataException("输出位移应为非负整数。");
                await Recheck(ct, expectedObject: "Task");
                var page = await Request(RegisteredPaletteCall.Post(Path() + "/output", new
                {
                    stdout_offset = outAt, stderr_offset = errAt, max_bytes = Number("MaxBytes", 1, 1_048_576)
                }), ct);
                string nextOut = Field(Member(page, "stdout"), "next_offset");
                string nextErr = Field(Member(page, "stderr"), "next_offset");
                if (!ulong.TryParse(nextOut, out _) || !ulong.TryParse(nextErr, out _))
                    throw new InvalidDataException("服务未返回输出位移。");
                stdout.Text = nextOut;
                stderr.Text = nextErr;
                Show(page);
                status.Text = "已读取当前任务的增量输出。";
            });
            return;
        }
        ActionButton("读取当前任务", "Read", ct =>
            Inspect(RegisteredPaletteCall.Get(Path() + (tool.Name == "ssh_task_result" ? "/result" : "")), ct, reference: "Task"));
        if (tool.Name == "ssh_task_stop")
            ActionButton("停止任务…", "Submit", ct => Change(RegisteredPaletteCall.Post(Path() + "/stop", mutation: true),
                $"任务：{Required("Task")}\nSSH 主机：{Field(Selected("Task"), "host")}", ct, reference: "Task"), mutation: true);
    }

    private void SessionForm()
    {
        bool resident = tool.Name.StartsWith("resident_", StringComparison.Ordinal);
        string collection = resident ? "resident-sessions" : "sessions";
        string key = resident ? "Resident" : "Session";
        if (tool.Name == "ssh_session_list" && target.Object == null)
        {
            ReadAction(collection, "读取持久会话");
            return;
        }
        ObjectList(key, resident ? "常驻 Shell ID" : "持久会话 ID", collection);
        string Path() => $"{collection}/{Part(Required(key))}";
        string Detail() => $"会话：{Required(key)}\n目标：{Field(Selected(key), "host")}";
        if (resident)
            ActionButton("读取当前缓冲区", "Read", ct => Inspect(RegisteredPaletteCall.Get(Path()), ct, reference: key));
        switch (tool.Name)
        {
            case "ssh_session_read":
                Text("Timeout", "等待毫秒数", "1000");
                ActionButton("读取并消费输出…", "Consume", ct => Change(new(HttpMethod.Get,
                    Path() + $"/read?timeout_ms={Number("Timeout", 0, 30_000)}", Mutation: true),
                    Detail(), ct, reference: key), mutation: true);
                break;
            case "ssh_session_write":
            case "resident_session_exec":
                Text("Command", resident ? "命令" : "原样发送的输入", multiline: true);
                if (resident) Text("Timeout", "超时秒数", "30");
                ActionButton(resident ? "执行命令…" : "发送输入…", "Submit", ct =>
                {
                    string command = resident ? Required("Command") : Value("Command");
                    if (!resident && (command.Length == 0 || command.Contains('\0')))
                        throw new InvalidDataException("请输入要原样发送的内容，可以只发送回车。");
                    object body = resident ? new { command, force = false, timeout_secs = Number("Timeout", 1, 600) } :
                        new { input = command, force = false };
                    return Change(RegisteredPaletteCall.Post(Path() + (resident ? "/exec" : "/write"), body, mutation: true),
                        Detail() + "\n\n" + command, ct, reference: key);
                }, mutation: true);
                break;
            case "ssh_session_close":
            case "resident_session_close":
                ActionButton("关闭会话…", "Submit", ct => Change(new(HttpMethod.Delete, Path(), Mutation: true),
                    Detail(), ct, reference: key), mutation: true);
                break;
        }
    }
}
