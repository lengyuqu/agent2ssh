using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW18 / PA11, PA12: local configuration snapshots and built-in policy templates. Snapshots are
/// local (no WebDAV needed); restoring and applying a template first create an automatic
/// pre-restore / pre-template snapshot whose id is kept so the change can be undone explicitly.
/// Deleting a snapshot never touches live configuration and creates no replacement snapshot.
/// </summary>
public sealed partial class MainWindow
{
    private ConfigSnapshotInfo[] configSnapshots = [];
    private ConfigTemplateInfo[] configTemplates = [];
    private bool snapshotBusy, snapshotUiLoading;
    private int snapshotRead;
    private string? snapshotNotice, templateNotice;
    private string? lastRollbackId, lastRollbackReason;

    private bool CanSnapshots => client?.Supports("config.snapshots") == true;
    private bool CanTemplates => client?.Supports("config.templates") == true;

    private void ResetSnapshotState()
    {
        configSnapshots = [];
        configTemplates = [];
        snapshotBusy = false;
        snapshotRead++;
        snapshotNotice = null;
        templateNotice = null;
        lastRollbackId = null;
        lastRollbackReason = null;
        if (closed || ConfigSnapshotList == null) return;
        ConfigSnapshotList.ItemsSource = null;
        ConfigTemplateList.ItemsSource = null;
        PaintSnapshots();
    }

    private void PaintSnapshots()
    {
        if (ConfigSnapshotList == null) return;
        bool connected = client != null;
        bool snapshots = connected && CanSnapshots;
        bool templates = connected && CanTemplates;
        ConfigSnapshotBlock.Visibility = snapshots || templates ? Visibility.Visible : Visibility.Collapsed;
        ConfigSnapshotMissingNote.Visibility = connected && !snapshots && !templates ? Visibility.Visible : Visibility.Collapsed;
        ConfigSnapshotMissingNote.Text = "当前 daemon 未声明 config.snapshots / config.templates 能力，配置快照与策略模板不可用。";

        ConfigSnapshotControls.Visibility = snapshots ? Visibility.Visible : Visibility.Collapsed;
        ConfigTemplateControls.Visibility = templates ? Visibility.Visible : Visibility.Collapsed;
        if (!snapshots) { snapshotNotice ??= "当前 daemon 未声明 config.snapshots 能力。"; }
        if (!templates) { templateNotice ??= "当前 daemon 未声明 config.templates 能力。"; }

        if (ConfigSnapshotList.ItemsSource is not ConfigSnapshotInfo[] currentSnapshot ||
            !currentSnapshot.SequenceEqual(configSnapshots))
        {
            var selectedId = (ConfigSnapshotList.SelectedItem as ConfigSnapshotInfo)?.Id;
            snapshotUiLoading = true;
            try
            {
                ConfigSnapshotList.ItemsSource = configSnapshots;
                if (selectedId != null)
                    ConfigSnapshotList.SelectedItem = configSnapshots.FirstOrDefault(item => item.Id == selectedId);
            }
            finally { snapshotUiLoading = false; }
        }
        if (ConfigTemplateList.ItemsSource is not ConfigTemplateInfo[] currentTemplates ||
            !currentTemplates.SequenceEqual(configTemplates))
        {
            var selectedId = (ConfigTemplateList.SelectedItem as ConfigTemplateInfo)?.Id;
            snapshotUiLoading = true;
            try
            {
                ConfigTemplateList.ItemsSource = configTemplates;
                if (selectedId != null)
                    ConfigTemplateList.SelectedItem = configTemplates.FirstOrDefault(item => item.Id == selectedId);
            }
            finally { snapshotUiLoading = false; }
        }
        var chosenSnapshot = ConfigSnapshotList.SelectedItem as ConfigSnapshotInfo;
        var chosenTemplate = ConfigTemplateList.SelectedItem as ConfigTemplateInfo;
        ConfigSnapshotCreate.IsEnabled = snapshots && !snapshotBusy;
        ConfigSnapshotRefresh.IsEnabled = snapshots && !snapshotBusy;
        ConfigSnapshotRestore.IsEnabled = ConfigSnapshotDelete.IsEnabled = snapshots && !snapshotBusy && chosenSnapshot != null;
        ConfigSnapshotUndo.IsEnabled = snapshots && !snapshotBusy && !string.IsNullOrEmpty(lastRollbackId);
        ConfigSnapshotUndo.Content = string.IsNullOrEmpty(lastRollbackId) ? "撤销上次恢复…" : "撤销上次操作…";
        ConfigTemplateRefresh.IsEnabled = templates && !snapshotBusy;
        ConfigTemplateApply.IsEnabled = templates && !snapshotBusy && chosenTemplate != null;
        ShowText(ConfigSnapshotStatus, snapshotNotice ?? (snapshots
            ? (configSnapshots.Length == 0 ? "还没有配置快照。创建快照会保存当前便携配置，可在之后恢复。" : $"共 {configSnapshots.Length} 个配置快照。恢复前会自动创建回退快照；删除快照不会修改当前配置。")
            : "配置快照不可用。"));
        string undo = string.IsNullOrEmpty(lastRollbackId)
            ? "" : $"\n上次回退快照：{lastRollbackId}（{lastRollbackReason}）。撤销本身会再创建一个回退快照。";
        ShowText(ConfigSnapshotUndoInfo, undo);
        ShowText(ConfigTemplateStatus, templateNotice ?? (templates
            ? (configTemplates.Length == 0 ? "daemon 未返回内置模板。" : "应用模板只覆盖 policy.toml 与 execution_limits.toml，并先创建 pre-template 回退快照；取消不会写入。")
            : "策略模板不可用。"));
    }

