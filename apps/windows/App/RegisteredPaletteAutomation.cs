using System;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class RegisteredPaletteOperation
{
    private bool ConfigureAutomation()
    {
        switch (tool.Name)
        {
            case "ssh_forward_add":
            case "ssh_forward_control":
            case "ssh_forward_remove":
            case "ssh_forward_list":
                ForwardForm();
                return true;
            case "ssh_playbook_save":
            case "ssh_playbook_delete":
            case "ssh_playbook_list":
            case "ssh_playbook_run":
            case "ssh_playbook_dry_run":
            case "ssh_playbook_status":
                PlaybookForm();
                return true;
            case "ssh_snippet_save":
            case "ssh_snippet_delete":
            case "ssh_snippet_list":
            case "ssh_snippet_run":
                SnippetForm();
                return true;
            case "ssh_transfer":
                TransferForm();
                return true;
            case "ssh_approval_list":
            case "ssh_approval_respond":
                ApprovalForm();
                return true;
            case "ssh_gate_status":
                ReadAction("gate");
                return true;
            case "ssh_add_host":
                HostAddForm();
                return true;
            case "ssh_remove_host":
                Host();
                ActionButton("移除主机…", "Submit", ct =>
                {
                    string host = Required("Host");
                    var expected = scope.Hosts.Single(entry => entry.Name == host);
                    return Change(RegisteredPaletteCall.Post("host-removals", new
                    {
                        expected, expected_instance = scope.Binding.Peer.InstanceId
                    }, mutation: true), $"{expected.Name}\n{expected.Address}", ct, [host]);
                }, mutation: true);
                return true;
            case "ssh_import_config":
                Text("ConfigPath", "登记服务机器上的绝对配置路径", target.Path ?? "", readOnly: target.Path != null);
                ActionButton("确认导入…", "Submit", ct =>
                {
                    string? path = Optional("ConfigPath");
                    if (path != null && !RegisteredPaletteModel.AbsolutePath(path) && !Path.IsPathFullyQualified(path))
                        throw new InvalidDataException("请填写服务机器上的绝对配置路径。");
                    return Change(RegisteredPaletteCall.Post("hosts/import", new { path }, mutation: true),
                        $"服务端 SSH 配置：{path ?? "服务账号的 ~/.ssh/config"}", ct);
                }, mutation: true);
                return true;
            case "containers_start_service":
                RuntimeForm();
                return true;
            default:
                return false;
        }
    }

    private void HostAddForm()
    {
        Text("Alias", "主机别名");
        Text("Address", "SSH 地址");
        Text("Port", "端口", "22");
        Text("User", "用户名（可选）");
        Text("Key", "服务机器上的密钥路径（可选）");
        Text("Tags", "标签，每行一项", multiline: true);
        ActionButton("新增主机…", "Submit", ct =>
        {
            string name = Required("Alias");
            if (ExecutionModel.IsLocal(name) || scope.Hosts.Any(host => host.Name == name))
                throw new InvalidDataException("请选择未使用的 SSH 主机别名。");
            var entry = new HostEntry(name, Required("Address"), Optional("User"), Number("Port", 1, 65_535),
                Lines(Value("Tags")), Optional("Key"));
            return Change(new(HttpMethod.Put, "hosts", new { intent = "create", host = entry }, Mutation: true),
                $"{entry.Name}\n{entry.Address}\n密钥：{entry.KeyPath}", ct);
        }, mutation: true);
    }

    private void ForwardForm()
    {
        if (tool.Name == "ssh_forward_add")
        {
            Host();
            Choice("Direction", "转发方向", ["local", "remote"], "local");
            Text("BindPort", "监听端口（0 自动分配）", "0");
            Text("TargetHost", "目标地址", "127.0.0.1");
            Text("TargetPort", "目标端口", "0");
            ActionButton("新增隧道…", "Submit", ct =>
            {
                string host = Required("Host"), direction = Required("Direction");
                int bindPort = Number("BindPort", 0, 65_535), targetPort = Number("TargetPort", 1, 65_535);
                string targetHost = Required("TargetHost");
                return Change(RegisteredPaletteCall.Post("forwards", new
                {
                    host, direction, bind_port = bindPort, target_host = targetHost, target_port = targetPort
                }, mutation: true), $"{host} · {direction}\n{bindPort} → {targetHost}:{targetPort}", ct, [host]);
            }, mutation: true);
            return;
        }
        if (tool.Name == "ssh_forward_list" && target.Object == null)
        {
            ReadAction("forwards", "读取隧道规则");
            if (scope.Has("forwards.stats")) ReadAction("forwards/stats", "读取隧道统计", "Stats");
            return;
        }
        ObjectList("Forward", "隧道 UUID", "forwards");
        if (tool.Name == "ssh_forward_list") return;
        if (tool.Name == "ssh_forward_control")
            Choice("ForwardAction", "控制操作", ["probe", "start", "stop", "restart"], "probe");
        ActionButton(tool.Name == "ssh_forward_remove" ? "移除隧道…" : "继续隧道操作…", "Submit", async ct =>
        {
            Guid id = Guid.ParseExact(Required("Forward"), "D");
            string action = tool.Name == "ssh_forward_remove" ? "remove" : Required("ForwardAction");
            var row = Selected("Forward");
            var call = RegisteredPaletteCall.Post("forwards/control", new { action, ids = new[] { id } },
                mutation: action != "probe");
            if (action == "probe") await Inspect(call, ct, reference: "Forward");
            else await Change(call, $"隧道：{id:D}\n主机：{Field(row, "host")}\n操作：{action}", ct, reference: "Forward");
        }, mutation: true);
    }

    private void PlaybookForm()
    {
        if (tool.Name == "ssh_playbook_status")
        {
            ObjectList("Run", "剧本运行 UUID", "playbooks/runs", "run_id", "runs");
            ActionButton("查看运行详情", "Read", ct => Inspect(
                RegisteredPaletteCall.Get($"playbooks/runs/{Part(Required("Run"))}"), ct, reference: "Run"));
            return;
        }
        string path = scope.Has("playbooks.documents_checked") ? "playbooks/documents" : "playbooks";
        if (tool.Name == "ssh_playbook_list" && target.Object == null)
        {
            ReadAction(path, "读取剧本列表");
            return;
        }
        if (tool.Name == "ssh_playbook_save")
        {
            DefinitionEditor(path, "剧本定义", "{\n  \"name\": \"\",\n  \"steps\": []\n}", checkedDocument: true);
            return;
        }
        ObjectList("Playbook", "剧本名称", path, "name");
        if (tool.Name == "ssh_playbook_delete")
        {
            ActionButton("删除剧本…", "Submit", ct => Change(new(HttpMethod.Delete, "playbooks/" + Part(Required("Playbook")), Mutation: true),
                $"剧本：{Required("Playbook")}", ct, reference: "Playbook"), mutation: true);
            return;
        }
        if (tool.Name == "ssh_playbook_list") return;
        bool run = tool.Name == "ssh_playbook_run";
        if (run) Host();
        Text("Parameters", "运行参数 JSON 对象", "{}", multiline: true);
        RegisteredPaletteCall Preview(string name, JsonElement definition, JsonElement parameters) =>
            RegisteredPaletteCall.Post($"playbooks/{Part(name)}/dry-run", new { expected_playbook = definition, @params = parameters });
        ActionButton("预演剧本", "Preview", ct => Inspect(
            Preview(Required("Playbook"), Selected("Playbook"), Json(Value("Parameters"), JsonValueKind.Object)), ct, reference: "Playbook"));
        if (!run) return;
        ActionButton("预演并运行剧本…", "Submit", async ct =>
        {
            string name = Required("Playbook"), host = Required("Host");
            JsonElement previous = Selected("Playbook"), parameters = Json(Value("Parameters"), JsonValueKind.Object);
            await Recheck(ct, [host], "Playbook");
            var preview = await Request(Preview(name, previous, parameters), ct);
            Show(preview);
            await Change(RegisteredPaletteCall.Post("playbooks/run", new
            {
                playbook = name, host, expected_playbook = previous, @params = parameters, expected_route = Route(host), force = false
            }, mutation: true), $"剧本：{name}\nSSH 主机：{host}\n\n{output.Text}", ct, [host], "Playbook");
        }, mutation: true);
    }

    private void SnippetForm()
    {
        if (tool.Name == "ssh_snippet_list" && target.Object == null)
        {
            ReadAction("snippets", "读取片段列表");
            return;
        }
        if (tool.Name == "ssh_snippet_save")
        {
            DefinitionEditor("snippets", "命令片段定义", "{\n  \"name\": \"\",\n  \"command\": \"\"\n}", checkedDocument: false);
            return;
        }
        ObjectList("Snippet", "片段名称", "snippets", "name");
        if (tool.Name == "ssh_snippet_delete")
        {
            ActionButton("删除片段…", "Submit", ct => Change(new(HttpMethod.Delete, "snippets/" + Part(Required("Snippet")), Mutation: true),
                $"片段：{Required("Snippet")}", ct, reference: "Snippet"), mutation: true);
            return;
        }
        if (tool.Name == "ssh_snippet_list") return;
        Hosts();
        Text("Parameters", "运行参数 JSON 对象", "{}", multiline: true);
        ActionButton("预览片段", "Preview", ct =>
        {
            var hosts = HostSelection();
            return Inspect(SnippetCall(hosts, true), ct, hosts, "Snippet");
        });
        ActionButton("预览并执行片段…", "Submit", async ct =>
        {
            var hosts = HostSelection();
            var request = SnippetCall(hosts, false);
            await Recheck(ct, hosts, "Snippet");
            var preview = await Request(SnippetCall(hosts, true), ct);
            Show(preview);
            await Change(request, $"片段：{Required("Snippet")}\nSSH 主机：{string.Join("、", hosts)}\n\n{Field(preview, "command")}",
                ct, hosts, "Snippet");
        }, mutation: true);

        RegisteredPaletteCall SnippetCall(string[] hosts, bool preview) => RegisteredPaletteCall.Post("snippets/run", new
        {
            name = Required("Snippet"), hosts, @params = Json(Value("Parameters"), JsonValueKind.Object),
            preview, expected_snippet = Selected("Snippet"), expected_routes = Routes(hosts), force = false
        }, mutation: !preview);
    }

    private void DefinitionEditor(string path, string title, string template, bool checkedDocument)
    {
        var chooser = Choice("Definition", "加载已有定义", []);
        var editor = Text("Document", title + " JSON", template, multiline: true);
        JsonElement[] definitions = [];
        JsonElement? expected = null;
        loading.Add(async ct =>
        {
            definitions = Rows(await Read(path, ct));
            chooser.ItemsSource = definitions.Select(row => Field(row, "name")).ToArray();
            if (target.Object != null)
            {
                expected = definitions.SingleOrDefault(row => Field(row, "name") == target.Object);
                if (expected is { ValueKind: JsonValueKind.Object } existing)
                {
                    chooser.SelectedItem = target.Object;
                    editor.Text = JsonSerializer.Serialize(existing, Pretty);
                }
                else
                {
                    expected = null;
                    var node = System.Text.Json.Nodes.JsonNode.Parse(template)!.AsObject();
                    node["name"] = target.Object;
                    editor.Text = node.ToJsonString(Pretty);
                }
                chooser.IsEnabled = false;
            }
        });
        ActionButton("加载所选定义…", "Read", async ct =>
        {
            var selectedName = Required("Definition");
            if (dirty && !await Confirm("替换编辑区草稿？", $"加载「{selectedName}」的已读定义。")) return;
            await Recheck(ct);
            var definition = definitions.Single(row => Field(row, "name") == selectedName);
            var refreshed = Rows(await Read(path, ct)).SingleOrDefault(row => Field(row, "name") == selectedName);
            if (refreshed.ValueKind == JsonValueKind.Undefined || definition.GetRawText() != refreshed.GetRawText())
                throw new InvalidDataException("所选定义已变化，请重新打开操作。");
            expected = definition;
            editor.Text = JsonSerializer.Serialize(definition, Pretty);
            dirty = true;
        });
        ActionButton("保存定义…", "Submit", async ct =>
        {
            var document = Json(editor.Text, JsonValueKind.Object);
            string name = Field(document, "name");
            if (string.IsNullOrWhiteSpace(name) || target.Object != null && target.Object != name ||
                expected is { } original && Field(original, "name") != name)
                throw new InvalidDataException("请保持当前目标的完整名称。");
            var current = Rows(await Read(path, ct)).SingleOrDefault(row => Field(row, "name") == name);
            if (expected == null ? current.ValueKind != JsonValueKind.Undefined
                : current.ValueKind == JsonValueKind.Undefined || current.GetRawText() != expected.Value.GetRawText())
                throw new InvalidDataException("已有同名定义或当前定义已变化。请先加载它。");
            object body = checkedDocument ? new { document, expected } : document;
            await Change(RegisteredPaletteCall.Post(path, body, mutation: true),
                $"{title}「{name}」\n\n{editor.Text}", ct);
        }, mutation: true);
    }

    private void TransferForm()
    {
        ObjectList("Transfer", "传输 UUID", "transfers", "transfer_id", "transfers");
        string TransferPath() => $"transfers/{Part(Required("Transfer"))}";
        ActionButton("刷新所选传输", "Read", ct => Inspect(RegisteredPaletteCall.Get(TransferPath()), ct, reference: "Transfer"));
        Choice("TransferAction", "传输控制", scope.Has("sftp.exchange.restart") ? ["pause", "resume", "restart"] : ["pause", "resume"]);
        ActionButton("应用传输控制…", "Submit", ct =>
        {
            string action = Required("TransferAction");
            return Change(RegisteredPaletteCall.Post(TransferPath() + "/" + action, mutation: true),
                $"传输：{Required("Transfer")}\n操作：{action}", ct, reference: "Transfer");
        }, mutation: true);
        if (target.Object != null || !scope.Has("sftp.managed_exchange")) return;
        Host(title: "源 SSH 主机");
        Text("Path", "源绝对路径");
        Host("DestinationHost", "目标 SSH 主机");
        Text("Destination", "目标绝对路径");
        ActionButton("启动跨主机传输…", "StartTransfer", async ct =>
        {
            string host = Required("Host"), path = FilePath(allowRoot: false);
            string destinationHost = Required("DestinationHost"), destinationPath = FilePath("Destination", allowRoot: false);
            Guid id = Guid.NewGuid();
            var call = RegisteredPaletteCall.Post("transfers", new
            {
                host, path, operation = "exchange", destination_host = destinationHost,
                destination_path = destinationPath, transfer_id = id, expected_routes = Routes(new[] { host, destinationHost })
            }, mutation: true);
            await Change(call, $"{id:D}\n{host} · {path}\n→ {destinationHost} · {destinationPath}", ct, [host, destinationHost]);
        }, mutation: true);
    }

    private void ApprovalForm()
    {
        if (tool.Name == "ssh_approval_list" && target.Object == null)
        {
            if (target.Host == null) ReadAction("approvals", "读取待审批事项");
            else
            {
                Text("Host", "仅显示该 SSH 主机的待审批项", target.Host, readOnly: true);
                ActionButton("读取待审批事项", "Read", async ct =>
                {
                    await Recheck(ct);
                    var items = Rows(await Read("approvals", ct));
                    window.RequireBroker(source);
                    Show(JsonSerializer.SerializeToElement(items.Where(row => Field(row, "host") == target.Host).ToArray()));
                    status.Text = "已读取所选 SSH 主机的待审批项。";
                });
            }
            return;
        }
        ObjectList("Approval", "审批 UUID", "approvals");
        if (tool.Name == "ssh_approval_list") return;
        Choice("Decision", "审批决定", ["approve", "reject"]);
        bool rewrite = scope.Has("remote.workflow.approval_rewrite");
        if (rewrite) Text("Rewrite", "批准时的替换命令（可选）", multiline: true);
        ActionButton("提交审批决定…", "Submit", ct =>
        {
            string id = Required("Approval"), decision = Required("Decision");
            string? replacement = rewrite ? Optional("Rewrite") : null;
            var item = Selected("Approval");
            var call = new RegisteredPaletteCall(HttpMethod.Post, $"approvals/{Part(id)}/{decision}",
                replacement != null && decision == "approve" ? new { command = replacement } : null, Mutation: true, Approval: true);
            return Change(call, $"{decision} · {id}\n主机：{Field(item, "host")}\n\n{replacement ?? Field(item, "command")}",
                ct, reference: "Approval");
        }, mutation: true);
    }

    private void RuntimeForm()
    {
        string? initial = target.Object;
        var chooser = Choice("Runtime", "所选服务的容器运行时", [], fixedValue: initial != null);
        loading.Add(async ct =>
        {
            var runtimes = Rows(await Read("containers/runtimes", ct), "runtimes");
            var choices = runtimes.Where(row => Member(row, "supported").ValueKind == JsonValueKind.True &&
                Field(row, "start_command").Length > 0).Select(row => Field(row, "runtime")).ToArray();
            if (initial != null && !choices.Contains(initial, StringComparer.Ordinal))
                throw new InvalidDataException("当前服务没有可启动的所选运行时。");
            chooser.ItemsSource = choices;
            chooser.SelectedItem = initial;
            Show(JsonSerializer.SerializeToElement(runtimes));
        });
        ActionButton("启动运行时…", "Submit", ct =>
        {
            string runtime = Required("Runtime");
            return Change(RegisteredPaletteCall.Post("containers/start-service", new { runtime }, mutation: true),
                $"服务端容器运行时：{runtime}", ct);
        }, mutation: true);
    }

    private static string[] Lines(string raw) => raw.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
}
