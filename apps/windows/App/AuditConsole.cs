using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private AuditEntry[] visibleAudit = [];
    private bool auditFiltersReady;
    private readonly HashSet<AuditEntry> selectedAudit = new();
    private readonly HashSet<string> auditColumns = ["时间", "主机", "来源", "风险", "命令", "授权", "结果", "退出码"];

    private void PopulateAuditFilters()
    {
        if (auditFiltersReady) return;
        AuditSource.ItemsSource = new[] { "全部来源", "cli", "mcp", "daemon", "native", "desktop", "tui" };
        AuditDecision.ItemsSource = new[]
        {
            "全部决定", "approved", "approved_rewritten", "rejected", "timed_out", "auto_allowed", "blocked"
        };
        AuditWindow.ItemsSource = new[] { "全部时间", "24 小时", "7 天", "30 天" };
        AuditResult.ItemsSource = new[] { "全部结果", "执行成功", "执行失败", "已送入 PTY", "未执行 / 拦截" };
        AuditFormatPicker.ItemsSource = new[] { "JSONL", "CSV" };
        AuditSource.SelectedIndex = AuditDecision.SelectedIndex = AuditWindow.SelectedIndex =
            AuditResult.SelectedIndex = AuditFormatPicker.SelectedIndex = 0;
        if (AuditColumnsButton.Flyout is MenuFlyout columns)
        {
            foreach (string field in new[] { "时间", "主机", "来源", "风险", "命令", "授权", "结果", "退出码", "耗时", "变更编号", "原因", "记录 ID" })
            {
                var item = new ToggleMenuFlyoutItem { Text = field, IsChecked = auditColumns.Contains(field) };
                item.Click += (_, _) =>
                {
                    if (item.IsChecked) auditColumns.Add(field);
                    else auditColumns.Remove(field);
                    RenderAuditRows();
                };
                columns.Items.Add(item);
            }
        }
        auditFiltersReady = true;
    }

    private AuditResultFilter SelectedAuditResult => (AuditResultFilter)Math.Max(AuditResult.SelectedIndex, 0);

    private AuditQuery? GetAuditQuery()
    {
        if (!AuditExportData.TryDate(AuditSince.Text, false, out var since) ||
            !AuditExportData.TryDate(AuditUntil.Text, true, out var until))
        {
            AuditStatus.Text = "日期格式为 YYYY-MM-DD，可附当地时间 HH:mm 或输入含时区的 ISO 8601 时间。";
            return null;
        }
        var now = DateTimeOffset.UtcNow;
        if (since == null && until == null)
        {
            since = AuditWindow.SelectedIndex switch
            {
                1 => now.AddDays(-1), 2 => now.AddDays(-7), 3 => now.AddDays(-30), _ => null
            };
            if (since != null) until = now;
        }
        if (since > until)
        {
            AuditStatus.Text = "开始时间晚于结束时间。";
            return null;
        }
        return new AuditQuery(AuditHost.Text.Trim(),
            AuditSource.SelectedIndex > 0 ? (string)AuditSource.SelectedItem : "",
            AuditDecision.SelectedIndex > 0 ? (string)AuditDecision.SelectedItem : "",
            AuditSearch.Text.Trim(), since, until, AuditModel.QueryLimit);
    }

    internal void RefreshAudit(object sender, RoutedEventArgs e)
    {
        if (review is { } connection) _ = ReadAudit(connection);
    }

    internal void AuditFilterChanged(object sender, RoutedEventArgs e)
    {
        if (!auditFiltersReady) return;
        if (ActivityPage.Visibility == Visibility.Visible && ReviewTabs.SelectedIndex == AuditPaneIndex && review is { } connection)
            _ = ReadAudit(connection, debounce: true);
    }

    internal void AuditResultChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!auditFiltersReady || review is not { } connection) return;
        CancelAuditExport(connection, "结果条件已更改，导出已取消。");
        if (connection.AuditEntries != null) RenderAudit(connection);
    }

    private async Task ReadAudit(ReviewConnection connection, bool debounce = false, Guid? locate = null)
    {
        if (!IsCurrentReview(connection)) return;
        PopulateAuditFilters();
        int request = ++connection.AuditRequest;
        connection.AuditRead?.Cancel();
        CancelAuditExport(connection, "查询条件已更改，导出已取消。");
        connection.AppliedAuditQuery = null;
        connection.AuditEntries = null;
        ClearAuditResult();
        var query = GetAuditQuery();
        if (query == null) { connection.AuditRead = null; UpdateAuditActions(); return; }

        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(connection.Token);
        connection.AuditRead = cancellation;
        UpdateAuditActions();
        AuditStatus.Text = $"正在读取审计 · 单次上限 {query.Limit} 条";
        try
        {
            if (debounce) await Task.Delay(320, cancellation.Token);
            var entries = await connection.Client.Audit(query, cancellation.Token);
            if (!IsCurrentReview(connection) || request != connection.AuditRequest || cancellation.IsCancellationRequested) return;
            connection.AppliedAuditQuery = query;
            connection.AuditEntries = entries;
            RenderAudit(connection);
            if (locate is { } id)
            {
                if (AuditRows.Children.OfType<Border>().FirstOrDefault(row => (Guid?)row.Tag == id) is { } row)
                {
                    row.BorderThickness = new Thickness(2);
                    row.BorderBrush = locatedBorder;
                    row.StartBringIntoView();
                    AuditStatus.Text += $" · 已定位审计 {id:D}";
                }
                else AuditStatus.Text += $" · 本次查询未找到关联审计 {id:D}";
            }
        }
        catch (Exception) when (cancellation.IsCancellationRequested) { }
        catch (Exception ex) when (request == connection.AuditRequest && IdentityFailure(ex)) { RediscoverReview(connection); }
        catch (Exception ex)
        {
            if (IsCurrentReview(connection) && request == connection.AuditRequest)
                AuditStatus.Text = AuditError(ex, export: false);
        }
        finally
        {
            if (connection.AuditRead == cancellation)
            {
                connection.AuditRead = null;
                if (IsCurrentReview(connection)) UpdateAuditActions();
            }
        }
    }

    private async Task LocateAuditEvent(ReviewConnection connection, DaemonEvent evt, Guid id)
    {
        if (!IsCurrentReview(connection)) return;
        AuditHost.Text = evt.Detail("host") ?? "";
        AuditSource.SelectedIndex = AuditDecision.SelectedIndex = AuditResult.SelectedIndex = AuditWindow.SelectedIndex = 0;
        AuditSearch.Text = "";
        // The event's explicit audit ID is the only match. The event's host and time reduce the query window.
        AuditSince.Text = evt.Timestamp.AddMinutes(-2).ToString("O");
        AuditUntil.Text = evt.Timestamp.AddMinutes(2).ToString("O");
        ReviewTabs.SelectedIndex = AuditPaneIndex;
        await ReadAudit(connection, locate: id);
    }

    internal void CancelAudit(object sender, RoutedEventArgs e)
    {
        if (review is not { } connection) return;
        if (connection.AuditRead is { } reading)
        {
            connection.AuditRead = null;
            ++connection.AuditRequest;
            reading.Cancel();
            AuditStatus.Text = "已取消审计查询。";
        }
        CancelAuditExport(connection, "已取消审计导出。");
        UpdateAuditActions();
    }

    private void ClearAuditResult()
    {
        visibleAudit = [];
        selectedAudit.Clear();
        AuditRows.Children.Clear();
        AuditChartScope.Text = AuditChartTrend.Text = AuditChartRisk.Text = AuditChartSource.Text =
            AuditChartDecision.Text = AuditChartHostHour.Text = "";
        UpdateAuditActions();
    }

    private void RenderAudit(ReviewConnection connection)
    {
        if (connection.AppliedAuditQuery is not { } query || connection.AuditEntries is not { } entries) return;
        visibleAudit = AuditResults.Apply(entries, SelectedAuditResult);
        selectedAudit.IntersectWith(visibleAudit);
        RenderAuditRows();
        AuditStatus.Text = Join(query.Host.Length == 0 ? "全部主机" : query.Host,
            AuditModel.Coverage(entries.Length, query.Limit),
            visibleAudit.Length == entries.Length ? null : $"本地结果筛选后 {visibleAudit.Length} 条",
            query.Since is { } since ? $"起 {since.ToLocalTime():yyyy-MM-dd HH:mm:ss}" : null,
            query.Until is { } until ? $"止 {until.ToLocalTime():yyyy-MM-dd HH:mm:ss}" : null);
        if (visibleAudit.Length == 0)
            AuditStatus.Text += entries.Length == 0 ? " · 当前查询暂无记录，可调整主机或日期后重新查询。" :
                " · 当前筛选无匹配，可选择全部结果。";
        RenderAuditCharts(visibleAudit, query);
        UpdateAuditActions();
    }

    private void RenderAuditRows()
    {
        AuditRows.Children.Clear();
        foreach (var entry in visibleAudit) AuditRows.Children.Add(MakeAuditRow(entry));
    }

    private void RenderAuditCharts(AuditEntry[] rows, AuditQuery query)
    {
        AuditChartScope.Text = $"{rows.Length} 条可见记录 · 单次查询上限 {query.Limit} · 图表与当前列表使用同一批记录";
        AuditChartTrend.Text = AuditModel.Render(AuditModel.ByTime(rows));
        AuditChartRisk.Text = AuditModel.Render(AuditModel.ByRisk(rows), 12);
        AuditChartSource.Text = AuditModel.Render(AuditModel.BySource(rows), 12);
        AuditChartDecision.Text = AuditModel.Render(AuditModel.ByDecision(rows), 12);
        var cells = AuditModel.HostByTime(rows);
        AuditChartHostHour.Text = cells.Length == 0 ? "" :
            "主机 × 时间\n" + string.Join("\n", cells.Select(row =>
                $"{row.Host,-16} {string.Join(" ", row.Counts.Select(count => count == 0 ? "·" : count.ToString()))}"));
    }

    private Border MakeAuditRow(AuditEntry entry)
    {
        var content = new StackPanel { Spacing = 5 };
        var row = Tile(content);
        row.Tag = entry.Id;
        string id = entry.Id == Guid.Empty ? entry.Ts.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture) : entry.Id.ToString("D");
        AutomationProperties.SetAutomationId(row, $"Audit-{id}");
        var check = new CheckBox { Content = "选中", IsChecked = selectedAudit.Contains(entry) };
        AutomationProperties.SetAutomationId(check, $"AuditSelect-{id}");
        AutomationProperties.SetName(check, $"选择审计记录 {id}");
        check.Checked += (_, _) => { selectedAudit.Add(entry); UpdateAuditActions(); };
        check.Unchecked += (_, _) => { selectedAudit.Remove(entry); UpdateAuditActions(); };
        content.Children.Add(check);

        string? Field(string column, string? value) => auditColumns.Contains(column) ? value : null;
        void Add(string text, bool command = false, bool strong = false)
        {
            if (!string.IsNullOrWhiteSpace(text)) content.Children.Add(Label(text, command: command, strong: strong));
        }
        Add(Join(Field("时间", entry.Ts.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss")), Field("主机", entry.Host),
            Field("来源", entry.Source), Field("风险", entry.RiskUnclassified ? "命令语言未经风险分类" : RiskLabel(entry.RiskLevel))), strong: true);
        if (auditColumns.Contains("命令"))
        {
            if (entry.OriginalCommand is { } original)
            {
                var requested = Label($"请求原文 · {original}", command: true);
                var actual = Label($"执行命令 · {entry.Command}", command: true);
                AutomationProperties.SetAutomationId(requested, $"AuditOriginalCommand-{id}");
                AutomationProperties.SetAutomationId(actual, $"AuditExecutedCommand-{id}");
                content.Children.Add(requested);
                content.Children.Add(actual);
            }
            else Add(entry.Command, command: true);
        }
        Add(Join(Field("授权", Join($"授权 · {DecisionLabel(entry.Decision)}", entry.DecidedBy)),
            Field("结果", $"结果 · {ExecutionLabel(entry)}"), Field("退出码",
                !entry.TerminalInput && entry.ExitCode is { } code ? $"退出码 {code}" : null),
            Field("耗时", $"{entry.DurationMs:0.##} ms")));
        Add(Join(Field("变更编号", entry.ChangeId), Field("原因", entry.Reason),
            Field("记录 ID", entry.Id == Guid.Empty ? "记录无 ID" : id)));

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var copy = new Button { Content = "复制命令", Padding = new Thickness(8, 3, 8, 3) };
        AutomationProperties.SetAutomationId(copy, $"AuditCopy-{entry.Ts.ToUnixTimeMilliseconds()}");
        copy.Click += (_, _) => CopyAuditCommand(entry);
        var replay = new Button { Content = "在终端重放", Padding = new Thickness(8, 3, 8, 3) };
        AutomationProperties.SetAutomationId(replay, $"AuditReplay-{entry.Ts.ToUnixTimeMilliseconds()}");
        replay.Click += (_, _) => ReplayAuditCommand(entry);
        var execute = new Button { Content = "打开执行…", Padding = new Thickness(8, 3, 8, 3) };
        AutomationProperties.SetAutomationId(execute, $"AuditExecute-{entry.Ts.ToUnixTimeMilliseconds()}");
        execute.Click += (_, _) => OpenAuditInExecution(entry);
        actions.Children.Add(copy);
        actions.Children.Add(replay);
        actions.Children.Add(execute);
        content.Children.Add(actions);
        return row;
    }

    internal void CopyAuditSelection(object sender, RoutedEventArgs e)
    {
        if (selectedAudit.Count == 0) return;
        try
        {
            var data = new DataPackage();
            data.SetText(AuditExportData.SelectionJson(visibleAudit.Where(selectedAudit.Contains)));
            Clipboard.SetContent(data);
            AuditExportStatus.Text = $"已复制 {selectedAudit.Count} 条审计 JSON。";
        }
        catch (Exception ex) { AuditExportStatus.Text = $"无法复制审计 JSON · {ex.Message}"; }
    }

    private void UpdateAuditActions()
    {
        var connection = review;
        bool ready = connection?.AppliedAuditQuery != null && connection.AuditRead == null && connection.AuditExport == null;
        AuditCopySelection.IsEnabled = selectedAudit.Count > 0;
        AuditExportVisible.IsEnabled = ready;
        bool server = AuditResults.ServerExportAllowed(SelectedAuditResult);
        AuditExportServer.IsEnabled = ready && server;
        AutomationProperties.SetHelpText(AuditExportServer, server ? "按已应用条件重新查询 daemon 并导出" :
            "服务端不支持当前结果筛选，可导出当前可见记录");
        AuditCancel.IsEnabled = connection?.AuditRead != null || connection?.AuditExport != null;
    }

    private void CancelAuditExport(ReviewConnection connection, string message)
    {
        if (connection.AuditExport is not { } export) return;
        connection.AuditExport = null;
        export.Cancel();
        AuditExportStatus.Text = message;
        UpdateAuditActions();
    }

    internal async void ExportVisibleAudit(object sender, RoutedEventArgs e) => await ExportAudit(server: false);
    internal async void ExportServerAudit(object sender, RoutedEventArgs e) => await ExportAudit(server: true);

    private async Task ExportAudit(bool server)
    {
        if (review is not { AppliedAuditQuery: { } query, AuditRead: null, AuditExport: null } connection) return;
        if (server && !AuditResults.ServerExportAllowed(SelectedAuditResult))
        {
            AuditExportStatus.Text = "服务端不支持当前结果筛选。请选择导出可见记录。";
            return;
        }
        var rows = visibleAudit;
        var format = AuditFormatPicker.SelectedIndex == 1 ? AuditFormat.Csv : AuditFormat.Jsonl;
        var extension = format == AuditFormat.Csv ? ".csv" : ".jsonl";
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(connection.Token);
        connection.AuditExport = cancellation;
        UpdateAuditActions();
        bool Current() => IsCurrentReview(connection) && connection.AuditExport == cancellation && !cancellation.IsCancellationRequested;
        try
        {
            AuditExportStatus.Text = server ? $"服务端条件导出 · 上限 {query.Limit} 条" : $"导出当前可见的 {rows.Length} 条记录";
            var picker = new Microsoft.Windows.Storage.Pickers.FileSavePicker(AppWindow.Id)
            {
                SuggestedFileName = $"agent2ssh-audit-{(server ? "filtered" : "visible")}-{DateTime.Now:yyyyMMdd-HHmmss}"
            };
            picker.FileTypeChoices.Add(format == AuditFormat.Csv ? "CSV" : "JSON Lines", [extension]);
            var file = await picker.PickSaveFileAsync();
            if (!Current()) return;
            if (file == null) { AuditExportStatus.Text = "已取消保存审计导出。"; return; }
            var data = server ? await connection.Client.ExportAudit(query, format, cancellation.Token)
                : AuditExportData.Visible(rows, format);
            if (!Current()) return;
            int count = AuditExportData.Count(data, format);
            if (server && count == 0)
            {
                AuditExportStatus.Text = "当前条件在服务端无匹配记录，未写入文件。";
                return;
            }
            string temporary = file.Path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                await File.WriteAllBytesAsync(temporary, data, cancellation.Token);
                if (!Current()) return;
                File.Move(temporary, file.Path, overwrite: true);
            }
            finally { if (File.Exists(temporary)) File.Delete(temporary); }
            AuditExportStatus.Text = $"已导出 {count} 条 · {(server ? "服务端条件" : "当前可见记录")} · {file.Path}";
        }
        catch (Exception) when (!Current()) { }
        catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); }
        catch (Exception ex) { AuditExportStatus.Text = AuditError(ex, export: true); }
        finally
        {
            if (connection.AuditExport == cancellation)
            {
                connection.AuditExport = null;
                if (IsCurrentReview(connection)) UpdateAuditActions();
            }
        }
    }

    private static string AuditError(Exception error, bool export) => error switch
    {
        HttpRequestException { StatusCode: HttpStatusCode.Forbidden } =>
            export ? "没有服务端审计导出权限，仍可导出当前可见记录。" : "当前令牌没有审计查询权限。",
        HttpRequestException { StatusCode: HttpStatusCode.NotFound or HttpStatusCode.MethodNotAllowed or HttpStatusCode.NotImplemented } =>
            export ? "此 daemon 不提供审计导出接口，可导出当前可见记录。" : "此 daemon 不提供审计查询接口。",
        _ => $"{(export ? "无法导出审计" : "无法读取审计")} · {error.Message}"
    };
}