    private async Task LoadSnapshots(DaemonClient source)
    {
        if (client != source) return;
        if (!CanSnapshots && !CanTemplates)
        {
            snapshotNotice = "当前 daemon 未声明 config.snapshots / config.templates 能力，配置快照与策略模板不可用。";
            templateNotice = "当前 daemon 未声明 config.templates 能力。";
            PaintSnapshots();
            return;
        }
        int request = ++snapshotRead;
        snapshotBusy = true;
        PaintSnapshots();
        try
        {
            ConfigSnapshotInfo[]? snapshots = null;
            ConfigTemplateInfo[]? templates = null;
            if (CanSnapshots) snapshots = await source.ConfigSnapshots(CancellationToken.None);
            if (closed || client != source || request != snapshotRead) return;
            if (CanTemplates) templates = await source.ConfigTemplates(CancellationToken.None);
            if (closed || client != source || request != snapshotRead) return;
            if (snapshots != null) { configSnapshots = snapshots; }
            if (templates != null) { configTemplates = templates; }
            snapshotNotice = null;
            templateNotice = null;
        }
        catch (Exception error)
        {
            if (!closed && client == source && request == snapshotRead)
            {
                if (error is System.Net.Http.HttpRequestException { StatusCode: System.Net.HttpStatusCode.NotFound })
                {
                    configSnapshots = [];
                    configTemplates = [];
                    snapshotNotice = "当前 daemon 未提供配置快照/模板接口（404）。";
                    templateNotice = "当前 daemon 未提供策略模板接口（404）。";
                }
                else
                {
                    snapshotNotice = $"读取配置快照失败 · {error.Message}";
                    templateNotice = $"读取策略模板失败 · {error.Message}";
                }
            }
        }
        finally
        {
            snapshotBusy = false;
            if (!closed) PaintSnapshots();
        }
    }

    private async void RefreshSnapshotClick(object sender, RoutedEventArgs e)
    {
        if (client is { } source) await LoadSnapshots(source);
    }

