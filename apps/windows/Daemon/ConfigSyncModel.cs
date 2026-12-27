using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;

namespace Agent2SSHNative;

/// <summary>
/// PW18 / F70 pure rules and wording. Import writes hosts first and then rules and playbooks,
/// so a failed response can still mean "partly applied". These helpers turn the pre-import
/// preview and the post-attempt read-back into explicit statements — they never claim nothing
/// changed just because the request failed.
/// </summary>
internal static class ConfigSyncModel
{
    internal const string PartialWriteNote =
        "导入按「主机 → 风险规则 → Playbooks」顺序写入：若中途失败，前面的更改可能已经保存。结果不明时会回读实际状态，不会自动重试写入。";

    internal static string DescribeChange(string? change) => change switch
    {
        null => "不修改",
        "new" => "新建（当前无此文件）",
        "overwrite" => "覆盖现有文件",
        "" => "不修改",
        _ => change
    };

    internal static string List(string heading, string[]? names)
    {
        var items = names ?? [];
        return items.Length == 0 ? $"{heading}（0）：无" : $"{heading}（{items.Length}）：{string.Join("、", items)}";
    }

    internal static string DescribePreview(ConfigDiffPreview preview) =>
        string.Join(Environment.NewLine,
            List("将新增主机", preview.HostsToAdd),
            List("将更新主机", preview.HostsToUpdate),
            List("将跳过主机（名称相同且无变化）", preview.HostsToSkip),
            $"风险规则变化：{DescribeChange(preview.RiskRulesChange)}",
            $"Playbooks 变化：{DescribeChange(preview.PlaybooksChange)}");

    internal static string DescribeResult(ConfigImportResult result) =>
        $"daemon 响应：新增 {result.HostsAdded} · 更新 {result.HostsUpdated} · 跳过 {result.HostsSkipped}；" +
        $"风险规则 {(result.RiskRulesImported ? "已写入" : "未包含")} · Playbooks {(result.PlaybooksImported ? "已写入" : "未包含")}";

    /// <summary>Validates the minimum shape the daemon's import schema requires.</summary>
    internal static bool ValidBundle(JsonElement bundle, out string? error)
    {
        if (bundle.ValueKind != JsonValueKind.Object)
        {
            error = "配置文件不是 JSON 对象，无法作为团队配置导入";
            return false;
        }
        if (!bundle.TryGetProperty("hosts", out var hosts) || hosts.ValueKind != JsonValueKind.Array)
        {
            error = "配置文件缺少 hosts 数组，不是团队配置导出";
            return false;
        }
        error = null;
        return true;
    }

    /// <summary>
    /// Compares one optional raw-text field ("risk_rules" or "playbooks") between the bundle
    /// and a fresh export read back from the daemon. Null means the bundle does not carry it.
    /// </summary>
    internal static bool? OptionalTextMatches(JsonElement bundle, JsonElement readback, string property)
    {
        if (!TryString(bundle, property, out string? wanted) || wanted == null) return null;
        TryString(readback, property, out string? actual);
        return actual == wanted;
    }

    private static bool TryString(JsonElement element, string property, out string? value)
    {
        value = null;
        if (element.ValueKind != JsonValueKind.Object || !element.TryGetProperty(property, out var node)) return false;
        if (node.ValueKind == JsonValueKind.String)
        {
            value = node.GetString();
            return true;
        }
        return node.ValueKind is JsonValueKind.Null or JsonValueKind.Undefined;
    }

    internal static int HostCount(JsonElement export) =>
        export.ValueKind == JsonValueKind.Object && export.TryGetProperty("hosts", out var hosts) &&
        hosts.ValueKind == JsonValueKind.Array ? hosts.GetArrayLength() : 0;

    /// <summary>
    /// Describes what the daemon actually holds after an import attempt. `after` is a fresh
    /// preview of the same bundle against the read-back state, so a host that is no longer
    /// listed as "to add" or "to update" is genuinely in its imported shape.
    /// </summary>
    internal static string DescribeReadback(ConfigDiffPreview before, ConfigDiffPreview after,
        bool? riskRulesMatch, bool? playbooksMatch, int hostCount)
    {
        var appliedAdded = before.HostsToAdd.Except(after.HostsToAdd).ToArray();
        var appliedUpdated = before.HostsToUpdate.Except(after.HostsToUpdate).ToArray();
        int remaining = after.HostsToAdd.Length + after.HostsToUpdate.Length;
        string rules = riskRulesMatch switch
        {
            true => "已与导入包一致",
            false => "尚未生效或与导入包不同",
            null => "导入包未包含"
        };
        string playbooks = playbooksMatch switch
        {
            true => "已与导入包一致",
            false => "尚未生效或与导入包不同",
            null => "导入包未包含"
        };
        int appliedHosts = appliedAdded.Length + appliedUpdated.Length;
        int expectedHosts = before.HostsToAdd.Length + before.HostsToUpdate.Length;
        bool rulesBad = riskRulesMatch == false;
        bool playbooksBad = playbooksMatch == false;
        string verdict;
        if (remaining == 0 && !rulesBad && !playbooksBad && appliedHosts == expectedHosts)
            verdict = "全部已生效";
        else if (appliedHosts == 0 && riskRulesMatch != true && playbooksMatch != true)
            verdict = "未生效（没有更改写入）";
        else if (remaining > 0 || appliedHosts < expectedHosts)
            verdict = "部分生效仍有未应用项";
        else
            verdict = "主机已生效但规则或 Playbook 与导入包不一致";
        return $"回读实际状态：当前主机 {hostCount} 台；" +
               $"新增已生效 {appliedAdded.Length}/{before.HostsToAdd.Length}，更新已生效 {appliedUpdated.Length}/{before.HostsToUpdate.Length}，" +
               $"仍未应用 {remaining} 台（待新增 {after.HostsToAdd.Length}、待更新 {after.HostsToUpdate.Length}）；" +
               $"风险规则：{rules}；Playbooks：{playbooks}。结论：{verdict}。";
    }

    internal static string DescribeSshDiff(SshSyncDiff diff) =>
        string.Join(Environment.NewLine,
            string.IsNullOrWhiteSpace(diff.Summary) ? "daemon 未给出摘要" : diff.Summary,
            List("仅在 Agent2SSH 中", diff.OnlyInAgent2ssh.Select(item => item.Label).ToArray()),
            List("仅在 ~/.ssh/config 中", diff.OnlyInSshConfig.Select(item => item.Label).ToArray()),
            diff.Conflicts.Length == 0 ? "字段冲突（0）：无" :
                $"字段冲突（{diff.Conflicts.Length}）：{string.Join("；", diff.Conflicts.Select(item => item.Label))}",
            List("一致的主机", diff.Matching));
}
