using System;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Windows.Storage.Pickers;

namespace Agent2SSHNative;

internal sealed partial class RegisteredTeamWindow
{
    private void ClearPlan()
    {
        plan = null;
        Set(diff, inline != null ? $"导入来源：{inline.Label}\n内容 SHA-256：{inline.Fingerprint}" : "");
    }

    private void SetDraft(string path, RegisteredTeamInput? prefill = null)
    {
        setting = true;
        try { importPath.Text = path; }
        finally { setting = false; }
        inline = prefill;
        ClearPlan();
    }

    private string DraftDescription() => $"{sourceText.Text}\n导入来源：{inline?.Label ?? importPath.Text}";

    private async Task Discard(CancellationToken ct)
    {
        if (!HasDraft || !await Confirm("清空导入草稿？", DraftDescription(), "清空草稿")) return;
        ct.ThrowIfCancellationRequested();
        SetDraft("");
        Set(status, "已清空导入草稿。");
    }

    private async Task Browse(CancellationToken ct)
    {
        var (source, bound) = Selected();
        var picker = new FileOpenPicker(AppWindow.Id);
        picker.FileTypeFilter.Add(".json");
        var file = await picker.PickSingleFileAsync();
        if (file == null) return;
        RequireCurrent(source, bound);
        SetDraft(file.Path);
        await Preview(ct);
    }

    private async Task Preview(CancellationToken ct)
    {
        ClearPlan();
        Set(result, "");
        var (source, bound) = Selected();
        var input = inline ?? await RegisteredTeamInput.ReadFile(importPath.Text.Trim(), ct);
        var fresh = await Bind(source, bound.Connection.Alias, ct, bound.Connection);
        using var deadline = Deadline(ct, 62);
        Set(status, "正在按所选登记服务的当前配置生成差异…");
        var preview = await source.PreviewRegisteredTeam(fresh, input, deadline.Token);
        await input.RequireUnchanged(deadline.Token);
        RequireCurrent(source, fresh);
        var description = preview.Describe();
        plan = preview;
        Set(diff, description);
        Set(status, "已按所选服务预览差异。" + (section == RegisteredTeamSection.ImportPreview ? "此入口用于查看差异。" : "请核对后确认导入。"));
    }

    private async Task Import(CancellationToken ct)
    {
        if (plan is not { } accepted || section == RegisteredTeamSection.ImportPreview) return;
        var (source, bound) = Selected();
        if (!await Confirm("将团队配置导入此登记服务？", $"{Identity(bound)}\n\n{accepted.Describe()}\n\n{ConfigSyncModel.PartialWriteNote}",
            "确认导入")) return;

        ClearPlan();
        RequireCurrent(source, bound);
        await accepted.Input.RequireUnchanged(ct);
        var fresh = await Bind(source, bound.Connection.Alias, ct, bound.Connection);
        using (var deadline = Deadline(ct, 62))
        {
            Set(status, "正在核对确认后的文件和对端配置版本…");
            var latest = await source.PreviewRegisteredTeam(fresh, accepted.Input, deadline.Token);
            if (!accepted.SameRemoteState(latest))
                throw new InvalidOperationException("对端配置版本或差异已变化。请重新预览后再确认导入。");
            await accepted.Input.RequireUnchanged(deadline.Token);
        }

        var attempt = new PendingImport(fresh, accepted);
        ConfigImportResult receipt;
        try
        {
            using var deadline = Deadline(ct, 56);
            receipt = await source.ImportRegisteredTeam(fresh, accepted, deadline.Token, () => RequireBoundTarget(source, fresh));
        }
        catch (ManagementResultUnknownException) when (!closed)
        {
            await HandleUnknown(attempt, ct);
            return;
        }
        if (closed) return;
        SetDraft("");
        Set(status, "已收到所选登记服务的导入回执。");
        string observation = await Observe(attempt, ct);
        if (!closed) Set(result, $"{attempt.Label}\n{ConfigSyncModel.DescribeResult(receipt)}\n{observation}");
    }

