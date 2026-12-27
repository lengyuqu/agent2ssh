using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal enum RegisteredTeamSection { Team, ImportPreview, Export, Templates }

internal sealed record RegisteredTeamPrefill(RegisteredTeamSection Section, string? Path = null,
    JsonElement? Config = null, string? Template = null)
{
    internal static RegisteredTeamPrefill Parse(string tool, string raw)
    {
        var args = RegisteredManagementModel.Arguments(raw.Trim());
        return tool switch
        {
            "team" or "ssh_config_import" or "ssh_config_import_preview" => Import(),
            "ssh_config_export" => new(RegisteredTeamSection.Export),
            "templates" => new(RegisteredTeamSection.Templates, Template: Read("id") ?? Read("template_id")),
            _ => throw new ArgumentException("此窗口不提供该登记服务操作。")
        };

        string? Read(string name) => RegisteredManagementModel.StringArgument(args, name);

        RegisteredTeamPrefill Import()
        {
            var path = Read("path");
            JsonElement? config = null;
            if (args.ValueKind == JsonValueKind.Object && args.TryGetProperty("config", out var value))
            {
                RegisteredTeamModel.CheckBundle(value);
                config = value;
            }
            if (path != null && config != null) throw new ArgumentException("请选择一个导入来源：本机文件或预填配置。");
            var section = tool == "ssh_config_import_preview" ? RegisteredTeamSection.ImportPreview : RegisteredTeamSection.Team;
            return new(section, path, config);
        }
    }
}

internal sealed record RegisteredTeamInput(string? Path, JsonElement Bundle, string Fingerprint)
{
    internal string Label => Path ?? "命令面板预填的团队配置";

    internal static async Task<RegisteredTeamInput> ReadFile(string path, CancellationToken ct)
    {
        string fullPath = System.IO.Path.GetFullPath(path);
        byte[] bytes = await File.ReadAllBytesAsync(fullPath, ct).ConfigureAwait(false);
        using var stream = new MemoryStream(bytes);
        using var reader = new StreamReader(stream, new UTF8Encoding(false, true), detectEncodingFromByteOrderMarks: true);
        using var document = JsonDocument.Parse(await reader.ReadToEndAsync(ct).ConfigureAwait(false));
        RegisteredTeamModel.CheckBundle(document.RootElement);
        return new(fullPath, document.RootElement.Clone(), Digest(bytes));
    }

    internal static RegisteredTeamInput FromConfig(JsonElement bundle) =>
        new(null, bundle, Digest(Encoding.UTF8.GetBytes(bundle.GetRawText())));

    internal async Task RequireUnchanged(CancellationToken ct)
    {
        if (Path != null && Digest(await File.ReadAllBytesAsync(Path, ct).ConfigureAwait(false)) != Fingerprint)
            throw new InvalidOperationException("本机文件已变化。请重新预览后再确认导入。");
    }

    private static string Digest(byte[] data) => Convert.ToHexString(SHA256.HashData(data));
}

internal sealed record RegisteredTeamPreview(RegisteredTeamInput Input, JsonElement Baseline, ConfigDiffPreview Delta)
{
    internal bool SameRemoteState(RegisteredTeamPreview current) => JsonElement.DeepEquals(Baseline, current.Baseline) &&
        Delta.HostsToAdd.SequenceEqual(current.Delta.HostsToAdd, StringComparer.Ordinal) &&
        Delta.HostsToUpdate.SequenceEqual(current.Delta.HostsToUpdate, StringComparer.Ordinal) &&
        Delta.HostsToSkip.SequenceEqual(current.Delta.HostsToSkip, StringComparer.Ordinal) &&
        Delta.RiskRulesChange == current.Delta.RiskRulesChange && Delta.PlaybooksChange == current.Delta.PlaybooksChange;

    internal string Describe() => $"本机来源：{Input.Label}\n内容 SHA-256：{Input.Fingerprint}\n\n" +
        ConfigSyncModel.DescribePreview(Delta) + "\n\n" + string.Join("\n", RegisteredTeamModel.Details(Input.Bundle, Baseline, Delta));
}

internal static class RegisteredTeamModel
{
    internal const string Capability = "remote.workflow.extended_settings";
    internal const string MenuId = "MenuRegisteredTeam";

    internal static void RequireAccess(RegisteredManagementBinding target, bool templates = false)
    {
        if (!target.Both(Capability) || !target.Both(RegisteredManagementBinding.SettingsCapability) ||
            templates && (!target.PeerSupports("config.templates") || !target.PeerSupports("config.snapshots")))
            throw new MonitorReadException(MonitorIssue.Unsupported);
        if (!target.Settings) throw new MonitorReadException(MonitorIssue.Refused);
        if (!target.Trusted) throw new InvalidOperationException("团队配置和模板需要登记 HTTPS 或回环地址。");
    }

