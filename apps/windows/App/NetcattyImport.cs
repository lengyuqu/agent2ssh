using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

/// <summary>
/// PW05 / F15 / BUG-09 / F12 Netcatty import. The daemon does the decoding, mapping and conflict
/// resolution; this window never parses a backup. A preview always comes first, binds the backup
/// bytes + options, and the confirm step re-reads the file before any write. With
/// `netcatty.incremental`, the operator can migrate incrementally, select records, and resolve
/// conflicts; `expectedPlan` binds the write to the preview the daemon actually produced.
/// </summary>
public sealed partial class MainWindow
{
    private TextBlock ImportNotice => settingsOpen && settingsWindow.IsActive ? SettingsStatus : HostManagementNotice;
    private bool netcattyBusy;

    internal void ImportNetcatty(object sender, RoutedEventArgs e) => _ = NetcattyDialog();

    private async Task NetcattyDialog()
    {
        if (client is not { } source || netcattyBusy || closeDialog) return;
        if (!source.Supports("netcatty.import"))
        {
            ImportNotice.Text = "当前 daemon 未声明 Netcatty 导入能力";
            return;
        }
        bool incrementalSupported = source.Supports("netcatty.incremental");
        var (pathView, pathInput) = PathField("NetcattyPath", "Netcatty 备份文件");
        var preview = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, Foreground = Brush(190, 202, 219, 255) };
        AutomationProperties.SetAutomationId(preview, "NetcattyPreview");
        preview.RegisterPropertyChangedCallback(TextBlock.TextProperty, (sender, _) =>
            AutomationProperties.SetHelpText((TextBlock)sender!, ((TextBlock)sender!).Text));
        var service = Field("NetcattyService", "凭据服务名（可选）");
        var skip = new CheckBox { Content = "不导入密码与被备份引用的密钥", IsChecked = false };
        AutomationProperties.SetAutomationId(skip, "NetcattySkipCredentials");
        var incremental = new CheckBox
        {
            Content = "增量迁移（按源记录核对并处理冲突）",
            IsChecked = incrementalSupported,
            Visibility = incrementalSupported ? Visibility.Visible : Visibility.Collapsed
        };
        AutomationProperties.SetAutomationId(incremental, "NetcattyIncremental");
        var selective = new CheckBox
        {
            Content = "仅迁移所选主机及必要依赖",
            IsChecked = false,
            Visibility = incrementalSupported ? Visibility.Visible : Visibility.Collapsed,
            IsEnabled = false
        };
        AutomationProperties.SetAutomationId(selective, "NetcattySelective");
        incremental.Click += (_, _) =>
        {
            selective.IsEnabled = incremental.IsChecked == true;
            if (incremental.IsChecked != true) selective.IsChecked = false;
        };
        var locked = new TextBlock { Foreground = Hint(), TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetAutomationId(locked, "NetcattyLocked");
        netcattyBusy = true;
        var credentials = await OpenVaultStatus(source, CancellationToken.None);
        locked.Text = credentials switch
        {
            { Ready: true, Automatic: true } => "确认导入时自动加密保存密码，无需设置主密码。",
            { Ready: true } => "导入的密码会在本机加密保存。",
            { Automatic: false } => "当前服务未启用自动存储。请在「凭据」核对状态。",
            { KeyMissing: true } => "暂时无法读取原凭据库的密钥。导入时将重新检查，原库会保留。",
            { Initialized: true } => "已有凭据库暂不可用，导入时将重新检查。",
            _ => ""
        };
        NetcattyReport? previewReport = null;
        NetcattyOptions? previewOptions = null;
        NetcattyPreviewBinding? previewBinding = null;
        try
        {
            bool previewed = await EditDialog("导入 Netcatty 备份", "预览", Form(new TextBlock
            {
                Text = "先由 daemon 预览，确认后才写入。预览不修改任何主机、密钥、分组或片段。",
                TextWrapping = TextWrapping.Wrap, Foreground = Hint()
            }, pathView, service, skip, incremental, selective, locked, preview), async () =>
            {
                string file = Required(pathInput);
                if (!Path.IsPathFullyQualified(file))
                    throw new ArgumentException("备份路径须为绝对路径");
                var options = new NetcattyOptions(file, Optional(service), skip.IsChecked == true,
                    incrementalSupported ? incremental.IsChecked == true : null);
                try
                {
                    var content = await NetcattyModel.ReadDigest(file, CancellationToken.None);
                    var report = await source.ImportNetcatty(new NetcattyRequest(file, DryRun: true,
                        options.Service, options.SkipCredentials ? true : null, options.Incremental),
                        CancellationToken.None);
                    if (closed || client != source) throw new DaemonInstanceChangedException();
                    if (options.Incremental == true && report.PlanToken == null)
                        throw new InvalidDataException("daemon 未返回增量计划令牌，无法绑定确认；未写入。");
                    previewReport = report;
                    previewOptions = options;
                    previewBinding = new NetcattyPreviewBinding(options, content.Digest, content.Bytes, source);
                    preview.Text = Describe(report);
                }
                catch (Exception error) when (NetcattyModel.CredentialProblem(error) is { } problem)
                {
                    throw new IOException(problem, error);
                }
            }, CancellationToken.None);
            if (!previewed || closed || previewReport is not { } plan || previewOptions is not { } options ||
                previewBinding is not { } binding) return;

            // The second dialog shows the daemon's report and lets the operator choose rows and
            // conflict policy. Nothing is written until its primary action is confirmed.
            bool selectiveMode = incrementalSupported && selective.IsChecked == true;
            bool incrementalMode = options.Incremental == true;
            var selectedRows = new HashSet<int>(NetcattyModel.DefaultSelection(plan));
            var conflicts = new Dictionary<int, string>();
            var rowsPanel = new StackPanel { Spacing = 8 };
            var selectionSummary = new TextBlock { FontSize = 12, Foreground = Hint(), TextWrapping = TextWrapping.Wrap };
            AutomationProperties.SetAutomationId(selectionSummary, "NetcattySelectionSummary");
            void UpdateSummary()
            {
                string conflictsText = conflicts.Count == 0 ? "" :
                    $" · 冲突处理 {conflicts.Count} 条（覆盖 {conflicts.Values.Count(v => v == "overwrite")}，副本 {conflicts.Values.Count(v => v == "copy")}）";
                selectionSummary.Text = (selectiveMode ? $"已选 {selectedRows.Count} 条记录" : $"全部可迁移记录 {plan.HostsDispositions?.Length ?? 0} 条") + conflictsText;
                AutomationProperties.SetHelpText(selectionSummary, selectionSummary.Text);
            }
            foreach (var row in plan.HostsDispositions ?? [])
            {
                var rowPanel = new StackPanel { Spacing = 3 };
                var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
                if (incrementalMode && selectiveMode && row.Selectable)
                {
                    var check = new CheckBox { IsChecked = selectedRows.Contains(row.Id), Tag = row.Id, MinWidth = 0, Padding = new Thickness(0) };
                    AutomationProperties.SetAutomationId(check, $"NetcattyRow-{row.Id}");
                    check.Click += (_, _) =>
                    {
                        if (check.IsChecked == true) selectedRows.Add(row.Id); else selectedRows.Remove(row.Id);
                        UpdateSummary();
                    };
                    header.Children.Add(check);
                }
                header.Children.Add(new TextBlock
                {
                    Text = $"{row.SourceLabel} → {row.Alias}",
                    FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Foreground = Brush(230, 237, 245, 255)
                });
                header.Children.Add(new TextBlock
                {
                    Text = row.Disposition, FontSize = 11,
                    Foreground = row.Disposition == "conflict" ? Brush(240, 182, 127, 255) : Brush(164, 180, 205, 255),
                    VerticalAlignment = VerticalAlignment.Center
                });
                rowPanel.Children.Add(header);
                string detail = row.TargetSummary;
                if (!string.IsNullOrEmpty(row.Reason)) detail += (detail.Length > 0 ? " · " : "") + row.Reason;
                if (row.Changes is { Length: > 0 } changes) detail += " · 变化：" + string.Join(", ", changes);
                if (row.ConflictAlias is { Length: > 0 } conflictAlias) detail += $" · 与现有别名 {conflictAlias} 冲突";
                if (detail.Length > 0)
                    rowPanel.Children.Add(new TextBlock { Text = detail, FontSize = 11, Foreground = Hint(), TextWrapping = TextWrapping.Wrap });
                if (incrementalMode && row.Disposition == "conflict" && row.Selectable)
                {
                    var choice = new ComboBox { MinWidth = 200 };
                    choice.Items.Add("跳过冲突");
                    choice.Items.Add("覆盖现有主机");
                    choice.Items.Add("保留副本");
                    choice.SelectedIndex = 0;
                    AutomationProperties.SetAutomationId(choice, $"NetcattyConflict-{row.Id}");
                    AutomationProperties.SetName(choice, $"冲突处理 {row.Alias}");
                    choice.SelectionChanged += (_, _) =>
                    {
                        string? mode = choice.SelectedIndex switch { 1 => "overwrite", 2 => "copy", _ => null };
                        if (mode == null) conflicts.Remove(row.Id); else conflicts[row.Id] = mode;
                        UpdateSummary();
                    };
                    rowPanel.Children.Add(choice);
                }
                rowsPanel.Children.Add(new Border
                {
                    Background = Brush(29, 35, 48, 255), CornerRadius = new CornerRadius(6),
                    Padding = new Thickness(10, 7, 10, 7), Child = rowPanel
                });
            }
            UpdateSummary();
            string detailText = string.Join("\n", NetcattyModel.DetailLines(plan));
            var reportText = new TextBlock
            {
                Text = (plan.DryRun ? "预览（未写入任何内容）" : "导入结果") + "\n" + detailText +
                    (incrementalMode ? "\n\n增量模式：确认时按所选记录与冲突处理写入；源文件或目标配置在预览后变化会被拒绝。" : ""),
                TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, Foreground = Brush(214, 224, 238, 255)
            };
            AutomationProperties.SetAutomationId(reportText, "NetcattyConfirmDetail");
            var confirmContent = new StackPanel { Spacing = 8 };
            confirmContent.Children.Add(new TextBlock
            {
                Text = $"路径：{options.Path}\n增量：{(incrementalMode ? "是" : "否")} · 仅所选：{(selectiveMode ? "是" : "否")} · 跳过凭据：{(options.SkipCredentials ? "是" : "否")}",
                FontSize = 11, Foreground = Hint(), TextWrapping = TextWrapping.Wrap
            });
            confirmContent.Children.Add(reportText);
            confirmContent.Children.Add(selectionSummary);
            confirmContent.Children.Add(new ScrollViewer { Content = rowsPanel, MaxHeight = 230, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
            NetcattyReport? finalReport = null;
            try
            {
                await EditDialog("确认 Netcatty 导入", "确认导入", confirmContent, async () =>
                {
                    if (closed || client != source) throw new DaemonInstanceChangedException();
                    if (selectiveMode && selectedRows.Count == 0)
                        throw new ArgumentException("请至少选择一条可迁移的主机记录，或取消并重新预览。");
                    var content = await NetcattyModel.ReadDigest(options.Path, CancellationToken.None);
                    if (!binding.Matches(options, content.Digest, content.Bytes, source))
                        throw new InvalidOperationException("备份内容或选项在预览后发生变化，请重新预览后再确认；未执行导入。");
                    int[]? selectedIndices = selectiveMode ? selectedRows.OrderBy(index => index).ToArray() : null;
                    var considered = conflicts.Keys.Where(index => !selectiveMode || selectedRows.Contains(index)).ToArray();
                    int[]? overwrite = considered.Where(index => conflicts[index] == "overwrite").OrderBy(index => index).ToArray();
                    int[]? copy = considered.Where(index => conflicts[index] == "copy").OrderBy(index => index).ToArray();
                    if (overwrite.Length == 0) overwrite = null;
                    if (copy.Length == 0) copy = null;
                    try
                    {
                        if (incrementalMode && (selectedIndices != null || overwrite != null || copy != null))
                        {
                            // Re-plan with the chosen selection and require the same plan token:
                            // source/target changes invalidate the preview and stop the write.
                            var selectionPreview = await source.ImportNetcatty(new NetcattyRequest(options.Path,
                                DryRun: true, options.Service, options.SkipCredentials ? true : null, true,
                                SelectedIndices: selectedIndices, OverwriteConflicts: overwrite, CopyConflicts: copy),
                                CancellationToken.None);
                            if (selectionPreview.PlanToken is { } refreshed && plan.PlanToken is { } original && refreshed != original)
                                throw new InvalidOperationException("备份或目标配置在预览后发生变化（计划已改变），请重新预览后再确认；未执行导入。");
                        }
                        var result = await source.ImportNetcatty(new NetcattyRequest(options.Path, DryRun: false,
                            options.Service, options.SkipCredentials ? true : null, options.Incremental,
                            ExpectedPlan: options.Incremental != null ? plan.PlanToken : null,
                            SelectedIndices: selectedIndices, OverwriteConflicts: overwrite, CopyConflicts: copy),
                            CancellationToken.None);
                        finalReport = result;
                        ImportNotice.Text = result.Headline;
                    }
                    catch (Exception error) when (NetcattyModel.CredentialProblem(error) is { } problem)
                    {
                        throw new IOException(problem, error);
                    }
                    catch (Exception error) when (NetcattyModel.IsPlanChanged(error))
                    {
                        throw new IOException("备份或目标配置在预览后发生变化（409 import_plan_changed），未执行导入。请重新预览后再确认。", error);
                    }
                }, CancellationToken.None);
            }
            finally
            {
                await RefreshNetcattyState(source);
            }
            if (finalReport is { } report && !closed)
                await ConfirmManagement("Netcatty 导入结果", "完成", Describe(report), () => Task.CompletedTask, CancellationToken.None);
        }
        catch (Exception error) { ImportNotice.Text = error.Message; }
        finally
        {
            netcattyBusy = false;
            if (!closed) UpdateManagementActions();
        }
    }

    private async Task RefreshNetcattyState(DaemonClient source)
    {
        if (closed || client != source) return;
        try
        {
            var snapshot = await source.Inventory(CancellationToken.None);
            if (closed || client != source) return;
            inventory = snapshot;
            UpdateService();
            RebuildList();
            await LoadManagement(source, directoryOnly: ActiveManagementPane == null);
        }
        catch (Exception) { }
    }

    /// <summary>The report as the dialog shows it: what happened, what was skipped, and why.</summary>
    private static string Describe(NetcattyReport report)
    {
        var lines = NetcattyModel.DetailLines(report);
        if (lines.Count == 0) lines.Add("备份中没有可导入的内容。");
        if (report.HostsDispositions is { Length: > 0 } rows)
        {
            lines.Add("");
            lines.Add("逐条记录去向：");
            lines.AddRange(rows.Select(row =>
                $"· #{row.RecordIndex} {row.SourceLabel} → {row.Alias} · {row.Disposition}" +
                (row.Target is { } target ? $" · {target.Alias} {(target.Username is { Length: > 0 } user ? user + "@" : "")}{target.Hostname}:{target.Port} · {target.Group}" : "") +
                (string.IsNullOrEmpty(row.Reason) ? "" : $" · {row.Reason}") +
                (row.Changes is { Length: > 0 } changes ? $" · 变化：{string.Join(", ", changes)}" : "")));
        }
        return string.Join("\n", lines);
    }

    private static SolidColorBrush Brush(byte r, byte g, byte b, byte a) => new(Windows.UI.Color.FromArgb(a, r, g, b));
}