    private async Task Export(CancellationToken ct)
    {
        var (source, bound) = Selected();
        var fresh = await Bind(source, bound.Connection.Alias, ct, bound.Connection);
        JsonElement bundle;
        using (var deadline = Deadline(ct, 50))
            bundle = await source.ExportRegisteredTeam(fresh, deadline.Token);
        RequireCurrent(source, fresh);
        var picker = new FileSavePicker(AppWindow.Id) { SuggestedFileName = $"agent2ssh-team-{DateTime.Now:yyyyMMdd-HHmmss}.json" };
        picker.FileTypeChoices.Add("团队配置 JSON", [".json"]);
        var file = await picker.PickSaveFileAsync();
        if (file == null) return;
        RequireCurrent(source, fresh);
        await Bind(source, bound.Connection.Alias, ct, bound.Connection);
        var path = Path.GetFullPath(file.Path);
        var temporary = Path.Combine(Path.GetDirectoryName(path)!, $".agent2ssh-team-{Guid.NewGuid():N}.tmp");
        try
        {
            await File.WriteAllTextAsync(temporary, JsonSerializer.Serialize(bundle, new JsonSerializerOptions { WriteIndented = true }), ct);
            RequireCurrent(source, fresh);
            File.Move(temporary, path, overwrite: true);
        }
        finally { if (File.Exists(temporary)) File.Delete(temporary); }
        Set(status, "已将所选服务的团队配置保存到 Windows。");
        Set(result, $"{path}\n主机 {ConfigSyncModel.HostCount(bundle)} 台 · " +
            $"风险规则 {(RegisteredTeamModel.String(bundle, "risk_rules") == null ? "未包含" : "已导出")} · " +
            $"Playbooks {(RegisteredTeamModel.String(bundle, "playbooks") == null ? "未包含" : "已导出")}");
    }

    private async Task ShowTemplates(CancellationToken ct)
    {
        var (source, bound) = Selected();
        var selected = (templateList.SelectedItem as ConfigTemplateInfo)?.Id;
        var fresh = await Bind(source, bound.Connection.Alias, ct, bound.Connection, template: true);
        using var deadline = Deadline(ct, 18);
        var rows = await source.ReadRegisteredTeamTemplates(fresh, deadline.Token);
        RequireCurrent(source, fresh);
        section = RegisteredTeamSection.Templates;
        SetTemplates(rows, selected);
        Set(status, $"已读取所选服务的 {rows.Length} 个模板。");
    }

    private async Task ApplyTemplate(CancellationToken ct)
    {
        if (templateList.SelectedItem is not ConfigTemplateInfo chosen || HasDraft) return;
        var (source, bound) = Selected();
        if (!await Confirm("在所选登记服务应用配置模板？", $"{Identity(bound)}\n\n{RegisteredTeamModel.DescribeTemplate(chosen)}\n\n" +
            "应用前会创建 pre-template 回滚快照。模板文件将覆盖服务上的对应文件。", "应用模板")) return;

        var fresh = await Bind(source, bound.Connection.Alias, ct, bound.Connection, template: true);
        ConfigSnapshotInfo[] snapshots;
        using (var deadline = Deadline(ct, 30))
        {
            var rows = await source.ReadRegisteredTeamTemplates(fresh, deadline.Token);
            var latest = rows.FirstOrDefault(row => row.Id == chosen.Id);
            if (latest == null || !RegisteredTeamModel.SameTemplate(chosen, latest))
            {
                SetTemplates(rows, null);
                throw new InvalidOperationException("模板列表已变化。请重新选择并确认模板。");
            }
            snapshots = await source.ReadRegisteredTeamSnapshots(fresh, deadline.Token);
        }

        var attempt = new PendingTemplate(fresh, chosen, snapshots);
        ConfigTemplateApplyResponse receipt;
        bool sent = false;
        try
        {
            using var deadline = Deadline(ct, 56);
            receipt = await source.ApplyRegisteredTeamTemplate(fresh, chosen, deadline.Token, () =>
            {
                RequireBoundTarget(source, fresh);
                sent = true;
            });
        }
        catch (Exception error) when (!closed && sent && (error is ManagementResultUnknownException or InvalidDataException))
        {
            await HandleUnknown(attempt, ct);
            return;
        }
        if (closed) return;
        rollbackSnapshot = receipt.RollbackSnapshot;
        Set(status, "已收到所选登记服务的模板应用回执。");
        Set(result, $"已应用 {chosen.Name}（{chosen.Id}） · 写入 {string.Join("、", receipt.AppliedFiles)}\n" +
            $"回滚快照：{receipt.RollbackSnapshot}");
    }

