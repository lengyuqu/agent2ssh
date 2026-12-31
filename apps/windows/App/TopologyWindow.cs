using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using Windows.Graphics;
using Windows.UI;

namespace Agent2SSHNative;

internal sealed class TopologyWindow : Window
{
    private readonly MainWindow owner;
    private readonly DispatcherTimer clock = new() { Interval = TimeSpan.FromSeconds(5) };
    private readonly CancellationTokenSource lifetime = new();
    private CancellationTokenSource? refresh;
    private CancellationTokenSource? relatedNavigation;
    private DaemonClient? readingSource;
    private TopologySnapshot? snapshot;
    private TopologyGraph graph => snapshot?.Graph ?? TopologyGraph.Empty;
    private TopologyLayout layout = TopologyModel.Layout(TopologyGraph.Empty);
    private TopologyNode[] drawn = [];
    private TopologyEdge[] drawnEdges = [];
    private TopologyId? selected;
    private TopologyHostBinding? binding;
    private bool ready, closed, online, updatingNodes, pending, followFit = true;
    private Pointer? drag;
    private Point dragStart;
    private double dragX, dragY;
    private readonly Dictionary<TopologyId, ToggleButton> graphButtons = new();

    private readonly TextBox search = Identified(new TextBox { PlaceholderText = "搜索节点、地址或关系", MinWidth = 100 },
        "TopologySearch", "搜索拓扑");
    private readonly ComboBox kind = Identified(new ComboBox { MinWidth = 116 }, "TopologyKind", "节点类型");
    private readonly ComboBox state = Identified(new ComboBox { MinWidth = 150 }, "TopologyState", "运行状态");
    private readonly ListView nodes = Identified(new ListView { SelectionMode = ListViewSelectionMode.Single },
        "TopologyNodes", "拓扑节点");
    private readonly Canvas surface = new() { Background = new SolidColorBrush(Colors.Transparent) };
    private readonly ScrollViewer viewport = Identified(new ScrollViewer
    {
        HorizontalScrollMode = ScrollMode.Enabled, VerticalScrollMode = ScrollMode.Enabled,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        ZoomMode = ZoomMode.Enabled, MinZoomFactor = 0.1f, MaxZoomFactor = 2.5f
    }, "TopologyGraph", "拓扑关系图");
    private readonly TextBlock status = Identified(new TextBlock { TextWrapping = TextWrapping.Wrap }, "TopologyStatus");
    private readonly TextBlock details = Identified(new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true },
        "TopologyDetails");
    private readonly TextBlock actionStatus = Identified(new TextBlock { TextWrapping = TextWrapping.Wrap },
        "TopologyActionStatus");
    private readonly Button locate = MakeButton("定位主机", "TopologyLocateHost");
    private readonly Button prefill = MakeButton("预填执行", "TopologyPrefillExecution");
    private readonly Button terminal = MakeButton("打开终端", "TopologyOpenTerminal");
    private readonly Button activity = MakeButton("打开活动", "TopologyOpenActivity");
    private readonly Button proxyManagement = MakeButton("打开代理管理", "TopologyOpenProxyManagement");
    private readonly Button relatedTunnels = MakeButton("查看相关隧道", "TopologyOpenRelatedTunnels");
    private readonly Button refreshButton = MakeButton("刷新", "TopologyRefresh");
    private readonly Grid graphArea = new() { RowSpacing = 4, ColumnSpacing = 8 };
    private readonly TextBlock zoomLabel = Identified(new TextBlock
    {
        Text = "100%", VerticalAlignment = VerticalAlignment.Center, MinWidth = 39
    }, "TopologyZoomLevel");

    internal TopologyWindow(MainWindow owner)
    {
        this.owner = owner;
        Title = "连接拓扑 · Agent2SSH";
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 510;
            presenter.PreferredMinimumHeight = 460;
        }
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(1120, area.Width), Math.Min(730, area.Height)));

        var root = Identified(new Grid { Padding = new Thickness(14), RowSpacing = 8 }, "TopologyRoot");
        foreach (var size in new[] { GridLength.Auto, GridLength.Auto, GridLength.Auto, new GridLength(1, GridUnitType.Star),
                     GridLength.Auto, GridLength.Auto, GridLength.Auto, GridLength.Auto })
            root.RowDefinitions.Add(new RowDefinition { Height = size });
        var query = new Grid { ColumnSpacing = 8 };
        query.ColumnDefinitions.Add(new ColumnDefinition());
        query.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        query.Children.Add(search);
        Grid.SetColumn(refreshButton, 1);
        query.Children.Add(refreshButton);
        AddRow(root, 0, query);
        AddRow(root, 1, status);

        kind.ItemsSource = new[] { "全部类型" }.Concat(Enum.GetValues<TopologyKind>().Select(TopologyModel.Title)).ToArray();
        state.ItemsSource = new[] { "全部状态" }.Concat(Enum.GetValues<TopologyState>().Select(TopologyModel.Title)).ToArray();
        state.MaxWidth = 160;
        nodes.ItemTemplate = (DataTemplate)Application.Current.Resources["TopologyListTemplate"];
        kind.SelectedIndex = state.SelectedIndex = 0;
        var zoomIn = MakeButton("+", "TopologyZoomIn", "放大");
        var zoomOut = MakeButton("−", "TopologyZoomOut", "缩小");
        var fit = MakeButton("适应", "TopologyFit");
        var reset = MakeButton("重置", "TopologyReset");
        AddRow(root, 2, Horizontal(kind, state, zoomOut, zoomIn, zoomLabel, fit, reset));

        viewport.Content = surface;
        viewport.IsTabStop = true;
        AutomationProperties.SetHelpText(viewport, "拖动空白处，或使用方向键与滚动条平移图面。");
        graphArea.Children.Add(nodes);
        graphArea.Children.Add(viewport);
        AddRow(root, 3, graphArea);
        AddRow(root, 4, Legend());
        var detailScroll = new ScrollViewer
        {
            Content = details, MaxHeight = 112, VerticalScrollBarVisibility = ScrollBarVisibility.Auto
        };
        AddRow(root, 5, detailScroll);
        AddRow(root, 6, Horizontal(locate, prefill, terminal, activity, proxyManagement, relatedTunnels));
        AddRow(root, 7, actionStatus);
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(actionStatus, AutomationLiveSetting.Polite);
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [terminal], quiet: [refreshButton]);
        UiTheme.ToolStatus(status);
        UiTheme.ToolLists(nodes);
        details.Text = "选择一个节点查看配置关系与运行状态。";
        status.Text = "正在读取连接拓扑…";
        UpdateActionButtons();

        root.SizeChanged += (_, e) =>
        {
            detailScroll.MaxHeight = Math.Clamp(e.NewSize.Height - 370, 50, 112);
            Reflow(e.NewSize.Width);
        };
        viewport.SizeChanged += (_, _) => { if (followFit) Fit(); };
        surface.SizeChanged += (_, _) => { if (followFit) Fit(); };
        viewport.ViewChanged += (_, _) => zoomLabel.Text = $"{viewport.ZoomFactor:P0}";
        search.TextChanged += (_, _) => RenderGraph();
        kind.SelectionChanged += (_, _) => RenderGraph();
        state.SelectionChanged += (_, _) => RenderGraph();
        nodes.ContainerContentChanging += (_, e) =>
        {
            if (!e.InRecycleQueue && e.Item is TopologyNode node)
            {
                AutomationProperties.SetAutomationId(e.ItemContainer, $"TopologyRow-{node.Id}");
                AutomationProperties.SetName(e.ItemContainer, node.Display);
                ToolTipService.SetToolTip(e.ItemContainer, node.Display);
            }
        };
        nodes.SelectionChanged += (_, _) =>
        {
            if (!updatingNodes) Select((nodes.SelectedItem as TopologyNode)?.Id);
        };
        refreshButton.Click += async (_, _) => await Refresh(supersedeNavigation: true);
        zoomIn.Click += (_, _) => ZoomBy(1.25f);
        zoomOut.Click += (_, _) => ZoomBy(0.8f);
        fit.Click += (_, _) => { followFit = fitWholeGraph = true; Fit(); };
        reset.Click += (_, _) =>
        {
            followFit = false;
            viewport.ChangeView(0, 0, 1, true);
        };
        surface.PointerPressed += StartPan;
        surface.PointerMoved += Pan;
        surface.PointerReleased += (_, e) => surface.ReleasePointerCapture(e.Pointer);
        surface.PointerCaptureLost += (_, _) => drag = null;
        locate.Click += async (_, _) => await Act(TopologyAction.Locate);
        prefill.Click += async (_, _) => await Act(TopologyAction.Prefill);
        terminal.Click += async (_, _) => await Act(TopologyAction.Terminal);
        activity.Click += async (_, _) => await Navigate(TopologyKind.Daemon);
        proxyManagement.Click += async (_, _) => await Navigate(TopologyKind.Proxy);
        relatedTunnels.Click += async (_, _) => await Navigate(TopologyKind.Endpoint);
        clock.Tick += async (_, _) => await Refresh();
        clock.Start();
        Closed += (_, _) =>
        {
            closed = true;
            clock.Stop();
            lifetime.Cancel();
            lifetime.Dispose();
        };
        ready = true;
        Reflow(1120);
    }

    private static T Identified<T>(T control, string id, string? name = null) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(control, id);
        if (name != null) AutomationProperties.SetName(control, name);
        return control;
    }

    private static Button MakeButton(string text, string id, string? name = null) =>
        Identified(new Button { Content = text, Padding = new Thickness(8, 5, 8, 5) }, id, name);

    private static ActionRow Horizontal(params UIElement[] controls) => ActionRow.Create(controls);

    private static void AddRow(Grid grid, int row, FrameworkElement element)
    {
        Grid.SetRow(element, row);
        grid.Children.Add(element);
    }

    private bool? narrow;
    private bool fitWholeGraph;
    private void Reflow(double width)
    {
        bool compact = width < 720;
        if (narrow == compact) return;
        narrow = compact;
        kind.MinWidth = compact ? 104 : 116;
        state.MinWidth = compact ? 126 : 150;
        state.MaxWidth = compact ? 126 : 160;
        graphArea.ColumnDefinitions.Clear();
        graphArea.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(compact ? 158 : 230) });
        graphArea.ColumnDefinitions.Add(new ColumnDefinition());
        Grid.SetColumn(viewport, 1);
    }

    internal async Task Refresh(bool supersedeNavigation = false)
    {
        if (closed) return;
        if (supersedeNavigation) CancelRelatedNavigation("正在刷新拓扑，请核对节点后重试。");
        var source = owner.TopologySource;
        if (refresh != null)
        {
            if (!supersedeNavigation && readingSource == source) return;
            refresh.Cancel();
        }
        if (source == null)
        {
            MarkOffline("等待本地 daemon");
            return;
        }
        if (snapshot != null && snapshot.Source != source)
        {
            snapshot = null;
            Select(null);
            RenderGraph();
        }
        using var read = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        refresh = read;
        readingSource = source;
        if (snapshot == null) status.Text = "正在读取连接拓扑…";
        bool Current() => !closed && refresh == read && owner.TopologySource == source && !read.IsCancellationRequested;
        try
        {
            var next = await TopologySnapshot.Read(source, read.Token);
            if (!Current()) return;
            bool hostEdited = selected is { Kind: TopologyKind.Host } id && binding != null &&
                !binding.Matches(TopologyHostBinding.Capture(id.Key, next.Hosts, next.Proxies));
            bool instanceChanged = snapshot is { } previous && previous.Instance != next.Instance;
            bool relatedEdited = selected is { } node && CaptureRelated(node) is { } related &&
                !related.Matches(next.Instance, next.Proxies, next.Rules);
            snapshot = next;
            online = true;
            status.Text = $"实时快照 · {Timestamp(next.ReadAt)}" + (next.RuntimeNotes.Length == 0
                ? "" : $" · {string.Join(" · ", next.RuntimeNotes)}");
            if (instanceChanged || hostEdited || relatedEdited)
            {
                Select(null);
                actionStatus.Text = instanceChanged ? "本机 daemon 实例已变化，请重新选择节点。" :
                    hostEdited ? "选中主机的配置已变化，请重新选择。" :
                    "选中的节点或关联规则已变化，请重新选择。";
            }
            RenderGraph();
        }
        catch (Exception error)
        {
            if (!Current()) return;
            if (MainWindow.TopologyIdentityFailure(error))
            {
                Select(null);
                MarkOffline("原 daemon 实例或认证已失效");
            }
            else MarkOffline(SharedCoreModel.ErrorText(error));
        }
        finally
        {
            if (refresh == read)
            {
                refresh = null;
                readingSource = null;
            }
        }
    }

    private static string Timestamp(DateTimeOffset time) => time.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss");

    private void MarkOffline(string reason)
    {
        online = false;
        CancelRelatedNavigation($"拓扑已离线 · {reason}");
        status.Text = snapshot is { } last
            ? $"离线快照 · {Timestamp(last.ReadAt)} · {reason}"
            : $"拓扑暂不可用 · {reason}";
        PaintSelection();
    }

    private void RenderGraph()
    {
        if (!ready) return;
        TopologyKind? selectedKind = kind.SelectedIndex > 0 ? (TopologyKind)(kind.SelectedIndex - 1) : null;
        TopologyState? selectedState = state.SelectedIndex > 0 ? (TopologyState)(state.SelectedIndex - 1) : null;
        var shown = graph.Nodes.Where(node => node.Matches(search.Text, selectedKind, selectedState)).ToArray();
        var visible = shown.Select(node => node.Id).ToHashSet();
        var edges = graph.Edges.Where(edge => visible.Contains(edge.From) && visible.Contains(edge.To)).ToArray();
        if (selected is { } id && !visible.Contains(id)) Select(null);

        layout = TopologyModel.Layout(new TopologyGraph(shown, edges));
        bool repaint = drawn.Length != shown.Length || !drawn.Zip(shown).All(pair => SameNode(pair.First, pair.Second)) ||
            !drawnEdges.SequenceEqual(edges) || shown.Any(node => graphButtons.TryGetValue(node.Id, out var button) &&
                (Canvas.GetLeft(button) != layout.Positions[node.Id].X || Canvas.GetTop(button) != layout.Positions[node.Id].Y));
        surface.Width = layout.Width;
        surface.Height = layout.Height;
        if (repaint)
        {
            updatingNodes = true;
            nodes.ItemsSource = drawn = shown;
            drawnEdges = edges;
            nodes.SelectedItem = drawn.FirstOrDefault(node => node.Id == selected);
            updatingNodes = false;
            surface.Children.Clear();
            graphButtons.Clear();
            foreach (var edge in edges) DrawEdge(edge);
            foreach (var node in shown) DrawNode(node);
        }
        PaintSelection();
        if (followFit && repaint) Fit();
        else if (repaint) RevealSelection();
    }

    private static bool SameNode(TopologyNode left, TopologyNode right) =>
        left.Id == right.Id && left.Label == right.Label && left.Subtitle == right.Subtitle &&
        left.State == right.State && left.Facts.SequenceEqual(right.Facts) && left.Issues.SequenceEqual(right.Issues);

    private void Select(TopologyId? id)
    {
        if (selected != id)
        {
            actionStatus.Text = "";
            CancelRelatedNavigation("拓扑选择已变化，请在当前节点重新发起导航。");
            selected = id;
            binding = id is { Kind: TopologyKind.Host } host && snapshot is { } last
                ? TopologyHostBinding.Capture(host.Key, last.Hosts, last.Proxies) : null;
        }
        updatingNodes = true;
        nodes.SelectedItem = drawn.FirstOrDefault(node => node.Id == id);
        updatingNodes = false;
        PaintSelection();
        RevealSelection();
    }

    private void RevealSelection()
    {
        if (selected is not { } key) return;
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (closed || selected != key || !graphButtons.TryGetValue(key, out var button)) return;
            button.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
            if (nodes.SelectedItem is TopologyNode row && row.Id == key) nodes.ScrollIntoView(row);
        });
    }

    private void PaintSelection()
    {
        foreach (var pair in graphButtons) pair.Value.IsChecked = selected == pair.Key;
        string text = graph.Nodes.FirstOrDefault(node => node.Id == selected) is { } node
            ? graph.Describe(node)
            : snapshot != null && drawn.Length == 0 ? "没有匹配的节点。" : "选择一个节点查看配置关系与运行状态。";
        if (!online && snapshot != null && selected != null) text = "快照中的节点状态\n" + text;
        if (details.Text != text)
        {
            details.Text = text;
            AutomationProperties.SetName(details, text);
        }
        UpdateActionButtons();
    }

    private void UpdateActionButtons()
    {
        bool readyToAct = online && !pending && relatedNavigation == null && snapshot?.Source == owner.TopologySource;
        locate.IsEnabled = readyToAct && binding != null;
        prefill.IsEnabled = terminal.IsEnabled = locate.IsEnabled && binding?.Routable == true;
        activity.Visibility = selected is { Kind: TopologyKind.Daemon } ? Visibility.Visible : Visibility.Collapsed;
        proxyManagement.Visibility = selected is { Kind: TopologyKind.Proxy } ? Visibility.Visible : Visibility.Collapsed;
        relatedTunnels.Visibility = selected is { Kind: TopologyKind.Endpoint } ? Visibility.Visible : Visibility.Collapsed;
        activity.IsEnabled = proxyManagement.IsEnabled = relatedTunnels.IsEnabled = readyToAct;
    }

    private TopologyNavigationBinding? CaptureRelated(TopologyId node) => snapshot is { } current
        ? TopologyNavigationBinding.Capture(current.Instance, node, current.Proxies, current.Rules)
        : null;

    private void CancelRelatedNavigation(string reason)
    {
        if (relatedNavigation is not { } previous) return;
        relatedNavigation = null;
        previous.Cancel();
        actionStatus.Text = reason;
        UpdateActionButtons();
    }

    private async Task Navigate(TopologyKind kind)
    {
        if (closed || pending || relatedNavigation != null || !online ||
            selected is not { } node || node.Kind != kind || snapshot is not { } last) return;
        if (CaptureRelated(node) is not { } target)
        {
            actionStatus.Text = last.Instance == null ? "当前 daemon 未提供实例绑定，请更新 daemon 后重试。" :
                "节点的 ID 或关联规则无法唯一定位，请刷新拓扑后重新选择。";
            return;
        }

        using var navigation = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        relatedNavigation = navigation;
        actionStatus.Text = "正在核对节点及本机 daemon 实例…";
        UpdateActionButtons();
        bool SelectionCurrent() => !closed && online && relatedNavigation == navigation && selected == node &&
            snapshot?.Source == last.Source;
        try
        {
            string message = await owner.ApplyTopologyNavigation(last.Source, target, SelectionCurrent, navigation.Token);
            if (SelectionCurrent()) actionStatus.Text = message;
        }
        catch (Exception error)
        {
            if (!SelectionCurrent()) return;
            if (MainWindow.TopologyIdentityFailure(error))
            {
                MarkOffline("原 daemon 实例或认证已失效");
                Select(null);
            }
            actionStatus.Text = $"无法核对节点 · {SharedCoreModel.ErrorText(error)}";
        }
        finally
        {
            if (relatedNavigation == navigation) relatedNavigation = null;
            if (!closed) UpdateActionButtons();
        }
    }

    private async Task Act(TopologyAction action)
    {
        if (closed || pending || relatedNavigation != null || !online ||
            binding is not { } target || snapshot is not { } last) return;
        pending = true;
        actionStatus.Text = "正在核对主机与 daemon 实例…";
        UpdateActionButtons();
        bool SelectionCurrent() => !closed && online && ReferenceEquals(binding, target) && snapshot?.Source == last.Source;
        try
        {
            string message = await owner.ApplyTopologyAction(last.Source, target, action, SelectionCurrent, lifetime.Token);
            if (SelectionCurrent()) actionStatus.Text = message;
        }
        catch (Exception error)
        {
            if (!SelectionCurrent()) return;
            if (MainWindow.TopologyIdentityFailure(error))
            {
                Select(null);
                MarkOffline("原 daemon 实例或认证已失效");
            }
            actionStatus.Text = $"无法核对主机 · {SharedCoreModel.ErrorText(error)}";
        }
        finally
        {
            pending = false;
            if (!closed) UpdateActionButtons();
        }
    }

    private static SolidColorBrush EdgeBrush(TopologyRelation relation) => new(relation switch
    {
        TopologyRelation.Manages => Color.FromArgb(255, 116, 130, 148),
        TopologyRelation.Jump => Color.FromArgb(255, 57, 144, 231),
        TopologyRelation.Proxy => Color.FromArgb(255, 172, 104, 213),
        TopologyRelation.OwnsTunnel => Color.FromArgb(255, 40, 153, 123),
        TopologyRelation.TunnelVia => Color.FromArgb(255, 209, 124, 35),
        _ => Color.FromArgb(255, 70, 155, 157)
    });

    private static FrameworkElement Legend()
    {
        var block = new TextBlock { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        foreach (var relation in Enum.GetValues<TopologyRelation>())
        {
            block.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = "→ ", Foreground = EdgeBrush(relation) });
            block.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = TopologyModel.Title(relation) + "   " });
        }
        return Identified(block, "TopologyLegend");
    }

    private void DrawNode(TopologyNode node)
    {
        var position = layout.Positions[node.Id];
        var label = new TextBlock { Text = node.Label, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
        var note = new TextBlock
        {
            Text = $"{TopologyModel.Title(node.Id.Kind)} · {TopologyModel.Title(node.State)}" + (node.Issues.Length > 0 ? " ⚠" : ""),
            FontSize = 11, TextTrimming = TextTrimming.CharacterEllipsis
        };
        var button = Identified(new ToggleButton
        {
            Content = new StackPanel { Spacing = 3, Children = { label, note } },
            Width = TopologyModel.NodeWidth, Height = TopologyModel.NodeHeight,
            HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false
        }, $"TopologyNode-{node.Id}", node.Display);
        ToolTipService.SetToolTip(button, $"{node.Display}\n{node.Subtitle}");
        Canvas.SetLeft(button, position.X);
        Canvas.SetTop(button, position.Y);
        button.Click += (_, _) =>
        {
            Select(node.Id);
            if (nodes.SelectedItem is { } row) nodes.ScrollIntoView(row);
        };
        graphButtons.Add(node.Id, button);
        surface.Children.Add(button);
    }

    private void DrawEdge(TopologyEdge edge)
    {
        var from = layout.Positions[edge.From];
        var to = layout.Positions[edge.To];
        double right = TopologyModel.NodeWidth, center = TopologyModel.NodeHeight / 2;
        Point a, b, c, d;
        if (from.X == to.X)
        {
            bool loop = edge.From == edge.To;
            double lane = from.X + right + (from.Y <= to.Y ? 23 : 36);
            a = new(from.X + right, from.Y + center - 9);
            d = new(to.X + right, to.Y + center + (loop ? 12 : 6));
            b = new(lane, a.Y);
            c = new(lane, d.Y);
        }
        else
        {
            bool towardsRight = from.X < to.X;
            a = new(from.X + (towardsRight ? right : 0), from.Y + center);
            d = new(to.X + (towardsRight ? 0 : right), to.Y + center);
            double turn = towardsRight ? Math.Max(a.X + 23, d.X - 36) : Math.Min(a.X - 23, d.X + 36);
            b = new(turn, a.Y);
            c = new(turn, d.Y);
        }
        var brush = EdgeBrush(edge.Relation);
        var line = new Polyline { Stroke = brush, StrokeThickness = 1.7, IsHitTestVisible = false,
            Points = new PointCollection { a, b, c, d } };
        if (edge.Relation is TopologyRelation.Jump or TopologyRelation.TunnelVia)
            line.StrokeDashArray = new DoubleCollection { 4, 2 };
        surface.Children.Add(line);
        double tail = d.X + (c.X < d.X ? -8 : 8);
        surface.Children.Add(new Polygon { Fill = brush, IsHitTestVisible = false,
            Points = new PointCollection { d, new Point(tail, d.Y - 4), new Point(tail, d.Y + 4) } });
    }

    private void Fit()
    {
        if (viewport.ActualWidth <= 0 || viewport.ActualHeight <= 0) return;
        float factor = (float)Math.Clamp(Math.Min(viewport.ActualWidth / layout.Width,
            viewport.ActualHeight / layout.Height), viewport.MinZoomFactor, 1);
        // A full overview is available via Fit. Keep the initial compact view legible.
        if (narrow == true && !fitWholeGraph) factor = Math.Max(.75f, factor);
        viewport.ChangeView(0, 0, factor, true);
        RevealSelection();
    }

    private void ZoomBy(float multiplier)
    {
        followFit = false;
        var factor = Math.Clamp(viewport.ZoomFactor * multiplier, viewport.MinZoomFactor, viewport.MaxZoomFactor);
        viewport.ChangeView(null, null, factor, true);
    }

    private void StartPan(object sender, PointerRoutedEventArgs e)
    {
        var point = e.GetCurrentPoint(viewport);
        if (!ReferenceEquals(e.OriginalSource, surface) || !point.Properties.IsLeftButtonPressed || !surface.CapturePointer(e.Pointer)) return;
        drag = e.Pointer;
        followFit = false;
        dragStart = point.Position;
        dragX = viewport.HorizontalOffset;
        dragY = viewport.VerticalOffset;
    }

    private void Pan(object sender, PointerRoutedEventArgs e)
    {
        if (drag?.PointerId != e.Pointer.PointerId) return;
        var point = e.GetCurrentPoint(viewport).Position;
        viewport.ChangeView(Math.Clamp(dragX + dragStart.X - point.X, 0, viewport.ScrollableWidth),
            Math.Clamp(dragY + dragStart.Y - point.Y, 0, viewport.ScrollableHeight), null, true);
        e.Handled = true;
    }
}
