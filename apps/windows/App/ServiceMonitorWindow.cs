using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Graphics;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private ServiceMonitorWindow? serviceMonitorWindow;
    internal DaemonClient? ServiceMonitorSource => closed || exiting ? null : client;

    internal void ShowServiceMonitor(object sender, RoutedEventArgs e) => OpenServiceMonitor();

    public void OpenServiceMonitor() => OpenServiceMonitor("current");

    internal void OpenServiceMonitor(string section)
    {
        if (closed || exiting || closeDialog) return;
        if (serviceMonitorWindow == null)
        {
            var window = new ServiceMonitorWindow(this);
            serviceMonitorWindow = window;
            void OwnerClosed(object sender, WindowEventArgs args) => window.Close();
            Closed += OwnerClosed;
            window.Closed += (_, _) =>
            {
                Closed -= OwnerClosed;
                serviceMonitorWindow = null;
            };
        }
        serviceMonitorWindow.ShowSection(section);
        if (serviceMonitorWindow.AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } presenter)
            presenter.Restore();
        serviceMonitorWindow.Activate();
    }

    internal static Task<uint?> CopyMonitorSummary(string summary, Func<bool> current) =>
        PublishClipboardText(summary, current);
}

internal sealed partial class ServiceMonitorWindow : Window
{
    private sealed class Target(string? alias, string suffix)
    {
        internal string? Alias { get; } = alias;
        internal string Suffix { get; } = suffix;
        internal string Title => Alias ?? "本机 daemon";
        internal bool Selected { get; set; }
        internal string? RegistryRevision { get; set; }
        internal MonitorBinding? Binding { get; set; }
        internal MonitorRecord Record { get; } = new();
        internal TextBlock Status { get; } = Text("ServiceMonitorStatus" + suffix);
        internal TextBlock Process { get; } = Text("ServiceMonitorProcess" + suffix);
        internal TextBlock Diagnostics { get; } = Text("ServiceMonitorDiagnostics" + suffix);
        internal TextBlock Counters { get; } = Text("ServiceMonitorCounters" + suffix);
        internal Grid Summary { get; } = new() { ColumnSpacing = 6 };
        internal TextBlock[] Totals { get; } = Enumerable.Range(0, 4).Select(_ => new TextBlock
        {
            FontFamily = new FontFamily("Cascadia Mono"), FontSize = 16, TextWrapping = TextWrapping.Wrap
        }).ToArray();

        internal void BuildSummary()
        {
            if (Summary.Children.Count != 0) return;
            string[] captions = ["请求", "执行", "审批", "拦截"];
            for (int i = 0; i < captions.Length; i++)
            {
                Summary.ColumnDefinitions.Add(new());
                var stack = new StackPanel { Spacing = 2 };
                stack.Children.Add(new TextBlock { Text = captions[i], FontSize = 12, Foreground = UiTheme.Text2Brush });
                stack.Children.Add(Totals[i]);
                var tile = UiTheme.Card(stack, new Thickness(8, 6, 8, 6));
                Grid.SetColumn(tile, i);
                Summary.Children.Add(tile);
            }
        }
        internal TextBlock Trend { get; } = Text("ServiceMonitorTrend" + suffix);
        internal Canvas Graph { get; } = Id(new Canvas { Height = 105, Width = ChartWidth }, "ServiceMonitorGraph" + suffix);
        internal TextBlock Axis { get; } = Text("ServiceMonitorAxis" + suffix);
        internal TextBox Details { get; } = Id(new TextBox
        {
            IsReadOnly = true, AcceptsReturn = true, MaxHeight = 180,
            FontFamily = new FontFamily("Consolas"), Header = "时段明细（UTC）"
        }, "ServiceMonitorDetails" + suffix);
    }