    private async Task LocateRollback(CancellationToken ct)
    {
        if (rollbackSnapshot is not { } snapshot) return;
        var (source, bound) = Selected();
        var fresh = await Bind(source, bound.Connection.Alias, ct, bound.Connection, template: true);
        using var deadline = Deadline(ct, 18);
        var rows = await source.ReadRegisteredTeamSnapshots(fresh, deadline.Token);
        RequireCurrent(source, fresh);
        if (!rows.Any(row => RegisteredSettingsChange.SameSnapshot(row, snapshot)))
            throw new InvalidOperationException($"快照 {snapshot.Id} 已不在所选服务的快照列表中。");
        if (await navigate(bound.Connection, "snapshots", JsonSerializer.Serialize(new { id = snapshot.Id })) is { } error)
            throw new InvalidOperationException(error);
        Set(status, $"已定位 {snapshot.Id}。请在配置快照窗口核对并确认恢复。");
    }

    private async Task HandleUnknown(PendingTeamWrite attempt, CancellationToken ct)
    {
        pending = attempt;
        if (attempt is PendingTemplate) rollbackSnapshot = null;
        reviewed = false;
        Set(status, "提交结果待确认。正在回读原登记服务，写入请求未重发。");
        await ReviewPending(ct);
    }

    private async Task ReviewPending(CancellationToken ct)
    {
        if (pending is not { } attempt) return;
        string observation = await Observe(attempt, ct);
        if (closed) return;
        reviewed = true;
        Set(status, "原提交回执仍待确认。请查看回读结果。");
        Set(result, $"{PendingDescription()}\n{observation}");
    }

    private async Task<string> Observe(PendingTeamWrite attempt, CancellationToken ct)
    {
        try
        {
            var (source, _) = Selected();
            var connection = attempt.Target.Connection;
            var bound = await Bind(source, connection.Alias, ct, connection, attempt is PendingTemplate);
            using var deadline = Deadline(ct, 62);
            if (attempt is PendingImport imported)
                return await source.ObserveRegisteredTeamImport(bound, imported.Plan, deadline.Token);
            var template = (PendingTemplate)attempt;
            var rows = await source.ReadRegisteredTeamSnapshots(bound, deadline.Token);
            RequireCurrent(source, bound);
            var candidates = rows.Where(item => item.Label == "pre-template" && !template.Before.Any(old => old.Id == item.Id)).ToArray();
            return candidates.Length == 0 ? "对端未列出新建的 pre-template 快照。请核对该服务上的模板文件。" :
                $"发现新增 pre-template 快照：\n{string.Join("\n", candidates.Select(item => item.ToString()))}\n" +
                "这些快照供核对。请检查各文件是否完成写入。";
        }
        catch (Exception error) { return $"回读未完成 · {Failure(error)} 请在原登记服务上核对。"; }
    }

    private string PendingDescription() => pending is { } attempt ? $"{Identity(attempt.Target)}\n{attempt.Label}" : "";

    private async Task Acknowledge(CancellationToken ct)
    {
        if (!reviewed || pending is not { } attempt || !await Confirm("结束这次结果核对？", PendingDescription() +
            "\n请先记录对端状态。原回执仍保留为待确认。", "结束核对")) return;
        ct.ThrowIfCancellationRequested();
        pending = null;
        reviewed = false;
        ClearPlan();
        Set(status, attempt is PendingImport ? "已结束结果核对。再次导入需要重新预览并确认。" :
            "已结束结果核对。再次应用模板需要重新确认。");
    }
}