    internal static void CheckBundle(JsonElement bundle, bool exporting = false)
    {
        if (!ConfigSyncModel.ValidBundle(bundle, out var error)) throw new InvalidDataException(error);
        var rows = bundle.GetProperty("hosts");
        var names = new HashSet<string>(StringComparer.Ordinal);
        if (RepeatedFields(bundle) || rows.EnumerateArray().Any(row => row.ValueKind != JsonValueKind.Object || RepeatedFields(row) ||
            string.IsNullOrWhiteSpace(String(row, "name")) || string.IsNullOrWhiteSpace(String(row, "host")) ||
            !names.Add(String(row, "name")!)))
            throw new InvalidDataException("团队配置包含名称重复或缺少名称、地址的主机。");
        foreach (var key in new[] { "risk_rules", "playbooks" })
            if (bundle.TryGetProperty(key, out var value) && value.ValueKind is not (JsonValueKind.String or JsonValueKind.Null))
                throw new InvalidDataException($"团队配置的 {key} 必须为文本或空值。");
        if (exporting && (bundle.EnumerateObject().Any(item => item.Name is "known_hosts" or "knownHosts" or "private_keys" or
                "privateKeys" or "keys" or "recordings") || rows.EnumerateArray().Any(row => row.EnumerateObject()
                .Any(item => item.Name is ("password" or "passphrase" or "key_path" or "keyPath") &&
                    item.Value.ValueKind != JsonValueKind.Null)) || bundle.GetRawText().Contains("PRIVATE KEY-----", StringComparison.Ordinal)))
            throw new InvalidDataException("登记服务的导出包含凭据或私钥材料，无法保存为团队文件。");
    }

    internal static void CheckDelta(ConfigDiffPreview delta, JsonElement bundle)
    {
        if (delta.HostsToAdd == null || delta.HostsToUpdate == null || delta.HostsToSkip == null ||
            string.IsNullOrWhiteSpace(delta.Summary)) throw new InvalidDataException("登记服务返回的导入差异不完整。");
        var names = Rows(bundle).Keys.ToHashSet(StringComparer.Ordinal);
        if (!delta.HostsToAdd.Concat(delta.HostsToUpdate).Concat(delta.HostsToSkip).All(names.Remove) || names.Count != 0 ||
            !ValidFileChange(delta.RiskRulesChange, "risk_rules") || !ValidFileChange(delta.PlaybooksChange, "playbooks"))
            throw new InvalidDataException("登记服务的差异与所选团队配置不符。");

        bool ValidFileChange(string? change, string file) => String(bundle, file) == null
            ? change == null : change is "new" or "overwrite";
    }

    internal static bool MatchesReceipt(RegisteredTeamPreview plan, ConfigImportResult reply) =>
        reply.HostsAdded == plan.Delta.HostsToAdd.Length && reply.HostsUpdated == plan.Delta.HostsToUpdate.Length &&
        reply.HostsSkipped == plan.Delta.HostsToSkip.Length && reply.RiskRulesImported == (plan.Delta.RiskRulesChange != null) &&
        reply.PlaybooksImported == (plan.Delta.PlaybooksChange != null);

    internal static string ObserveImport(RegisteredTeamPreview plan, RegisteredTeamPreview actual)
    {
        var current = actual.Delta.HostsToSkip.ToHashSet(StringComparer.Ordinal);
        var intended = plan.Delta.HostsToAdd.Concat(plan.Delta.HostsToUpdate).ToArray();
        var present = intended.Where(current.Contains).ToArray();
        var remaining = intended.Where(name => !current.Contains(name)).ToArray();
        var bundle = plan.Input.Bundle;
        return $"回读对端配置 · 主机 {ConfigSyncModel.HostCount(actual.Baseline)} 台\n" +
            $"{ConfigSyncModel.List("当前已符合导入配置的主机", present)}\n" +
            $"{ConfigSyncModel.List("仍与导入配置有差异的主机", remaining)}\n" +
            $"risk_rules.toml：{FileState("risk_rules")} · playbooks.toml：{FileState("playbooks")}";

        string FileState(string field) => ConfigSyncModel.OptionalTextMatches(bundle, actual.Baseline, field) switch
        {
            true => "当前内容一致", false => "当前内容有差异", null => "导入包未包含"
        };
    }

