using System;
using System.Collections.Generic;
using System.Linq;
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
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap, Foreground = Brush(185, 199, 217, 255) };
    private readonly TextBlock batchLabel = new() { FontFamily = new FontFamily("Cascadia Mono"), FontSize = 11, Foreground = Brush(164, 180, 205, 255), TextWrapping = TextWrapping.Wrap };
    private readonly Button startButton = new() { Content = "执行批处理" };
    private readonly Button queryButton = new() { Content = "查询批次", Visibility = Visibility.Collapsed };
    private readonly Button closeButton = new() { Content = "关闭" };
    private readonly List<(TerminalFileEntry Entry, TextBlock Outcome, TextBlock Detail)> rowViews = [];
    private Guid? batchId;
    private bool busy, closed;

    internal static void Show(DaemonClient client, SharedHostRoute route, string directory, TerminalFileEntry[] entries)
    {
        open?.Close();
        var window = new SharedFileBatchWindow(client, route, directory, entries);
        open = window;
        window.Activate();
    }

    internal static void CloseIfOpen()
    {
        var existing = open;
        open = null;
        existing?.Close();
    }

    private static SolidColorBrush Brush(byte r, byte g, byte b, byte a) => new(Windows.UI.Color.FromArgb(a, r, g, b));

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
        var root = new Grid { Background = Brush(21, 25, 34, 255), Padding = new Thickness(16), RowSpacing = 10 };
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var title = new TextBlock { Text = "远程文件批处理", FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Foreground = Brush(230, 237, 245, 255) };
        var routeText = new TextBlock
        {
            Text = $"{hostAlias} · {route.Address} · {directory}\n链路：{route.ChainSummary()}\n按当前主机配置执行，可在主窗口处理审批。",
            FontFamily = new FontFamily("Cascadia Mono"), FontSize = 12, Foreground = Brush(164, 180, 205, 255),
            TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true
        };
        AutomationProperties.SetAutomationId(routeText, "SharedBatchRoute");
        root.Children.Add(title);
        Grid.SetRow(routeText, 1);
        root.Children.Add(routeText);

        var options = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        var actionLabel = new TextBlock { Text = "操作", VerticalAlignment = VerticalAlignment.Center, Foreground = Brush(200, 210, 225, 255) };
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
        };
        options.Children.Add(actionLabel);
        options.Children.Add(actionPicker);
        Grid.SetRow(options, 2);
        root.Children.Add(options);

        foreach (var entry in entries)
        {
            var outcome = new TextBlock { Text = "等待结果", FontSize = 12, Foreground = Brush(138, 153, 176, 255), TextWrapping = TextWrapping.Wrap };
            var detail = new TextBlock
            {
                Text = "", FontFamily = new FontFamily("Cascadia Mono"), FontSize = 11,
                Foreground = Brush(190, 202, 219, 255), TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true
            };
            var itemPanel = new StackPanel { Spacing = 3 };
            itemPanel.Children.Add(new TextBlock { Text = entry.Name, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Foreground = Brush(230, 237, 245, 255) });
            itemPanel.Children.Add(outcome);
            itemPanel.Children.Add(detail);
            var card = new Border
            {
                Background = Brush(29, 35, 48, 255), CornerRadius = new CornerRadius(6), Padding = new Thickness(10, 7, 10, 7),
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
        Closed += (_, _) => { closed = true; if (ReferenceEquals(open, this)) open = null; };
        UpdateButtons();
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
        closeButton.IsEnabled = !busy;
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
            var report = await client.RunSftpBatch(new SftpBatchRequest(hostAlias, items, BatchId: id), CancellationToken.None);
            if (closed) return;
            ApplyReport(report);
        }
        catch (DaemonInstanceChangedException)
        {
            if (!closed) SetStatus("daemon 实例或认证已变化，请关闭窗口并重新打开后再试；本次不会自动重发。");
        }
        catch (ManagementResultUnknownException)
        {
            if (!closed) SetStatus($"批处理结果待确认；批次 ID {batchId:D}，不会自动重发，请点「查询批次」核对。");
        }
        catch (Exception ex)
        {
            if (!closed) SetStatus($"批处理失败 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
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
                row.Outcome.Foreground = Brush(240, 182, 127, 255);
                row.Detail.Text = "";
                continue;
            }
            row.Outcome.Text = result.Outcome;
            row.Outcome.Foreground = result.Ok ? Brush(114, 227, 192, 255) : Brush(240, 182, 127, 255);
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
