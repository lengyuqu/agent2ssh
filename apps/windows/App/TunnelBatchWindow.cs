using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed class TunnelBatchWindow : Window
{
    private sealed record Choice(string Label, string Value)
    {
        public override string ToString() => Label;
    }

    private sealed record DraftFields(Guid Id, ComboBox Direction, TextBox Bind, TextBox Target,
        TextBox Port, ComboBox Via, Button Remove, FrameworkElement View)
    {
        internal TunnelBatchDraft Read() => new(Id, ((Choice)Direction.SelectedItem).Value,
            Bind.Text, Target.Text, Port.Text, ((Choice?)Via.SelectedItem)?.Value);
    }

    private readonly DaemonClient source;
    private readonly Func<bool> isCurrent;
    private readonly Action refreshTunnels;
    private readonly CancellationTokenSource lifetime = new();
    private readonly TunnelBatchModel model = new();
    private readonly List<DraftFields> fields = new();
    private readonly Dictionary<Guid, TunnelBatchRow> displayed = new();
    private ForwardStatus[] listening = [];
    private HostEntry[] hosts = [];
    private Guid? instance;
    private bool reading, closed;
    private string? initialHost;
    private int rowNumber, runSequence;

    private readonly ComboBox host = Identify(new ComboBox { Header = "共用主机", MinWidth = 230 }, "TunnelBatchHost");
    private readonly StackPanel editor = new() { Spacing = 12 };
    private readonly StackPanel draftRows = new() { Spacing = 12 };
    private readonly StackPanel results = new() { Spacing = 9 };
    private readonly TextBlock status = Identify(new TextBlock { TextWrapping = TextWrapping.Wrap }, "TunnelBatchStatus");
    private readonly ProgressBar progress = Identify(new ProgressBar { Height = 4 }, "TunnelBatchProgress");
    private readonly Button append = ButtonFor("添加规则", "TunnelBatchAddRow");
    private readonly Button preview = ButtonFor("预览规则", "TunnelBatchPreview");
    private readonly Button back = ButtonFor("返回编辑", "TunnelBatchBack");
    private readonly Button confirm = ButtonFor("确认创建", "TunnelBatchConfirm");
    private readonly Button cancel = ButtonFor("停止发送剩余规则", "TunnelBatchCancel");
    private readonly Button approvals = ButtonFor("查看审批", "TunnelBatchApprovals");
    private readonly Button retry = ButtonFor("预览明确失败的规则", "TunnelBatchRetry");
    private readonly Button done = ButtonFor("关闭", "TunnelBatchDone");

    internal bool IsSubmitting => model.Stage == TunnelBatchStage.Running;
    internal bool HasUnknownResult => model.Receipts.Values.Any(receipt => receipt.Outcome == TunnelBatchOutcome.Unknown);
    internal bool HasDraft => model.Stage == TunnelBatchStage.Reviewing ||
        (model.Stage == TunnelBatchStage.Editing &&
         (rowNumber != 2 || fields.Count != 2 || (host.SelectedItem as Choice)?.Value != initialHost ||
          fields.Select(row => row.Read()).Any(row => row.Direction != "local" || row.BindPort.Length > 0 ||
              row.TargetHost != "127.0.0.1" || row.TargetPort.Length > 0 || !string.IsNullOrEmpty(row.Via))));

    internal TunnelBatchWindow(DaemonClient source, string? preferredHost, Func<bool> isCurrent,
        Action showApprovals, Action refreshTunnels)
    {
        this.source = source;
        this.isCurrent = isCurrent;
        this.refreshTunnels = refreshTunnels;
        Title = "批量新建 SSH 隧道 · Agent2SSH";
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 560;
            presenter.PreferredMinimumHeight = 445;
        }
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(900, area.Width), Math.Min(690, area.Height)));

        var root = Identify(new Grid { Padding = new Thickness(20), RowSpacing = 12 }, "TunnelBatchEditor");
        root.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new() { Height = GridLength.Auto });
        root.RowDefinitions.Add(new() { Height = GridLength.Auto });
        var body = new StackPanel { Spacing = 12 };
        editor.Children.Add(host);
        editor.Children.Add(draftRows);
        editor.Children.Add(append);
        body.Children.Add(editor);
        body.Children.Add(results);
        root.Children.Add(new ScrollViewer { Content = body, Padding = new Thickness(0, 0, 10, 0) });

        var feedback = new StackPanel { Spacing = 6 };
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        feedback.Children.Add(status);
        feedback.Children.Add(progress);
        Grid.SetRow(feedback, 1);
        root.Children.Add(feedback);
        var actions = new ActionRow();
        foreach (var button in new[] { back, preview, confirm, cancel, approvals, retry, done })
            actions.Children.Add(button);
        Grid.SetRow(actions, 2);
        root.Children.Add(actions);
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [preview, confirm], quiet: [back, done], danger: [cancel]);
        UiTheme.ToolStatus(status);

        host.SelectionChanged += (_, _) => { foreach (var row in fields) UpdateJumpChoices(row.Via); };
        append.Click += (_, _) => AddRow();
        preview.Click += async (_, _) => await Preview();
        retry.Click += async (_, _) => await Preview();
        back.Click += (_, _) =>
        {
            model.Back();
            if (model.Stage == TunnelBatchStage.Editing) displayed.Clear();
            RefreshStage();
        };
        confirm.Click += async (_, _) => await Run();
        cancel.Click += (_, _) => Cancel();
        this.approvals.Click += (_, _) => showApprovals();
        done.Click += (_, _) => Close();
        AppWindow.Closing += (_, args) =>
        {
            if (model.Stage != TunnelBatchStage.Running) return;
            args.Cancel = true;
            Cancel();
        };
        Closed += (_, _) =>
        {
            closed = true;
            lifetime.Cancel();
            lifetime.Dispose();
        };
        AddRow();
        AddRow();
        RefreshStage();
        root.Loaded += async (_, _) =>
        {
            if (instance == null && !reading && !closed) await Initialize(preferredHost);
        };
    }

    private async Task Initialize(string? preferredHost)
    {
        reading = true;
        RefreshStage();
        SetText(status, "正在读取主机与隧道…");
        try
        {
            var snapshot = await source.ReadTunnelBatch(null, lifetime.Token);
            if (closed || !isCurrent()) return;
            instance = snapshot.Instance;
            hosts = snapshot.Hosts.OrderBy(profile => profile.Name, StringComparer.Ordinal).ToArray();
            host.ItemsSource = hosts.Select(profile => new Choice(profile.Name, profile.Name)).ToArray();
            host.SelectedItem = host.Items.Cast<Choice>().FirstOrDefault(item => item.Value == preferredHost)
                ?? host.Items.Cast<Choice>().FirstOrDefault();
            initialHost = (host.SelectedItem as Choice)?.Value;
        }
        catch (Exception error)
        {
            if (!closed) SetText(status, $"读取批量新建信息失败 · {error.Message}");
            return;
        }
        finally
        {
            reading = false;
            if (!closed) RefreshStage(updateStatus: false);
        }
        SetText(status, hosts.Length == 0 ? "请先添加主机。" : "预览会读取最新隧道。确认后逐条创建并启动转发。");
    }

    private void AddRow()
    {
        if (model.Stage != TunnelBatchStage.Editing) return;
        int number = ++rowNumber;
        string prefix = $"TunnelBatchRow{number}";
        var direction = Identify(new ComboBox { Header = "方向", HorizontalAlignment = HorizontalAlignment.Stretch }, prefix + "Direction");
        direction.ItemsSource = new Choice[] { new("本机 -L", "local"), new("远端 -R", "remote") };
        direction.SelectedIndex = 0;
        var bind = Field(prefix + "BindPort", "绑定端口", "", "留空或 0 为自动");
        var target = Field(prefix + "TargetHost", "目标主机", "127.0.0.1");
        var port = Field(prefix + "TargetPort", "目标端口", "");
        var via = Identify(new ComboBox { Header = "跳板", HorizontalAlignment = HorizontalAlignment.Stretch }, prefix + "Via");
        UpdateJumpChoices(via);
        var remove = ButtonFor("移除", prefix + "Remove");
        remove.VerticalAlignment = VerticalAlignment.Bottom;
        var row = new Grid { ColumnSpacing = 8, RowSpacing = 6 };
        row.ColumnDefinitions.Add(new() { Width = new GridLength(140) });
        row.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        row.RowDefinitions.Add(new() { Height = GridLength.Auto });
        row.RowDefinitions.Add(new() { Height = GridLength.Auto });

        AddAt(row, direction, 0, 0);
        AddAt(row, target, 0, 1);
        AddAt(row, port, 0, 2);
        AddAt(row, bind, 1, 0);
        AddAt(row, via, 1, 1);
        AddAt(row, remove, 1, 2);

        var border = new Border { Padding = new Thickness(10), CornerRadius = new CornerRadius(6), Child = row };
        if (Application.Current.Resources.TryGetValue("ControlFillColorSecondaryBrush", out var fill) &&
            fill is Microsoft.UI.Xaml.Media.Brush brush) border.Background = brush;
        var draft = new DraftFields(Guid.NewGuid(), direction, bind, target, port, via, remove, border);
        remove.Click += (_, _) =>
        {
            if (reading || model.Stage != TunnelBatchStage.Editing || fields.Count < 2) return;
            fields.Remove(draft);
            draftRows.Children.Remove(border);
            RefreshStage(updateStatus: false);
        };
        fields.Add(draft);
        draftRows.Children.Add(border);
        RefreshStage(updateStatus: false);
    }

    private void UpdateJumpChoices(ComboBox field)
    {
        string? previous = (field.SelectedItem as Choice)?.Value;
        string? selected = (host.SelectedItem as Choice)?.Value;
        Choice[] choices = [new("使用主机设置", ""), .. hosts.Where(profile => profile.Name != selected)
            .Select(profile => new Choice(profile.Name, profile.Name))];
        field.ItemsSource = choices;
        field.SelectedItem = choices.FirstOrDefault(choice => choice.Value == previous) ?? choices[0];
    }

    private async Task Preview()
    {
        if (reading || closed || instance == null || model.Stage is not (TunnelBatchStage.Editing or TunnelBatchStage.Finished))
            return;
        if (!isCurrent())
        {
            SetText(status, "原 daemon 连接已变化，请重新打开编辑器。");
            return;
        }

        string? alias = (host.SelectedItem as Choice)?.Value;
        var drafts = fields.Select(row =>
        {
            var draft = row.Read();
            return draft.Via == "" ? draft with { Via = null } : draft;
        }).ToArray();
        reading = true;
        RefreshStage();
        SetText(status, "正在核对主机、跳板和现有隧道…");
        try
        {
            var snapshot = await source.ReadTunnelBatch(instance, lifetime.Token);
            if (closed) return;
            if (!isCurrent()) throw new DaemonInstanceChangedException();
            if (model.Preview(alias, drafts, snapshot))
                foreach (var row in model.Plan) displayed[row.Id] = row;
            SetText(status, model.Error ?? "核对每条规则后确认创建。");
        }
        catch (Exception error)
        {
            if (!closed) SetText(status, $"无法生成预览 · {error.Message}");
        }
        finally
        {
            reading = false;
            if (!closed) RefreshStage(updateStatus: false);
        }
    }

    private async Task Run()
    {
        if (closed || reading || model.Stage != TunnelBatchStage.Reviewing) return;
        int run = ++runSequence;
        listening = [];
        await model.Run(expected => source.ReadTunnelBatch(expected, lifetime.Token),
            (expected, row) => source.AddForward(row.Request, row.Via, CancellationToken.None, expected),
            () => RefreshStage(), isCurrent);
        if (closed || !isCurrent() || instance is not { } confirmedInstance) return;
        refreshTunnels();
        if (!model.Receipts.Values.Any(receipt => receipt.Outcome == TunnelBatchOutcome.Created)) return;
        try
        {
            var statuses = await source.ReadTunnelBatchStatuses(confirmedInstance, lifetime.Token);
            if (closed || !isCurrent() || run != runSequence || model.Stage != TunnelBatchStage.Finished) return;
            listening = statuses;
            RefreshStage(updateStatus: false);
        }
        catch (Exception) { }
    }

    private void Cancel()
    {
        model.Cancel();
        RefreshStage();
    }

    private void RefreshStage(bool updateStatus = true)
    {
        if (closed) return;
        bool editing = model.Stage == TunnelBatchStage.Editing;
        bool reviewing = model.Stage == TunnelBatchStage.Reviewing;
        bool running = model.Stage == TunnelBatchStage.Running;
        bool finished = model.Stage == TunnelBatchStage.Finished;
        bool eligible = instance != null && hosts.Length > 0 && !reading;
        editor.Visibility = editing ? Visibility.Visible : Visibility.Collapsed;
        results.Visibility = editing ? Visibility.Collapsed : Visibility.Visible;
        host.IsEnabled = eligible;
        append.IsEnabled = eligible;
        foreach (var row in fields)
        {
            row.Direction.IsEnabled = row.Bind.IsEnabled = row.Target.IsEnabled = row.Port.IsEnabled = row.Via.IsEnabled = eligible;
            row.Remove.IsEnabled = eligible && fields.Count > 1;
        }
        Show(preview, editing, eligible);
        Show(back, reviewing);
        back.Content = model.Receipts.Count == 0 ? "返回编辑" : "返回回执";
        Show(confirm, reviewing);
        confirm.Content = $"确认创建 {model.Plan.Count} 条规则";
        Show(cancel, running, !model.CancelRequested);
        Show(approvals, running);
        Show(retry, finished && model.CanRetry, eligible);
        Show(done, !running);
        done.Content = finished ? "完成" : "关闭";
        progress.Visibility = running ? Visibility.Visible : Visibility.Collapsed;
        progress.Maximum = Math.Max(1, model.Plan.Count);
        progress.Value = model.Completed;
        if (!editing) RenderResults(reviewing);
        if (!updateStatus) return;
        string message = model.Stage switch
        {
            TunnelBatchStage.Editing => "预览会读取最新隧道。确认后逐条创建并启动转发。",
            TunnelBatchStage.Reviewing => "核对每条规则后确认创建。",
            TunnelBatchStage.Running when model.CancelRequested => "正在等待当前规则回执。剩余规则将停止发送。",
            TunnelBatchStage.Running => $"已处理 {model.Completed} / {model.Plan.Count} 条。需要审批时可在主窗口处理。",
            _ => $"已创建 {Count(TunnelBatchOutcome.Created)} 条 · 失败 {Count(TunnelBatchOutcome.Failed)} 条 · " +
                 $"待确认 {Count(TunnelBatchOutcome.Unknown)} 条 · 未发送 {Count(TunnelBatchOutcome.Unsent)} 条"
        };
        SetText(status, model.Error == null ? message : $"{message}\n{model.Error}");

        int Count(TunnelBatchOutcome outcome) => model.Receipts.Values.Count(receipt => receipt.Outcome == outcome);
    }

    private void RenderResults(bool reviewing)
    {
        results.Children.Clear();
        var planned = model.Plan.Select(row => row.Id).ToHashSet();
        for (int index = 0; index < fields.Count; index++)
        {
            var item = fields[index];
            if (!displayed.TryGetValue(item.Id, out var row) || (reviewing && !planned.Contains(row.Id))) continue;
            var summary = Identify(new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true },
                $"TunnelBatchSummary{index + 1}");
            SetText(summary, $"规则 {index + 1} · {row.Summary}");
            results.Children.Add(summary);
            if (reviewing) continue;
            model.Receipts.TryGetValue(item.Id, out var receipt);
            string label = receipt?.Outcome switch
            {
                TunnelBatchOutcome.Sending => "正在创建",
                TunnelBatchOutcome.Created => "已创建",
                TunnelBatchOutcome.Failed => "明确失败",
                TunnelBatchOutcome.Unknown => "结果待确认",
                TunnelBatchOutcome.Unsent => "未发送",
                _ => "等待发送"
            };
            var result = Identify(new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true },
                $"TunnelBatchReceipt{index + 1}");
            var listener = listening.FirstOrDefault(status => status.Id == receipt?.RuleId && status.Listening);
            string livePort = listener?.EffectivePort is > 0 ? $" · 已核对监听端口 {listener.EffectivePort}" : "";
            SetText(result, receipt == null ? label : $"{label} · {receipt.Text}{livePort}");
            results.Children.Add(result);
        }
    }

    private static void Show(Control control, bool visible, bool enabled = true)
    {
        control.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        control.IsEnabled = visible && enabled;
    }

    private static void AddAt(Grid grid, FrameworkElement element, int row, int column)
    {
        Grid.SetRow(element, row);
        Grid.SetColumn(element, column);
        grid.Children.Add(element);
    }

    private static void SetText(TextBlock block, string text)
    {
        block.Text = text;
        AutomationProperties.SetHelpText(block, text);
    }

    private static T Identify<T>(T element, string id) where T : DependencyObject
    {
        AutomationProperties.SetAutomationId(element, id);
        return element;
    }

    private static Button ButtonFor(string text, string id) => Identify(new Button { Content = text }, id);
    private static TextBox Field(string id, string label, string value, string? placeholder = null) =>
        Identify(new TextBox { Header = label, Text = value, PlaceholderText = placeholder ?? "", MinWidth = 86 }, id);
}