    internal static bool SameTemplate(ConfigTemplateInfo first, ConfigTemplateInfo second) => first.Id == second.Id &&
        first.Name == second.Name && first.Description == second.Description && first.Files.SequenceEqual(second.Files, StringComparer.Ordinal);

    internal static void CheckTemplateReceipt(ConfigTemplateInfo template, ConfigTemplateApplyResponse reply)
    {
        RegisteredSettingsChange.CheckSnapshot(reply.RollbackSnapshot);
        if (reply.TemplateId != template.Id || reply.AppliedFiles == null ||
            !reply.AppliedFiles.SequenceEqual(template.Files, StringComparer.Ordinal) ||
            reply.RollbackSnapshotId != reply.RollbackSnapshot.Id || reply.RollbackSnapshot.Label != "pre-template")
            throw new InvalidDataException("模板应用回执与所选模板或回滚快照不符。");
    }

    internal static string DescribeTemplate(ConfigTemplateInfo template) =>
        $"{template.Name}（{template.Id}）\n{template.Description}\n将写入：{string.Join("、", template.Files)}";

    internal static string? String(JsonElement obj, string name) => obj.TryGetProperty(name, out var value) &&
        value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    private static bool RepeatedFields(JsonElement obj) =>
        obj.EnumerateObject().GroupBy(property => property.Name, StringComparer.Ordinal).Any(group => group.Count() > 1);

    private static Dictionary<string, JsonElement> Rows(JsonElement bundle) =>
        bundle.GetProperty("hosts").EnumerateArray().ToDictionary(item => String(item, "name")!, StringComparer.Ordinal);

    internal static IEnumerable<string> Details(JsonElement bundle, JsonElement baseline, ConfigDiffPreview delta)
    {
        var incoming = Rows(bundle);
        var existing = Rows(baseline);
        foreach (var name in delta.HostsToAdd)
            yield return $"新增 {name} · {Address(incoming[name])}";
        foreach (var name in delta.HostsToUpdate)
        {
            var after = incoming[name];
            if (!existing.TryGetValue(name, out var before))
                throw new InvalidDataException("登记服务的预览和导出未报告相同的主机。");
            var changes = new List<string>();
            if (Address(before) != Address(after)) changes.Add($"地址：{Address(before)} → {Address(after)}");
            foreach (var (field, label) in new[] { ("group", "分组"), ("tags", "标签"), ("env", "环境"), ("role", "角色"),
                ("owner", "负责人"), ("jump_host", "跳板"), ("proxy_id", "代理"), ("risk_override", "风险级别") })
            {
                var old = Field(before, field);
                var next = Field(after, field);
                if (old != next) changes.Add($"{label}：{old} → {next}");
            }
            if (String(after, "init_command") is { } command && String(before, "init_command") != command)
                changes.Add("连接后命令将更新");
            foreach (var (field, label) in new[] { ("key_path", "密钥路径"), ("password", "密码"), ("passphrase", "密钥口令") })
                if (String(after, field) != null) changes.Add($"导入包提供{label}");
            if (AiAllowed(before) != AiAllowed(after)) changes.Add(AiAllowed(after) ? "改为允许 AI 操作" : "改为仅人工操作");
            yield return $"更新 {name} · {(changes.Count == 0 ? "主机配置" : string.Join("；", changes))}";
        }
        foreach (var (field, file) in new[] { ("risk_rules", "risk_rules.toml"), ("playbooks", "playbooks.toml") })
        {
            if (String(bundle, field) is not { } input) continue;
            var current = String(baseline, field);
            yield return $"{file} · {(input == current ? "内容相同" : $"{LineCount(current)} → {LineCount(input)} 行")}";
        }
    }

    private static int LineCount(string? text) => string.IsNullOrEmpty(text) ? 0 :
        text.Count(character => character == '\n') + (text.EndsWith('\n') ? 0 : 1);

    private static bool AiAllowed(JsonElement host) => !host.TryGetProperty("ai_allowed", out var value) || value.ValueKind != JsonValueKind.False;

    private static string Address(JsonElement host) =>
        $"{(String(host, "user") is { } user ? user + "@" : "")}{String(host, "host")}:{Field(host, "port")}";

    private static string Field(JsonElement row, string key)
    {
        if (!row.TryGetProperty(key, out var value) || value.ValueKind == JsonValueKind.Null)
            return key switch { "port" => "22", "group" => "default", _ => "无" };
        return value.ValueKind switch
        {
            JsonValueKind.String => value.GetString()!,
            JsonValueKind.Array => string.Join("、", value.EnumerateArray().Select(item => item.GetString())),
            JsonValueKind.Number => value.GetRawText(),
            _ => "无"
        };
    }
}
