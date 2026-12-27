using System;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.Storage.Pickers;

namespace Agent2SSHNative;

internal sealed partial class RegisteredPaletteOperation
{
    private bool ConfigureSettings()
    {
        switch (tool.Name)
        {
            case "ssh_list_daemons":
            case "ssh_daemons_view":
            case "ssh_daemon_diagnose":
            case "ssh_daemon_version_check":
                ServiceReport();
                return true;
            case "ssh_approval_policies_list":
            case "ssh_approval_check":
                PolicyForm();
                return true;
            case "ssh_webhook_config":
                WebhookForm();
                return true;
            case "ssh_config_export":
            case "ssh_config_import":
            case "ssh_config_import_preview":
            case "ssh_sync_diff":
            case "ssh_sync_export":
                ConfigurationForm();
                return true;
            case "ssh_algo_prefs_get":
            case "ssh_algo_prefs_set":
            case "ssh_algo_prefs_clear":
                PreferencesForm();
                return true;
            case "ssh_audit":
            case "ssh_audit_export":
                AuditForm();
                return true;
            case "ssh_doctor":
                ReadAction("doctor", "检查所选服务");
                return true;
            case "ssh_metrics":
                ReadAction("metrics", "查看实时指标");
                return true;
            case "ssh_metrics_trend":
                Choice("Period", "指标周期", new[] { "24h", "7d", "30d", "all" }, "24h");
                ActionButton("查询趋势", "Read", ct => Inspect(RegisteredPaletteCall.Get(
                    "metrics/trend?period=" + Required("Period")), ct));
                return true;
            case "ssh_health_snapshot":
                HealthForm();
                return true;
            default:
                bool redact = tool.Name.StartsWith("ssh_redact_rule_", StringComparison.Ordinal);
                if (!redact && !tool.Name.StartsWith("ssh_highlight_rule_", StringComparison.Ordinal)) return false;
                RuleForm(redact, tool.Name.Split('_').Last());
                return true;
        }
    }

    private void ServiceReport()
    {
        var binding = scope.Binding;
        Text("ServiceName", "当前登记服务", binding.Alias, readOnly: true);
        ActionButton("重新核对服务", "Read", async ct =>
        {
            await Recheck(ct);
            var peer = await Read("health", ct);
            var report = new
            {
                selected = binding.Alias,
                broker_version = binding.Local.Version,
                peer_version = Field(peer, "version"),
                instance = binding.Peer.InstanceId,
                capabilities = Member(peer, "capabilities"),
                registered_services = binding.Registry.Entries.Select(entry => entry.Alias).ToArray()
            };
            Show(JsonSerializer.SerializeToElement(report));
            status.Text = tool.Name switch
            {
                "ssh_daemon_version_check" => report.peer_version == report.broker_version
                    ? "两端版本一致。" : "版本不同，请以两端共同声明的能力为准。",
                "ssh_daemon_diagnose" => "登记服务可达，已核对登记和两端实例。",
                _ => "已读取登记列表并核实所选服务。"
            };
        });
    }

    private void HealthForm()
    {
        ReadAction("health-snapshot", "上次快照");
        Hosts();
        Text("Timeout", "单台探测超时（1–120 秒）", "12");
        ActionButton("采集所选主机…", "Submit", async ct =>
        {
            var hosts = HostSelection();
            await Recheck(ct, hosts);
            var b = scope.Binding;
            var binding = new HealthServiceBinding(b.Alias, b.Registry.Revision, b.Prefix, b.Local, b.Peer);
            var options = await source.ReadHealthCollectionOptions(binding, ct);
            var plan = options.Plan(hosts.ToHashSet(StringComparer.Ordinal), Value("Timeout"))
                ?? throw new InvalidDataException("请核对探测目标和超时时间。");
            if (!await Confirm("发起 SSH 健康采集？", string.Join("\n", plan.Targets.Select(t => t.Display)))) return;
            await Recheck(ct, hosts);
            await source.ValidateHealthCollectionPlan(plan, ct);
            window.RequireBroker(source);
            try
            {
                sent = true;
                var result = await source.CollectHealth(plan);
                window.RequireBroker(source);
                Show(JsonSerializer.SerializeToElement(result));
                status.Text = "已收到所选主机的采集回执。";
                dirty = false;
            }
            catch (HealthCollectionUnknownException ex) { throw new ManagementResultUnknownException(ex); }
        }, true);
    }