    private const int ChartWidth = 474;
    private const int ChartSlots = 48;
    private static readonly TimeSpan Interval = TimeSpan.FromSeconds(15);
    private readonly MainWindow owner;
    private readonly Grid root = Id(new Grid { Padding = new Thickness(14), ColumnSpacing = 14 }, "ServiceMonitorRoot");
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromSeconds(1) };
    private readonly Button refresh = Button("刷新指标", "ServiceMonitorRefresh");
    private readonly Button reload = Button("刷新服务列表", "ServiceMonitorReloadServices");
    private readonly Button copy = Button("复制摘要", "ServiceMonitorCopy");
    private readonly Button export = Button("导出摘要…", "ServiceMonitorExport");
    private readonly CheckBox automatic = Id(new CheckBox { Content = "自动刷新", IsChecked = true }, "ServiceMonitorAutoRefresh");
    private readonly ComboBox section = MonitorSections();
    private readonly ComboBox period = Choice("时间窗口", "ServiceMonitorPeriod", ["过去 24 小时", "过去 7 天", "过去 30 天", "全部留存记录"]);
    private readonly ComboBox granularity = Choice("粒度", "ServiceMonitorGranularity", ["按小时（UTC）", "按天（UTC）"]);
    private readonly StackPanel selectors = new() { Spacing = 5 };
    private readonly StackPanel cards = new() { Spacing = 12 };
    private readonly TextBlock registryStatus = Text("ServiceMonitorRegistryStatus");
    private readonly TextBlock operation = Text("ServiceMonitorOperation");
    private readonly ScrollViewer cardScroll;
    private readonly StackPanel trendControls;
    private readonly ScrollViewer comparisonSelectors;
    private readonly TextBlock comparisonTitle;
    private readonly Target local = new(null, "Local") { Selected = true };
    private readonly Dictionary<string, Target> remotes = new(StringComparer.Ordinal);
    private readonly MonitorRefreshScope scope = new();
    private readonly MonitorRefreshScope summaryScope = new();
    private MonitorRegistry? registry;
    private CancellationTokenSource? reading, loadingRegistry;
    private DateTimeOffset refreshAfter;
    private DaemonClient? lastSource;
    private bool visible, closed, loadedRegistry, exporting, paintingSelectors;
    private int nextRemoteId;

    internal ServiceMonitorWindow(MainWindow owner)
    {
        this.owner = owner;
        Title = "服务监控 — Agent2SSH";
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 730;
            presenter.PreferredMinimumHeight = 450;
        }
        var work = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(1090, work.Width), Math.Min(730, work.Height)));
        root.ColumnDefinitions.Add(new() { Width = new GridLength(178) });
        root.ColumnDefinitions.Add(new());
        var sidebar = new Grid { RowSpacing = 8 };
        sidebar.RowDefinitions.Add(new() { Height = GridLength.Auto });
        sidebar.RowDefinitions.Add(new() { Height = GridLength.Auto });
        sidebar.RowDefinitions.Add(new() { Height = GridLength.Auto });
        sidebar.RowDefinitions.Add(new());
        comparisonTitle = new TextBlock { Text = "对比服务", FontSize = 18, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
        Row(sidebar, comparisonTitle, 0);
        Row(sidebar, reload, 1);
        Row(sidebar, registryStatus, 2);
        comparisonSelectors = new ScrollViewer { Content = selectors };
        Row(sidebar, comparisonSelectors, 3);
        root.Children.Add(UiTheme.Card(sidebar, new Thickness(10, 12, 10, 12)));

        var content = new Grid { RowSpacing = 9 };
        foreach (var height in new[] { GridLength.Auto, GridLength.Auto, GridLength.Auto, new GridLength(1, GridUnitType.Star) })
            content.RowDefinitions.Add(new() { Height = height });
        Row(content, Horizontal(section, refresh, automatic, copy, export), 0);
        trendControls = Horizontal(period, granularity);
        Row(content, trendControls, 1);
        Row(content, operation, 2);
        cardScroll = Id(new ScrollViewer { Content = cards, HorizontalContentAlignment = HorizontalAlignment.Stretch },
            "ServiceMonitorCards");
        Row(content, cardScroll, 3);
        Grid.SetColumn(content, 1);
        root.Children.Add(content);
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [refresh], quiet: [reload, copy]);
        UiTheme.ToolStatus(operation);

        SetupHealthPanels();
        refresh.Click += (_, _) => _ = Refresh();
        reload.Click += (_, _) => _ = ReloadRegistry();
        section.SelectionChanged += (_, _) =>
        {
            ResetHealthView(false);
            ChangeQuery();
            cardScroll.ChangeView(null, 0, null, true);
        };
        granularity.SelectionChanged += (_, _) => { summaryScope.Advance(); Paint(); };
        period.SelectionChanged += (_, _) => ChangeQuery();
        automatic.Checked += (_, _) => Tick();
        copy.Click += (_, _) => _ = SummaryToFileOrClipboard(false);
        export.Click += (_, _) => _ = SummaryToFileOrClipboard(true);
        timer.Tick += (_, _) => Tick();
        AppWindow.Changed += (_, _) => UpdateVisibility();
        Activated += (_, _) => UpdateVisibility();
        root.Loaded += (_, _) =>
        {
            root.XamlRoot.Changed += RootChanged;
            UpdateVisibility();
        };
        Closed += (_, _) =>
        {
            closed = true;
            if (root.XamlRoot != null) root.XamlRoot.Changed -= RootChanged;
            UpdateVisibility();
        };
        PaintSelectors();
        Paint();
    }

    private MonitorPeriod Period => (MonitorPeriod)period.SelectedIndex;
    private MonitorGranularity Granularity => (MonitorGranularity)granularity.SelectedIndex;
    private bool ShowingTrend => section.SelectedIndex == 1;
    private IEnumerable<Target> AllTargets => new[] { local }.Concat(remotes.Values);
    private IEnumerable<Target> Selected => AllTargets.Where(target => target.Selected);

    internal void ShowSection(string value) => section.SelectedIndex = value switch
    {
        "trend" => 1, "snapshot" => 2, "diagnostics" => 3, _ => 0
    };

    private void RootChanged(XamlRoot sender, XamlRootChangedEventArgs args) => UpdateVisibility();

    private bool IsVisible => !closed && root.XamlRoot?.IsHostVisible == true && AppWindow.IsVisible &&
        AppWindow.Presenter is not OverlappedPresenter { State: OverlappedPresenterState.Minimized };

    private void UpdateVisibility()
    {
        var nowVisible = IsVisible;
        if (visible == nowVisible) return;
        visible = nowVisible;
        summaryScope.Advance();
        if (visible)
        {
            timer.Start();
            if (!loadedRegistry) _ = ReloadRegistry();
            else _ = Refresh();
        }
        else
        {
            timer.Stop();
            CancelRead();
            ResetHealthView(false);
            var load = loadingRegistry;
            loadingRegistry = null;
            load?.Cancel();
        }
    }

    private void Tick()
    {
        if (!IsVisible) { UpdateVisibility(); return; }
        PaintStatus();
        if (ShowingSnapshot)
        {
            TickHealthPanel();
            return;
        }
        if (automatic.IsChecked == true &&
            (DateTimeOffset.UtcNow >= refreshAfter || lastSource != owner.ServiceMonitorSource))
            _ = Refresh();
    }

    private void CancelRead()
    {
        scope.Advance();
        var prior = reading;
        reading = null;
        prior?.Cancel();
    }

    private void ChangeQuery()
    {
        summaryScope.Advance();
        CancelRead();
        Paint();
        _ = Refresh();
    }

    private async Task ReloadRegistry()
    {
        if (!IsVisible || loadingRegistry != null) return;
        CancelRead();
        StopHealthRead();
        using var attempt = new CancellationTokenSource();
        loadingRegistry = attempt;
        PaintStatus();
        SetText(registryStatus, "正在读取登记…");
        try
        {
            var next = await DaemonClient.ReadMonitorRegistry(attempt.Token);
            if (attempt != loadingRegistry || !IsVisible) return;
            loadedRegistry = true;
            bool changed = registry != null && registry.Revision != next.Revision;
            registry = next;
            var aliases = next.Entries.Select(entry => entry.Alias).ToHashSet(StringComparer.Ordinal);
            foreach (var removed in remotes.Values.Where(target => !target.Selected && !aliases.Contains(target.Alias!)).ToArray())
                remotes.Remove(removed.Alias!);
            foreach (var entry in next.Entries)
                if (!remotes.ContainsKey(entry.Alias)) remotes.Add(entry.Alias, new(entry.Alias, $"Remote{nextRemoteId++}"));
            if (changed)
            {
                summaryScope.Advance();
                foreach (var target in Selected.Where(target => target.Alias != null))
                    target.Record.Apply(new(null, MonitorIssue.Changed));
            }
            SetText(registryStatus, changed ? "登记已变化，请重新选择远程服务" :
                next.Entries.Length == 0 ? "暂无已登记远程服务" : $"已登记 {next.Entries.Length} 项");
            PaintSelectors();
            PaintHealthServices(changed);
        }
        catch (Exception error) when (!attempt.IsCancellationRequested)
        {
            if (attempt == loadingRegistry && IsVisible)
                SetText(registryStatus, DaemonClient.MonitorFailure(error).Message());
        }
        catch (Exception) when (attempt.IsCancellationRequested) { }
        finally
        {
            if (attempt == loadingRegistry)
            {
                loadingRegistry = null;
                Paint();
                _ = Refresh();
            }
        }
    }

    private async Task Refresh()
    {
        if (ShowingSnapshot)
        {
            await ReadHealthPanel();
            return;
        }
        if (!IsVisible || reading != null || loadingRegistry != null) return;
        var targets = Selected.Where(target => target.Alias == null || target.Record.Issue != MonitorIssue.Changed).ToArray();
        if (targets.Length == 0) return;
        var source = lastSource = owner.ServiceMonitorSource;
        var window = Period;
        var generation = scope.Advance();
        using var attempt = new CancellationTokenSource();
        reading = attempt;
        var ct = attempt.Token;
        PaintStatus();
        bool Current() => IsVisible && scope.IsCurrent(generation) && owner.ServiceMonitorSource == source;
        try
        {
            if (source == null) throw new MonitorReadException(MonitorIssue.Offline);
            var before = await source.ReadLocalMonitorHealth(ct);
            await Task.WhenAll(targets.Select(async target =>
            {
                var result = target.Alias is { } alias
                    ? await source.ReadRemoteMonitor(before, alias, target.RegistryRevision!, target.Binding, window, ct)
                    : new(null, await source.ReadLocalMonitor(before, window, ct));
                if (!Current()) return;
                target.Binding = result.Binding;
                target.Record.Apply(result.Sample);
                PaintData();
            }));
        }
        catch (Exception error) when (!ct.IsCancellationRequested)
        {
            if (Current())
            {
                var issue = DaemonClient.MonitorFailure(error);
                foreach (var target in targets)
                    target.Record.Apply(new(null, target.Alias != null && target.Binding == null && issue == MonitorIssue.Changed
                        ? MonitorIssue.Offline : issue));
            }
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
        finally
        {
            if (reading == attempt)
            {
                reading = null;
                refreshAfter = DateTimeOffset.UtcNow + Interval;
                if (IsVisible) PaintData();
            }
        }
    }

    private void PaintSelectors()
    {
        paintingSelectors = true;
        selectors.Children.Clear();
        foreach (var target in AllTargets)
        {
            bool registered = target.Alias == null || registry?.Entries.Any(entry => entry.Alias == target.Alias) == true;
            var check = Id(new CheckBox { Content = target.Title + (registered ? "" : "（已移除）"),
                IsChecked = target.Selected, IsEnabled = registered || target.Selected }, "ServiceMonitorSelect" + target.Suffix);
            check.Checked += (_, _) => Select(true);
            check.Unchecked += (_, _) => Select(false);
            selectors.Children.Add(check);
            void Select(bool selected)
            {
                if (paintingSelectors) return;
                target.Selected = selected;
                target.RegistryRevision = target.Alias == null ? null : registry?.Revision;
                target.Binding = null;
                target.Record.ClearSelection();
                if (!registered && !selected) check.IsEnabled = false;
                ChangeQuery();
            }
        }
        paintingSelectors = false;
    }

    private void Paint()
    {
        trendControls.Visibility = ShowingTrend ? Visibility.Visible : Visibility.Collapsed;
        comparisonTitle.Visibility = comparisonSelectors.Visibility = refresh.Visibility =
            ShowingSnapshot ? Visibility.Collapsed : Visibility.Visible;
        copy.Visibility = export.Visibility = ShowingSnapshot || ShowingDiagnostics ? Visibility.Collapsed : Visibility.Visible;
        cards.Children.Remove(healthPanel);
        cards.Children.Remove(doctorPanel);
        foreach (var body in cards.Children.OfType<StackPanel>()) body.Children.Clear();
        cards.Children.Clear();
        if (ShowingSnapshot)
        {
            cards.Children.Add(healthPanel);
            PaintHealthStatus();
            return;
        }
        if (ShowingDiagnostics) cards.Children.Add(doctorPanel);
        foreach (var target in Selected)
        {
            var body = new StackPanel { Spacing = 7, Padding = new Thickness(11, 5, 11, 10) };
            body.Children.Add(new TextBlock { Text = target.Title, FontSize = 17,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
            body.Children.Add(target.Status);
            if (ShowingTrend)
            {
                body.Children.Add(target.Trend);
                body.Children.Add(target.Graph);
                body.Children.Add(target.Axis);
                body.Children.Add(target.Details);
            }
            else if (ShowingDiagnostics)
            {
                body.Children.Add(target.Process);
                body.Children.Add(target.Diagnostics);
            }
            else
            {
                body.Children.Add(target.Process);
                target.BuildSummary();
                body.Children.Add(target.Summary);
                body.Children.Add(target.Counters);
            }
            cards.Children.Add(body);
        }
        PaintData();
    }

    private void PaintData()
    {
        PaintStatus();
        var trendData = Selected.ToDictionary(target => target, target =>
            target.Record.TrendFor(Period)?.Value?.Buckets(Granularity) ?? []);
        var buckets = trendData.Values.SelectMany(rows => rows).ToArray();
        double slotHours = Granularity == MonitorGranularity.Hourly ? 1 : 24;
        var end = buckets.Length == 0 ? DateTimeOffset.UtcNow : buckets.Max(bucket => bucket.Start);
        var start = end.AddHours(-slotHours * (ChartSlots - 1));
        ulong maximum = buckets.Where(bucket => bucket.Start >= start).Select(bucket => bucket.Count).DefaultIfEmpty().Max();
        foreach (var target in Selected)
        {
            var sample = target.Record.Sample;
            SetText(target.Process, sample == null ? "等待进程样本" :
                $"版本 {sample.Process.Version} · PID {sample.Process.Pid} · 已运行 {Seconds(sample.Process.UptimeSecs)}\n" +
                $"配置目录 {Availability(sample.Process.ConfigDirAvailable)} · SSH {Availability(sample.Process.EmbeddedSshAvailable)} · " +
                $"密钥生成 {Availability(sample.Process.EmbeddedKeygenAvailable)}");
            if (sample?.Counters.Value is { } values)
            {
                target.Summary.Visibility = Visibility.Visible;
                SetText(target.Totals[0], values.RequestsTotal.ToString());
                SetText(target.Totals[1], values.ExecTotal.ToString());
                SetText(target.Totals[2], values.ApprovalsTotal.ToString());
                SetText(target.Totals[3], values.ExecBlockedTotal.ToString());
                var text = CounterText(values);
                SetText(target.Counters, text[(text.IndexOf('\n') + 1)..]);
                AutomationProperties.SetName(target.Counters, text);
            }
            else
            {
                target.Summary.Visibility = Visibility.Collapsed;
                SetText(target.Counters, sample?.Counters.Issue?.Message() ?? "等待计数样本");
            }
            if (ShowingDiagnostics)
            {
                var trend = target.Record.TrendFor(Period);
                SetText(target.Diagnostics, sample == null ? "等待服务诊断" :
                    $"健康端点 {Availability(sample.Process.Ok)} · 运行指标 {sample.Counters.Issue?.Message() ?? "可用"} · " +
                    $"指标趋势 {trend?.Issue?.Message() ?? (trend?.Value == null ? "未报告" : "可用")}");
            }
            if (ShowingTrend) PaintTrend(target, trendData[target], start, end, slotHours, maximum);
        }
    }

    private void PaintStatus()
    {
        if (ShowingSnapshot)
        {
            reload.IsEnabled = loadingRegistry == null;
            SetText(operation, "");
            return;
        }
        bool selected = Selected.Any();
        reload.IsEnabled = loadingRegistry == null;
        refresh.IsEnabled = selected && reading == null && loadingRegistry == null;
        copy.IsEnabled = export.IsEnabled = selected && !exporting;
        var now = DateTimeOffset.UtcNow;
        foreach (var target in Selected)
        {
            var record = target.Record;
            var sample = record.Sample;
            string state = record.Issue?.Message() ?? (sample != null ? "进程在线" : "尚无监控样本");
            if (sample != null) state += $" · {(record.IsStale(now) ? "过期快照" : "采样时间")} {Timestamp(sample.CapturedAt)}";
            if (record.ResetAt is { } reset) state += $" · 检测到计数重置 {Timestamp(reset)}";
            SetText(target.Status, state);
        }
        if (reading != null) SetText(operation, "正在读取指标…");
        else if (!selected) SetText(operation, "请选择要监控的服务");
        else if (operation.Text is "正在读取指标…" or "请选择要监控的服务") SetText(operation, "");
    }

    private void PaintTrend(Target target, MonitorBucket[] buckets, DateTimeOffset start, DateTimeOffset end,
        double slotHours, ulong maximum)
    {
        var trend = target.Record.TrendFor(Period);
        var value = trend?.Value;
        var graph = target.Graph;
        graph.Children.Clear();
        SetText(target.Trend, value == null ? trend?.Issue?.Message() ?? "等待所选时间窗口的趋势样本" :
            value.TotalExecutions == 0 && buckets.Length == 0 ? "此时间窗口没有执行样本" :
            $"执行 {value.TotalExecutions} · 成功 {value.SuccessCount} · 失败 {value.FailureCount} · 拦截 {value.BlockedCount}\n" +
            $"失败率 {value.FailureRate * 100:0.##}% · 平均 {value.AvgDurationMs:0.##} ms · " +
            $"风险 低 {value.RiskDistribution.Low} / 中 {value.RiskDistribution.Medium} / 高 {value.RiskDistribution.High} / 拦截 {value.RiskDistribution.Blocked}");
        graph.Visibility = target.Axis.Visibility = target.Details.Visibility =
            buckets.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (buckets.Length == 0) { target.Details.Text = ""; return; }
        SetText(target.Axis, $"{start:MM-dd HH:mm} — {end:MM-dd HH:mm} UTC · 每格 {slotHours:0} 小时 · 纵轴 0–{maximum} 次\n" +
            "蓝色为执行量，橙色为其中的失败量。图中显示最近 48 格，下方保留全部明细。");
        AutomationProperties.SetHelpText(graph, target.Axis.Text);
        target.Details.Text = "时段起点               执行      失败\n" + string.Join('\n', buckets.Select(bucket =>
            $"{bucket.Start:yyyy-MM-dd HH:mm}  {bucket.Count,8}  {bucket.Failures,8}"));
        if (maximum == 0) return;
        const double width = (double)ChartWidth / ChartSlots;
        var totalFill = new SolidColorBrush(Colors.DodgerBlue);
        var failedFill = new SolidColorBrush(Colors.DarkOrange);
        foreach (var bucket in buckets.Where(bucket => bucket.Start >= start))
        {
            double left = Math.Round((bucket.Start - start).TotalHours / slotHours) * width;
            Bar(bucket.Count, totalFill);
            Bar(bucket.Failures, failedFill);
            void Bar(ulong count, Brush fill)
            {
                if (count == 0) return;
                double height = Math.Max(2, graph.Height * ((double)count / maximum));
                var bar = new Rectangle { Width = width - 1, Height = height, Fill = fill };
                Canvas.SetLeft(bar, left);
                Canvas.SetTop(bar, graph.Height - height);
                graph.Children.Add(bar);
            }
        }
    }

    private async Task SummaryToFileOrClipboard(bool save)
    {
        if (exporting || !IsVisible) return;
        exporting = true;
        long generation = summaryScope.Advance();
        bool Current() => IsVisible && summaryScope.IsCurrent(generation);
        PaintStatus();
        try
        {
            var json = ServiceMonitorModel.Export(Selected.Select(target => (target.Alias == null, target.Record)),
                Period, Granularity, DateTimeOffset.UtcNow);
            if (save)
            {
                var picker = new Microsoft.Windows.Storage.Pickers.FileSavePicker(AppWindow.Id)
                    { SuggestedFileName = $"agent2ssh-monitor-{DateTime.Now:yyyyMMdd-HHmmss}.json" };
                picker.FileTypeChoices.Add("JSON", [".json"]);
                var picked = await picker.PickSaveFileAsync();
                if (picked == null || !Current()) return;
                await File.WriteAllTextAsync(picked.Path, json);
                if (Current()) SetText(operation, "已导出脱敏摘要");
            }
            else if (await MainWindow.CopyMonitorSummary(json, Current) != null)
                SetText(operation, "已复制脱敏摘要");
            else if (Current())
                SetText(operation, "剪贴板暂不可用");
        }
        catch (Exception)
        {
            if (Current()) SetText(operation, save ? "无法写入摘要" : "无法复制摘要");
        }
        finally
        {
            exporting = false;
            if (IsVisible) PaintStatus();
        }
    }

    private static string CounterText(MonitorCounters values)
    {
        var average = values.AverageDurationMs is { } ms ? $"{ms:0.##} ms" : "无执行样本";
        return $"请求 {values.RequestsTotal} · 执行 {values.ExecTotal} · 审批 {values.ApprovalsTotal} · 拦截 {values.ExecBlockedTotal}\n" +
            $"累计耗时 {values.ExecTotalDurationMs} ms · 平均 {average}\n" +
            (values.SshAutoReuse is { } ssh
                ? $"SSH 建连 {ssh.Established} · 复用通道 {ssh.ReusedChannels} · 并入 {ssh.Joined} · 回退 {ssh.Fallbacks} · 空闲回收 {ssh.IdleReaped}\n" +
                  $"建连耗时 {ssh.ConnectMs} ms · 等待耗时 {ssh.WaitMs} ms"
                : "当前版本未提供 SSH 复用指标");
    }

    private static string Timestamp(DateTimeOffset time) => $"{time.UtcDateTime:yyyy-MM-dd HH:mm:ss} UTC";
    private static string Availability(bool? value) => value == true ? "可用" : value == false ? "不可用" : "未报告";
    private static string Seconds(ulong? value) => value is { } seconds ? $"{seconds} s" : "未报告";
    private static T Id<T>(T control, string id) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(control, id);
        return control;
    }

    private static TextBlock Text(string id) => Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, id);
    private static Button Button(string label, string id) => Id(new Button { Content = label }, id);
    private static void SetText(TextBlock label, string value)
    {
        if (label.Text == value) return;
        label.Text = value;
        AutomationProperties.SetName(label, value);
    }

    private static ComboBox Choice(string label, string id, string[] labels)
    {
        var control = Id(new ComboBox { ItemsSource = labels, SelectedIndex = 0 }, id);
        AutomationProperties.SetName(control, label);
        return control;
    }

    private static StackPanel Horizontal(params UIElement[] elements)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 7 };
        foreach (var element in elements) row.Children.Add(element);
        return row;
    }

    private static void Row(Grid grid, FrameworkElement child, int index)
    {
        Grid.SetRow(child, index);
        grid.Children.Add(child);
    }
}
