using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace Agent2SSHNative;

/// <summary>
/// Non-modal shared SFTP batch window. A separate window keeps the main window's approval
/// sidebar usable while `POST /sftp/batch` waits for authorization. The batch ID is assigned
/// before dispatch, so an uncertain reply can be reconciled with `GET /sftp/batch/{id}` and is
/// never replayed blindly.
/// </summary>
internal sealed class SharedFileBatchWindow : Window
{
    private static SharedFileBatchWindow? open;
    private readonly DaemonClient client;
    private readonly SharedHostRoute route;
    private readonly string hostAlias, directory;
    private readonly TerminalFileEntry[] entries;
    private readonly ComboBox actionPicker;
    private readonly StackPanel rows = new() { Spacing = 8 };
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap, Foreground = UiTheme.Text2Brush };
    private readonly TextBlock batchLabel = new() { FontFamily = new FontFamily("Cascadia Mono"), FontSize = 11, Foreground = UiTheme.Text2Brush, TextWrapping = TextWrapping.Wrap };
    private readonly Button startButton = new() { Content = "执行批处理" };
    private readonly Button queryButton = new() { Content = "查询批次", Visibility = Visibility.Collapsed };
    private readonly Button closeButton = new() { Content = "关闭" };
    private readonly List<(TerminalFileEntry Entry, TextBlock Outcome, TextBlock Detail)> rowViews = [];
    private Guid? batchId;
    private bool busy, closed, submittingBatch, unconfirmedBatch, batchKnownRunning, batchFinishedState, allowClose, closePromptActive;
    private static Guid? recoverableBatchId;
    internal static SharedFileBatchWindow? Open => open;
    private static string? recoverableInstance;
    internal static Guid? RecoverableBatchFor(string identityKey) =>
        identityKey.Length > 0 && recoverableInstance == identityKey ? recoverableBatchId : null;

    internal static void Show(DaemonClient client, SharedHostRoute route, string directory, TerminalFileEntry[] entries)
    {
        if (open is { } existing)
        {
            // Never overwrite a window whose batch is still submitting or whose outcome is unknown.
            if (existing.submittingBatch || (existing.unconfirmedBatch && !existing.batchKnownRunning))
            {
                existing.Activate();
                existing.SetStatus($"已有批处理窗口正在提交或结果待核对（批次 ID {(existing.batchId is { } id ? id.ToString("D") : "—")}）；未覆盖该窗口，不会自动重发。");
                return;
            }
            existing.allowClose = true;
            existing.Close();
            if (ReferenceEquals(open, existing)) open = null;
        }
        var window = new SharedFileBatchWindow(client, route, directory, entries);
        open = window;
        window.Activate();
    }

    /// <summary>Force-close is used by daemon change and the confirmed main-window exit flow.</summary>
    internal static void CloseIfOpen()
    {
        var existing = open;
        open = null;
        if (existing != null) existing.allowClose = true;
        existing?.Close();
    }

    internal SharedFileBatchLifecycle LifecycleSnapshot =>
        new(busy, submittingBatch, batchId, batchFinishedState, unconfirmedBatch);

    internal bool DaemonBatchContinues => batchId != null && batchKnownRunning && !submittingBatch && !unconfirmedBatch;


    private SharedFileBatchWindow(DaemonClient client, SharedHostRoute route, string directory, TerminalFileEntry[] entries)
    {
        this.client = client;
        this.route = route;
        hostAlias = route.Host.Name;
        this.directory = directory;
        this.entries = entries;
        Title = "远程文件批处理 · Agent2SSH";
        ExtendsContentIntoTitleBar = false;
        AppWindow.ResizeClient(new SizeInt32(720, 620));
        var root = new Grid { Background = UiTheme.Canvas1Brush, Padding = new Thickness(16), RowSpacing = 10 };
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var title = new TextBlock { Text = "远程文件批处理", FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Foreground = UiTheme.Text1Brush };
        var routeText = new TextBlock
        {
            Text = $"{hostAlias} · {route.Address} · {directory}\n链路：{route.ChainSummary()}\n按当前主机配置执行，可在主窗口处理审批。",
            FontFamily = new FontFamily("Cascadia Mono"), FontSize = 12, Foreground = UiTheme.Text2Brush,
            TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true
        };
        AutomationProperties.SetAutomationId(routeText, "SharedBatchRoute");
        root.Children.Add(title);
        Grid.SetRow(routeText, 1);
        root.Children.Add(routeText);

        var options = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        var actionLabel = new TextBlock { Text = "操作", VerticalAlignment = VerticalAlignment.Center, Foreground = UiTheme.Text2Brush };
        actionPicker = new ComboBox { MinWidth = 190 };
        actionPicker.Items.Add("文件详情");
        actionPicker.Items.Add("读取内容");
        actionPicker.Items.Add("校验 SHA-256");
        actionPicker.Items.Add("永久删除");
        actionPicker.SelectedIndex = 0;
        AutomationProperties.SetAutomationId(actionPicker, "SharedBatchAction");
        AutomationProperties.SetName(actionPicker, "批处理操作");
        actionPicker.SelectionChanged += (_, _) =>
        {
            bool delete = actionPicker.SelectedIndex == 3;
            startButton.Content = delete ? "确认删除" : "执行批处理";
            UiTheme.StyleButton(startButton, delete ? "DangerButtonStyle" : "PrimaryButtonStyle");
        };
        options.Children.Add(actionLabel);
        options.Children.Add(actionPicker);
        Grid.SetRow(options, 2);
        root.Children.Add(options);

        foreach (var entry in entries)
        {
            var outcome = new TextBlock { Text = "等待结果", FontSize = 12, Foreground = UiTheme.Text3Brush, TextWrapping = TextWrapping.Wrap };
            var detail = new TextBlock
            {
                Text = "", FontFamily = new FontFamily("Cascadia Mono"), FontSize = 11,
                Foreground = UiTheme.Text2Brush, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true
            };
            var itemPanel = new StackPanel { Spacing = 3 };
            itemPanel.Children.Add(new TextBlock { Text = entry.Name, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Foreground = UiTheme.Text1Brush });
            itemPanel.Children.Add(outcome);
            itemPanel.Children.Add(detail);
            var card = new Border
            {
                Background = UiTheme.Canvas2Brush, CornerRadius = new CornerRadius(6), Padding = new Thickness(10, 7, 10, 7),
                Child = itemPanel
            };
            rows.Children.Add(card);
            rowViews.Add((entry, outcome, detail));
        }
        var scroll = new ScrollViewer { Content = rows, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Grid.SetRow(scroll, 3);
        root.Children.Add(scroll);

        batchLabel.Text = "";
        Grid.SetRow(batchLabel, 4);
        root.Children.Add(batchLabel);

        var footer = new Grid { ColumnSpacing = 10 };
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        status.Text = "先选择操作再执行；批处理 ID 在派发前分配。";
        AutomationProperties.SetAutomationId(status, "SharedBatchStatus");
        footer.Children.Add(status);
        startButton.Click += async (_, _) => await StartBatch();
        AutomationProperties.SetAutomationId(startButton, "SharedBatchStart");
        Grid.SetColumn(startButton, 1);
        footer.Children.Add(startButton);
        queryButton.Click += async (_, _) => await QueryBatch();
        AutomationProperties.SetAutomationId(queryButton, "SharedBatchQuery");
        Grid.SetColumn(queryButton, 2);
        footer.Children.Add(queryButton);
        closeButton.Click += (_, _) => Close();
        AutomationProperties.SetAutomationId(closeButton, "SharedBatchClose");
        Grid.SetColumn(closeButton, 3);
        footer.Children.Add(closeButton);
        Grid.SetRow(footer, 5);
        root.Children.Add(footer);
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [startButton], quiet: [closeButton]);
        UiTheme.ToolStatus(status, batchLabel);
        AppWindow.Closing += ProtectBatchOnClose;
        Closed += (_, _) => { closed = true; if (ReferenceEquals(open, this)) open = null; };
        if (recoverableBatchId is { } savedId && recoverableInstance == client.IdentityKey)
        {
            batchId = savedId;
            unconfirmedBatch = true;
            queryButton.Visibility = Visibility.Visible;
            SetStatus($"已恢复未确认批次（批次 ID {savedId:D}）；不会自动重发，请点「查询批次」只读核对实际结果。");
        }
        UpdateButtons();
    }

    /// <summary>Called only after the parent main window has already completed unified exit confirmation.</summary>
    internal static void ForceCloseForExit()
    {
        if (open is not { } window) return;
        window.allowClose = true;
        window.Close();
        if (ReferenceEquals(open, window)) open = null;
    }

    private async void ProtectBatchOnClose(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (allowClose || (!submittingBatch && !unconfirmedBatch)) return;
        args.Cancel = true;
        if (closePromptActive) return;
        closePromptActive = true;
        try
        {
            var dialog = new ContentDialog
            {
                XamlRoot = Content.XamlRoot,
                Title = "批处理提交或结果尚未确认",
                Content = $"批处理可能已发送并生效（批次 ID {(batchId is { } id ? id.ToString("D") : "—")}）。关闭窗口不会取消 daemon 上的批次，重开后仍可按该批次 ID 查询；不会自动重发。",
                PrimaryButtonText = "仍然关闭",
                CloseButtonText = "继续查看",
                DefaultButton = ContentDialogButton.Close
            };
            if (await dialog.ShowThemedAsync() != ContentDialogResult.Primary) return;
            allowClose = true;
            Close();
        }
        finally { closePromptActive = false; }
    }

    private void SetStatus(string text)
    {
        status.Text = text;
        AutomationProperties.SetHelpText(status, text);
    }

    private void UpdateButtons()
    {
        startButton.IsEnabled = !busy && batchId == null && entries.Length is > 0 and <= 32;
        actionPicker.IsEnabled = !busy && batchId == null;
        queryButton.Visibility = batchId != null ? Visibility.Visible : Visibility.Collapsed;
        queryButton.IsEnabled = !busy && batchId != null;
        closeButton.IsEnabled = !closePromptActive;
        batchLabel.Text = batchId is { } id ? $"批次 ID {id:D}" : "";
    }

    private async Task<bool> RouteCurrent(CancellationToken ct)
    {
        await client.Verify(ct);
        var currentHosts = await client.Hosts(ct);
        var currentProxies = route.Proxies.Length > 0 ? await client.Proxies(ct) : [];
        if (closed) return false;
        if (!route.Matches(currentHosts, currentProxies))
        {
            SetStatus("主机、跳板或代理配置已变化，请关闭窗口并重新选择目标。");
            return false;
        }
        return true;
    }

    private async Task StartBatch()
    {
        if (busy || batchId != null) return;
        int index = actionPicker.SelectedIndex;
        string operation = index switch { 1 => "read", 2 => "file", 3 => "delete", _ => "stat" };
        busy = true;
        UpdateButtons();
        try
        {
            if (!await RouteCurrent(CancellationToken.None)) return;
            var id = Guid.NewGuid();
            batchId = id;
            var items = entries.Select((entry, itemIndex) =>
            {
                string path;
                try { path = WindowsTerminalFiles.Join(true, directory, entry.Name); }
                catch (ArgumentException ex) { throw new InvalidOperationException(ex.Message); }
                return operation switch
                {
                    "read" => new SftpBatchItem("read", hostAlias, path, MaxBytes: 32768, Id: itemIndex.ToString()),
                    "file" => new SftpBatchItem("file", hostAlias, path, Action: "checksum", Id: itemIndex.ToString()),
                    "delete" => new SftpBatchItem(entry.Directory ? "rm-rf" : "rm", hostAlias, path, Id: itemIndex.ToString()),
                    _ => new SftpBatchItem("stat", hostAlias, path, Id: itemIndex.ToString())
                };
            }).ToArray();
            SetStatus("正在执行批处理…");
            UpdateButtons();
            submittingBatch = true;
            UpdateButtons();
            var report = await client.RunSftpBatch(new SftpBatchRequest(hostAlias, items, BatchId: id), CancellationToken.None);
            unconfirmedBatch = false;
            batchKnownRunning = !report.Finished;
            batchFinishedState = report.Finished;
            if (report.Finished) { recoverableBatchId = null; recoverableInstance = null; }
            else { recoverableBatchId = id; recoverableInstance = client.IdentityKey; }
            if (closed) return;
            ApplyReport(report);
        }
        catch (DaemonInstanceChangedException)
        {
            if (submittingBatch) { unconfirmedBatch = true; batchKnownRunning = false; }
            if (!closed) SetStatus("daemon 实例或认证已变化，请关闭窗口并重新打开后再试；本次不会自动重发。");
        }
        catch (ManagementResultUnknownException)
        {
            unconfirmedBatch = true;
            batchKnownRunning = false;
            if (batchId is { } pendingId)
            {
                recoverableBatchId = pendingId;
                recoverableInstance = client.IdentityKey;
            }
            if (!closed) SetStatus($"批处理结果待确认；批次 ID {batchId:D}，不会自动重发，请点「查询批次」核对。关闭窗口后重开仍可恢复该批次 ID。");
        }
        catch (HttpRequestException ex) when (ex.StatusCode.HasValue)
        {
            unconfirmedBatch = false;
            batchKnownRunning = false;
            if (!closed) SetStatus($"批处理请求被 daemon 拒绝 · {SharedCoreModel.ErrorText(ex)}；未显示为成功，可点「查询批次」核对批次 ID。");
        }
        catch (Exception ex)
        {
            unconfirmedBatch = true;
            if (!closed) SetStatus($"批处理失败且结果未确认 · {SharedCoreModel.ErrorText(ex)}；不会自动重发，请查询批次核对。");
        }
        finally
        {
            submittingBatch = false;
            busy = false;
            if (!closed) UpdateButtons();
        }
    }


    private async Task QueryBatch()
    {
        if (busy || batchId is not { } id) return;
        busy = true;
        UpdateButtons();
        try
        {
            SetStatus("正在查询批次结果…");
            var report = await client.SftpBatchStatus(id, CancellationToken.None);
            unconfirmedBatch = false;
            batchKnownRunning = !report.Finished;
            batchFinishedState = report.Finished;
            if (report.Finished) { recoverableBatchId = null; recoverableInstance = null; }
            else { recoverableBatchId = id; recoverableInstance = client.IdentityKey; }
            if (closed) return;
            ApplyReport(report);
        }
        catch (Exception ex)
        {
            if (!closed) SetStatus($"查询批次失败 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
            busy = false;
            if (!closed) UpdateButtons();
        }
    }

    private void ApplyReport(SftpBatchReport report)
    {
        foreach (var (row, index) in rowViews.Select((row, index) => (row, index)))
        {
            var result = report.Results.FirstOrDefault(item => item.Index == index);
            if (result == null)
            {
                row.Outcome.Text = report.Finished ? "未返回结果" : "等待结果";
                row.Outcome.Foreground = UiTheme.RiskMediumBrush;
                row.Detail.Text = "";
                continue;
            }
            row.Outcome.Text = result.Outcome;
            row.Outcome.Foreground = result.Ok ? UiTheme.RiskLowBrush : UiTheme.RiskMediumBrush;
            row.Detail.Text = result.Ok ? Render(result.Result) : result.Error?.Text ?? "";
        }
        SetStatus(report.Finished
            ? $"{(actionPicker.SelectedIndex == 3 ? "删除" : "批处理")}完成 · {report.Completed}/{report.Total} 项 · 成功 {report.Successful} · 失败 {report.Failed}"
            : $"批处理进行中 · 已完成 {report.Completed}/{report.Total} 项（可稍后点「查询批次」）");
    }

    private static string Render(JsonElement? value)
    {
        if (value is not { } element || element.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null) return "";
        if (element.ValueKind == JsonValueKind.Object && element.TryGetProperty("text", out var text) &&
            text.ValueKind == JsonValueKind.String)
            return Truncate(text.GetString() ?? "");
        try
        {
            return Truncate(JsonSerializer.Serialize(element, new JsonSerializerOptions { WriteIndented = true }));
        }
        catch (Exception) { return ""; }
    }

    private static string Truncate(string text) => text.Length <= 16 * 1024 ? text : text[..(16 * 1024)] + "…";
}