    private void PolicyForm()
    {
        const string route = "approval/policies/editor";
        if (tool.Name == "ssh_approval_check")
        {
            Host();
            Text("Command", "待匹配命令（只读检查）", multiline: true);
            ActionButton("检查匹配", "Preview", async ct =>
            {
                string host = Required("Host");
                await Recheck(ct, new[] { host });
                var current = await Read(route, ct);
                var body = new { host, command = Required("Command"), rules = Member(current, "rules") };
                await Inspect(new(HttpMethod.Post, "approval/policies/preview", body, Approval: true), ct, [host]);
            });
            return;
        }
        string? revision = null;
        var rules = Text("Rules", "按顺序编辑规则（JSON 数组，保留原规则的 origin）", multiline: true);
        async Task Load(CancellationToken ct)
        {
            var current = await Read(route, ct);
            revision = Field(current, "revision");
            rules.Text = JsonSerializer.Serialize(Member(current, "rules"), Pretty);
            Show(current);
        }
        loading.Add(Load);
        ActionButton("重新读取", "Read", async ct =>
        {
            if (dirty && !await Confirm("放弃策略草稿？", "重新读取将替换当前编辑内容。")) return;
            await Recheck(ct);
            await Load(ct);
            dirty = false;
        });
        ActionButton("保存策略…", "Submit", async ct =>
        {
            if (string.IsNullOrEmpty(revision)) throw new InvalidDataException("请重新读取策略版本。");
            var items = Json(Required("Rules"), JsonValueKind.Array);
            await Change(new(HttpMethod.Put, route, new { revision, rules = items }, true, true),
                $"将保存 {items.GetArrayLength()} 项策略，请核对顺序与启用状态。", ct,
                receipt: row => Field(row, "revision").Length != 0);
            if (!dirty && !unknown) await Load(ct);
        }, true);
    }

    private void AuditForm()
    {
        Text("Host", "主机别名（可选）", target.Host ?? "");
        Text("Agent", "Agent（可选）");
        Text("Decision", "决定（可选）");
        Text("Search", "关键词");
        Text("Since", "开始日期（可选）");
        Text("Until", "结束日期（可选）");
        Text("Limit", "最多记录数", "100");
        AuditQuery Filter()
        {
            if (!AuditExportData.TryDate(Value("Since"), false, out var start) ||
                !AuditExportData.TryDate(Value("Until"), true, out var end) || start > end)
                throw new InvalidDataException("请核对起止日期。");
            return new(Value("Host"), Value("Agent"), Value("Decision"), Value("Search"), start, end, Number("Limit", 1, 10000));
        }
        ActionButton("查询记录", "Read", ct => Inspect(RegisteredPaletteCall.Get(Filter().Path()), ct));
        if (tool.Name != "ssh_audit_export") return;
        Choice("Format", "导出格式", new[] { "JSON Lines", "CSV" }, "JSON Lines");
        ActionButton("另存筛选结果…", "Export", async ct =>
        {
            bool csv = Value("Format") == "CSV";
            var path = Filter().Path(csv ? AuditFormat.Csv : AuditFormat.Jsonl);
            await Recheck(ct);
            var text = await source.ExportRegisteredPaletteAudit(scope, path[path.IndexOf('?')..], ct,
                () => window.RequireBroker(source));
            if (string.IsNullOrWhiteSpace(text)) { status.Text = "筛选范围内没有审计记录。"; return; }
            await SaveText("agent2ssh-audit", csv ? ".csv" : ".jsonl", text, ct);
        });
    }