    private void ConfigSnapshotSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!snapshotUiLoading) PaintSnapshots();
    }

    private async void CreateConfigSnapshotClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || snapshotBusy || !CanSnapshots) return;
        string label = ConfigSnapshotLabel.Text.Trim();
        snapshotBusy = true;
        snapshotNotice = "正在创建配置快照…";
        PaintSnapshots();
        try
        {
            var created = await source.CreateConfigSnapshot(label.Length == 0 ? null : label, CancellationToken.None);
            if (closed || client != source) return;
            string createdNotice = $"已创建快照 {created.Id}（标签 {(created.Label ?? "manual")}），包含 {created.Files.Length} 个便携配置文件。";
            ConfigSnapshotLabel.Text = "";
            await LoadSnapshots(source);
            if (!closed && client == source) snapshotNotice = createdNotice;
        }
        catch (Exception error)
        {
            if (!closed) snapshotNotice = $"创建快照失败 · {error.Message}";
        }
        finally
        {
            snapshotBusy = false;
            if (!closed) PaintSnapshots();
        }
    }

    private async void RestoreConfigSnapshotClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || snapshotBusy || !CanSnapshots ||
            ConfigSnapshotList.SelectedItem is not ConfigSnapshotInfo chosen) return;
        snapshotBusy = true;
        snapshotNotice = "请确认恢复快照…";
        PaintSnapshots();
        string? rollback = null;
        bool applied = false, attempted = false, stopped = false;
        CancellationToken lifecycle = review?.Token ?? CancellationToken.None;
        try
        {
            applied = await ConfirmManagement($"恢复配置快照 {chosen.Id}？", "恢复快照",
                $"目标快照：{chosen}\n\n恢复会先用当前配置自动创建 pre-restore 回退快照，再用目标快照覆盖当前便携配置，" +
                "并移除目标快照中不存在的便携配置项。\n若写入中途失败，daemon 会用回退快照还原当前配置。取消不会写入任何内容。",
                async () =>
                {
                    attempted = true;
                    try { var result = await source.RestoreConfigSnapshot(chosen.Id, CancellationToken.None); rollback = result.RollbackSnapshotId; }
                    catch (OperationCanceledException)
                    {
                        if (!lifecycle.IsCancellationRequested) stopped = true;
                        throw;
                    }
                }, lifecycle, target: $"配置快照 {chosen.Id}");
            if (applied && rollback != null && !closed && client == source)
            {
                lastRollbackId = rollback;
                lastRollbackReason = $"恢复快照 {chosen.Id}";
                string restoredNotice = $"已恢复快照 {chosen.Id}（{chosen.Files.Length} 个文件）。回退快照 {rollback} 已保存，可点「撤销上次操作…」还原恢复前配置。";
                await AfterConfigDataChanged(source);
                snapshotNotice = restoredNotice;
            }
            else if (!closed)
            {
                if (lifecycle.IsCancellationRequested || client != source)
                    snapshotNotice = "daemon 实例在确认恢复期间已更换：恢复请求可能已发送并生效，结果未知；未向新实例重放，请重新连接后核对当前配置与快照。";
                else if (stopped)
                {
                    snapshotNotice = "已停止等待恢复：请求可能已发送并可能已修改本机配置，结果未知；不会自动重试，正在刷新快照与配置供核对。";
                    _ = DiscoverHosts();
                    await LoadSnapshots(source);
                }
                else if (attempted)
                {
                    snapshotNotice = "恢复未确认：请求可能已发送并生效，请核对主机与快照（不会自动重试）。";
                    await LoadSnapshots(source);
                }
                else snapshotNotice = "已取消恢复，未写入任何内容。";
            }
        }
        finally
        {
            snapshotBusy = false;
            if (!closed) { PaintConfig(); PaintRules(); PaintWebDav(); }
        }
    }

    private async void DeleteConfigSnapshotClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || snapshotBusy || !CanSnapshots ||
            ConfigSnapshotList.SelectedItem is not ConfigSnapshotInfo chosen) return;
        snapshotBusy = true;
        snapshotNotice = "请确认删除快照…";
        PaintSnapshots();
        bool applied = false, attempted = false, stopped = false;
        bool? deleted = null;
        CancellationToken lifecycle = review?.Token ?? CancellationToken.None;
        try
        {
            applied = await ConfirmManagement($"删除配置快照 {chosen.Id}？", "删除快照",
                $"目标快照：{chosen}\n\n只删除这个快照目录，不修改当前配置，也不会生成回退快照（与恢复操作不同）。删除后无法撤销。取消不会删除任何内容。",
                async () =>
                {
                    attempted = true;
                    try { deleted = await source.DeleteConfigSnapshot(chosen.Id, CancellationToken.None); }
                    catch (OperationCanceledException)
                    {
                        if (!lifecycle.IsCancellationRequested) stopped = true;
                        throw;
                    }
                }, lifecycle, target: $"配置快照 {chosen.Id}");
            if (applied && !closed && client == source)
            {
                string deletedNotice = deleted == true
                    ? $"已删除快照 {chosen.Id}。当前配置未改变。"
                    : $"快照 {chosen.Id} 已不存在（daemon 返回 deleted=false），列表已刷新。";
                await LoadSnapshots(source);
                snapshotNotice = deletedNotice;
            }
            else if (!closed)
            {
                if (lifecycle.IsCancellationRequested || client != source)
                    snapshotNotice = "daemon 实例在确认删除期间已更换：删除请求可能已发送并生效，结果未知；未向新实例重放，请重新连接后核对快照列表。";
                else if (stopped)
                {
                    snapshotNotice = "已停止等待删除：请求可能已发送并生效，结果未知；不会自动重试，正在刷新快照列表供核对。";
                    await LoadSnapshots(source);
                }
                else if (attempted)
                {
                    snapshotNotice = "删除未确认：请求可能已发送并生效，请刷新快照列表核对（不会自动重试）。";
                    await LoadSnapshots(source);
                }
                else snapshotNotice = "已取消删除，快照仍保留。";
            }
        }
        finally
        {
            snapshotBusy = false;
            if (!closed) PaintSnapshots();
        }
    }

    private async void UndoLastSnapshotClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || snapshotBusy || !CanSnapshots) return;
        if (string.IsNullOrEmpty(lastRollbackId))
        {
            snapshotNotice = "没有可撤销的上次恢复或模板应用。";
            PaintSnapshots();
            return;
        }
        string target = lastRollbackId;
        string reason = lastRollbackReason ?? "";
        snapshotBusy = true;
        snapshotNotice = "请确认撤销上次操作…";
        PaintSnapshots();
        string? newRollback = null;
        bool applied = false, attempted = false, stopped = false;
        CancellationToken lifecycle = review?.Token ?? CancellationToken.None;
        try
        {
            applied = await ConfirmManagement("撤销上次恢复/模板应用？", "确认撤销",
                $"将恢复回退快照 {target}（用于撤销：{reason}）。\n\n这会覆盖当前便携配置回到操作前的状态；撤销前会再自动创建一个回退快照，取消不会写入任何内容。",
                async () =>
                {
                    attempted = true;
                    try { var result = await source.RestoreConfigSnapshot(target, CancellationToken.None); newRollback = result.RollbackSnapshotId; }
                    catch (OperationCanceledException)
                    {
                        if (!lifecycle.IsCancellationRequested) stopped = true;
                        throw;
                    }
                }, lifecycle, target: $"回退快照 {target}（{reason}）");
            if (applied && newRollback != null && !closed && client == source)
            {
                string undoNotice = $"已撤销并恢复快照 {target}（{reason}）；本次撤销自动创建了新的回退快照 {newRollback}，可再次撤销。";
                lastRollbackId = newRollback;
                lastRollbackReason = $"撤销 {target}";
                await AfterConfigDataChanged(source);
                snapshotNotice = undoNotice;
            }
            else if (!closed)
            {
                if (lifecycle.IsCancellationRequested || client != source)
                    snapshotNotice = "daemon 实例在确认撤销期间已更换：撤销请求可能已发送并生效，结果未知；未向新实例重放，请重新连接后核对当前配置与快照。";
                else if (stopped)
                {
                    snapshotNotice = "已停止等待撤销：请求可能已发送并可能已修改本机配置，结果未知；不会自动重试，正在刷新快照与配置供核对。";
                    _ = DiscoverHosts();
                    await LoadSnapshots(source);
                }
                else if (attempted)
                {
                    snapshotNotice = "撤销未确认：请求可能已发送并生效，请核对当前配置与快照（不会自动重试）。";
                    await LoadSnapshots(source);
                }
                else snapshotNotice = "已取消撤销，未写入任何内容。";
            }
        }
        finally
        {
            snapshotBusy = false;
            if (!closed) { PaintConfig(); PaintRules(); PaintWebDav(); }
        }
    }

    private async void ApplyConfigTemplateClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || snapshotBusy || !CanTemplates ||
            ConfigTemplateList.SelectedItem is not ConfigTemplateInfo chosen) return;
        snapshotBusy = true;
        templateNotice = "请确认应用模板…";
        PaintSnapshots();
        string? rollback = null;
        bool applied = false, attempted = false, stopped = false;
        CancellationToken lifecycle = review?.Token ?? CancellationToken.None;
        try
        {
            applied = await ConfirmManagement($"应用策略模板「{chosen.Name}」？", "覆盖并应用",
                $"模板：{chosen.Id} · {chosen.Name}\n将覆盖的文件（仅这些）：{string.Join("、", chosen.Files)}\n\n" +
                "应用前会先自动创建 pre-template 回退快照。policy.toml 的审批/风险策略由 daemon 在使用时重新读取；" +
                "execution_limits.toml 也由 daemon 在下一次执行限流检查时重新读取（无需重启服务，具体以实际生效为准）。\n" +
                "不会修改主机、凭据、Webhook 或 Playbook。取消不会写入任何内容。",
                async () =>
                {
                    attempted = true;
                    try { var result = await source.ApplyConfigTemplate(chosen.Id, CancellationToken.None); rollback = result.RollbackSnapshotId; }
                    catch (OperationCanceledException)
                    {
                        if (!lifecycle.IsCancellationRequested) stopped = true;
                        throw;
                    }
                }, lifecycle, target: $"策略模板 {chosen.Id}（{string.Join("、", chosen.Files)}）");
            if (applied && rollback != null && !closed && client == source)
            {
                lastRollbackId = rollback;
                lastRollbackReason = $"应用模板 {chosen.Id}";
                string appliedNotice = $"已应用模板 {chosen.Id}，覆盖 {string.Join("、", chosen.Files)}；回退快照 {rollback} 已保存，可点「撤销上次操作…」还原。";
                await AfterConfigDataChanged(source);
                templateNotice = appliedNotice;
            }
            else if (!closed)
            {
                if (lifecycle.IsCancellationRequested || client != source)
                    templateNotice = "daemon 实例在确认应用模板期间已更换：应用请求可能已发送并生效，结果未知；未向新实例重放，请重新连接后核对当前配置与快照。";
                else if (stopped)
                {
                    templateNotice = "已停止等待应用模板：请求可能已发送并覆盖模板文件，结果未知；不会自动重试，正在刷新快照与配置供核对。";
                    _ = DiscoverHosts();
                    await LoadSnapshots(source);
                }
                else if (attempted)
                {
                    templateNotice = "应用模板未确认：请求可能已发送并生效，请核对当前配置与快照（不会自动重试）。";
                    await LoadSnapshots(source);
                }
                else templateNotice = "已取消应用模板，未写入任何内容。";
            }
        }
        finally
        {
            snapshotBusy = false;
            if (!closed) { PaintConfig(); PaintRules(); PaintWebDav(); }
        }
    }

    /// <summary>After a snapshot restore / template apply / WebDAV restore, re-read the pages
    /// that the portable configuration can change. Nothing here assumes prior in-memory state.</summary>
    private async Task AfterConfigDataChanged(DaemonClient source)
    {
        if (closed || client != source) return;
        algoState = null;
        redactRules = [];
        webhookConfig = null;
        webhookSecretKept = null;
        highlightRules = [];
        algoNotice = redactNotice = webhookNotice = highlightNotice = null;
        configBundle = null;
        configPreview = null;
        configPreviewPath = null;
        configPreviewHash = null;
        configNotice = "配置已由快照/模板/WebDAV 操作更改，已清除旧导入预览；请重新读取各页数据核对。";
        configReadback = null;
        _ = DiscoverHosts();
        await LoadSnapshots(source);
        // Reset all per-feature caches; the current category is reloaded with fresh daemon data.
        switch (settingsCategory)
        {
            case "algo": await LoadAlgo(source); break;
            case "redact": await LoadRedact(source); break;
            case "webhook": await LoadWebhook(source); break;
            case "highlight": await LoadHighlight(source); break;
            case "webdav": await LoadWebDav(source); break;
            default: break;
        }
        PaintConfig();
        PaintRules();
        PaintWebDav();
    }
}