    private async Task SaveText(string name, string extension, string text, CancellationToken ct)
    {
        var picker = new FileSavePicker(window.AppWindow.Id) { SuggestedFileName = name };
        picker.FileTypeChoices.Add(extension[1..].ToUpperInvariant(), [extension]);
        var file = await picker.PickSaveFileAsync();
        if (file == null) { status.Text = "已取消保存。"; return; }
        await Recheck(ct);
        string temp = file.Path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            await File.WriteAllTextAsync(temp, text, new UTF8Encoding(false), ct);
            window.RequireBroker(source);
            File.Move(temp, file.Path, overwrite: true);
            status.Text = $"已保存到 {file.Path}";
        }
        finally { if (File.Exists(temp)) File.Delete(temp); }
    }

    private void ConfigurationForm()
    {
        if (tool.Name == "ssh_config_export")
        {
            ReadAction("config/export", "查看团队配置");
            ActionButton("保存为 JSON…", "Export", async ct =>
            {
                await Recheck(ct);
                var bundle = await Read("config/export", ct);
                await SaveText("agent2ssh-team", ".json", JsonSerializer.Serialize(bundle, Pretty), ct);
            });
            return;
        }
        bool sync = tool.Name.StartsWith("ssh_sync_", StringComparison.Ordinal);
        TextBox? editor = null;
        if (!sync)
        {
            editor = Text("Bundle", "团队配置（JSON）", multiline: true);
            ActionButton("打开 JSON…", "Browse", async ct =>
            {
                var picker = new FileOpenPicker(window.AppWindow.Id);
                picker.FileTypeFilter.Add(".json");
                var file = await picker.PickSingleFileAsync();
                if (file == null) return;
                var text = await File.ReadAllTextAsync(file.Path, ct);
                Json(text, JsonValueKind.Object);
                await Recheck(ct);
                editor.Text = text;
                dirty = true;
            });
        }
        JsonElement? preview = null;
        string? frozen = null;
        async Task<JsonElement> Review(CancellationToken ct)
        {
            await Recheck(ct);
            return sync ? await Read("ssh-sync/diff", ct) :
                await Request(RegisteredPaletteCall.Post("config/import/preview", Json(Required("Bundle"), JsonValueKind.Object)), ct);
        }
        ActionButton("预览差异", "Preview", async ct =>
        {
            preview = null;
            var input = editor?.Text;
            var data = await Review(ct);
            if (editor?.Text != input) throw new InvalidDataException("内容已变化，请重新预览。");
            frozen = input;
            preview = data;
            Show(data);
            status.Text = "仅预览差异。请核对所选服务和配置内容。";
        });
        if (tool.Name is "ssh_sync_diff" or "ssh_config_import_preview") return;
        ActionButton(sync ? "导出到服务设备…" : "导入团队配置…", "Submit", async ct =>
        {
            if (preview is not { } plan || editor?.Text != frozen) throw new InvalidDataException("请先重新预览。");
            var summary = sync ? "写入所选服务账户的 SSH Include 文件。" : Field(plan, "summary");
            if (!await Confirm(tool.Label + "？", summary + "\n" + JsonSerializer.Serialize(plan, Pretty))) return;
            var current = await Review(ct);
            if (!JsonElement.DeepEquals(plan, current) || editor?.Text != frozen)
            {
                preview = null;
                throw new InvalidDataException("预览已过期，请重新核对。");
            }
            var call = sync ? RegisteredPaletteCall.Post("ssh-sync/export", new { }, true) :
                RegisteredPaletteCall.Post("config/import", Json(frozen!, JsonValueKind.Object), true);
            preview = null;
            var reply = await Request(call, ct);
            if (sync ? Field(reply, "path").Length == 0 : !reply.TryGetProperty("hosts_added", out _))
                throw new ManagementResultUnknownException(new InvalidDataException("服务回执不完整。"));
            window.RequireBroker(source);
            Show(reply);
            dirty = false;
            status.Text = "已收到原登记服务回执。";
        }, true);
    }

    private void WebhookForm()
    {
        const string path = "webhook/config";
        var address = Text("Url", "Webhook URL（清空停用）");
        var events = Text("Events", "事件（每行一个）", multiline: true);
        var secret = new PasswordBox { Header = "替换签名密钥（留空保留原密钥）" };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(secret, "RegisteredPaletteSecret");
        secret.PasswordChanged += (_, _) => { if (loaded && !busy) dirty = true; };
        fields.Children.Add(secret);
        string? version = null;
        loading.Add(async ct =>
        {
            var existing = await Read(path, ct);
            address.Text = Field(existing, "url");
            events.Text = string.Join("\n", RowsSafe(Member(existing, "events")).Select(row => row.GetString()));
            version = Field(existing, "revision");
        });
        ReadAction("webhook/status", "查看投递状态");
        ActionButton("保存 Webhook…", "Submit", async ct =>
        {
            if (string.IsNullOrEmpty(version)) throw new InvalidDataException("请重新读取配置版本。");
            var replacement = secret.Password;
            var payload = new
            {
                url = Optional("Url"),
                events = Value("Events").Split(['\n','\r'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries),
                secret = replacement.Length == 0 ? null : replacement, retain_secret = replacement.Length == 0,
                expected_revision = version
            };
            await Change(new(HttpMethod.Put, path, payload, true), $"地址：{payload.url ?? "停用"}\n事件：{string.Join("、", payload.events)}",
                ct, receipt: row => Field(row, "revision").Length != 0);
            if (!dirty && !unknown) { version = null; secret.Password = ""; }
        }, true);
        ActionButton("测试投递…", "Test", ct => dirty
            ? throw new InvalidDataException("请先保存配置或放弃草稿。")
            : Change(RegisteredPaletteCall.Post("webhook/test", new { }, true), "向已保存的 Webhook 发送测试事件。", ct), true);
    }

    private void PreferencesForm()
    {
        const string path = "algo/prefs";
        ReadAction(path, "读取偏好和默认值");
        if (tool.Name == "ssh_algo_prefs_get") return;
        if (tool.Name == "ssh_algo_prefs_clear")
        {
            ActionButton("恢复默认…", "Submit", ct => Change(new(HttpMethod.Delete, path, null, true),
                "清除所选服务的自定义 SSH 算法偏好。", ct), true);
            return;
        }
        var items = new[] { ("kex", "密钥交换"), ("hostkey", "主机密钥"), ("cipher_cs", "加密 · 客户端到服务端"),
            ("cipher_sc", "加密 · 服务端到客户端"), ("mac_cs", "消息认证 · 客户端到服务端"),
            ("mac_sc", "消息认证 · 服务端到客户端"), ("comp_cs", "压缩 · 客户端到服务端"), ("comp_sc", "压缩 · 服务端到客户端") };
        foreach (var (key, title) in items) Text(key, title);
        loading.Add(async ct =>
        {
            var prefs = Member(await Read(path, ct), "prefs");
            foreach (var (key, _) in items) ((TextBox)inputs[key]).Text = Field(prefs, key);
        });
        ActionButton("保存偏好…", "Submit", ct => Change(new(HttpMethod.Put, path,
            items.ToDictionary(item => item.Item1, item => Value(item.Item1)), true),
            "更新所选服务的 SSH 算法偏好。", ct), true);
    }

    private void RuleForm(bool redact, string action)
    {
        string path = redact ? "redact/rules" : "highlight/rules";
        string key = redact ? "pattern" : "keyword";
        string label = redact ? "脱敏表达式" : "高亮关键词";
        bool pick = action is "update" or "remove" || (action == "list" && target.Object != null);
        if (pick) ObjectList("Rule", label, path, key);
        ReadAction(path, "读取规则列表");
        if (action == "list") return;
        if (action == "reset")
        {
            ActionButton("恢复默认…", "Submit", ct => Change(RegisteredPaletteCall.Post(path + "/reset", new { }, true),
                "将替换此服务的当前规则集。", ct), true);
            return;
        }
        if (action == "remove")
        {
            ActionButton("删除所选规则…", "Submit", ct =>
            {
                var original = Field(Selected("Rule"), key);
                object body = redact ? new { pattern = original, force = true } : new { keyword = original, force = true };
                return Change(RegisteredPaletteCall.Post(path + "/delete", body, true), original, ct, reference: "Rule");
            }, true);
            return;
        }
        var identity = Text("Pattern", label, pick ? "" : target.Object ?? "");
        if (redact) Text("Replacement", "替换为", "[REDACTED]");
        else
        {
            Text("Name", "名称");
            Text("Color", "颜色", "#FFAA00");
            Choice("Enabled", "状态", new[] { "启用", "禁用" }, "启用");
            Choice("Regex", "匹配", new[] { "文本", "正则" }, "文本");
            Choice("Sensitive", "大小写", new[] { "忽略", "区分" }, "忽略");
        }
        if (pick)
        {
            void Populate()
            {
                if (!selected.TryGetValue("Rule", out var selection)) return;
                var row = selection.Row;
                identity.Text = Field(row, key);
                if (redact) ((TextBox)inputs["Replacement"]).Text = Field(row, "replacement");
                else
                {
                    ((TextBox)inputs["Name"]).Text = Field(row, "name");
                    ((TextBox)inputs["Color"]).Text = Field(row, "color");
                    ((ComboBox)inputs["Enabled"]).SelectedIndex = Member(row, "enabled").ValueKind == JsonValueKind.True ? 0 : 1;
                    ((ComboBox)inputs["Regex"]).SelectedIndex = Member(row, "is_regex").ValueKind == JsonValueKind.True ? 1 : 0;
                    ((ComboBox)inputs["Sensitive"]).SelectedIndex = Member(row, "is_case_sensitive").ValueKind == JsonValueKind.True ? 1 : 0;
                }
            }
            loading.Add(_ =>
            {
                ((ComboBox)inputs["Rule"]).SelectionChanged += (_, _) => Populate();
                Populate();
                return Task.CompletedTask;
            });
        }
        ActionButton("保存规则…", "Submit", ct =>
        {
            string value = Required("Pattern");
            string? previous = pick ? Field(Selected("Rule"), key) : null;
            object body;
            if (redact) body = pick
                ? new { pattern = previous, new_pattern = value, replacement = Value("Replacement") }
                : new { pattern = value, replacement = Value("Replacement") };
            else
            {
                var rule = new HighlightRule(value, Required("Name"), Required("Color"), Value("Enabled") == "启用",
                    Value("Regex") == "正则", Value("Sensitive") == "区分");
                body = pick ? new { keyword = previous, rule } : rule;
            }
            return Change(RegisteredPaletteCall.Post(pick ? path + "/update" : path, body, true),
                $"{label}：{value}", ct, reference: pick ? "Rule" : null);
        }, true);
    }
}
