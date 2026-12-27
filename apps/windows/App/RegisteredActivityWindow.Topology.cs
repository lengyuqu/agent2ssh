using System;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed partial class RegisteredActivityWindow
{
    private readonly TextBox topologySearch = Id(new TextBox { PlaceholderText = "搜索节点、地址或关系", MinWidth = 150 }, "TopologySearch");
    private readonly ComboBox topologyKind = Id(new ComboBox { MinWidth = 105 }, "TopologyKind");
    private readonly ComboBox topologyState = Id(new ComboBox { MinWidth = 110, MaxWidth = 190 }, "TopologyState");
    private readonly Button topologyRefresh = Button("刷新拓扑", "TopologyRefresh");
    private readonly Button terminalAction = Button("打开终端", "TopologyTerminal");
    private readonly Button executeAction = Button("预填执行", "TopologyExecute");
    private readonly Button proxyAction = Button("定位代理", "TopologyProxy");
    private readonly Button tunnelAction = Button("查看关联隧道", "TopologyTunnels");
    private readonly Button activityAction = Button("查看活动", "TopologyActivity");
    private readonly Grid topologyDiagram = new() { ColumnSpacing = 9 };
    private FrameworkElement? topologyTools;
    private RegisteredTopologyGraph? diagram;
    private bool focusTopologyTerminal;

    private FrameworkElement TopologyToolbar()
    {
        AutomationProperties.SetName(topologySearch, "搜索拓扑");
        AutomationProperties.SetName(topologyKind, "节点类型");
        AutomationProperties.SetName(topologyState, "运行状态");
        topologyKind.ItemsSource = new[] { "全部类型" }.Concat(Enum.GetValues<TopologyKind>().Select(TopologyModel.Title)).ToArray();
        topologyState.ItemsSource = new[] { "全部状态" }.Concat(Enum.GetValues<TopologyState>().Select(TopologyModel.Title)).ToArray();
        topologyKind.SelectedIndex = topologyState.SelectedIndex = 0;
        var zoomOut = Button("−", "TopologyZoomOut");
        var zoomIn = Button("+", "TopologyZoomIn");
        var fit = Button("适应图面", "TopologyFit");
        AutomationProperties.SetName(zoomIn, "放大拓扑图");
        AutomationProperties.SetName(zoomOut, "缩小拓扑图");
        topologySearch.TextChanged += (_, _) => FilterTopology();
        topologyKind.SelectionChanged += (_, _) => FilterTopology();
        topologyState.SelectionChanged += (_, _) => FilterTopology();
        topologyRefresh.Click += (_, _) => RequestActivityRefresh();
        zoomOut.Click += (_, _) => diagram?.ZoomBy(0.8f);
        zoomIn.Click += (_, _) => diagram?.ZoomBy(1.25f);
        fit.Click += (_, _) => diagram?.Fit();
        return topologyTools = new ScrollViewer
        {
            Content = Bar(topologySearch, topologyKind, topologyState, topologyRefresh, zoomOut, zoomIn, fit),
            HorizontalScrollMode = ScrollMode.Enabled, VerticalScrollMode = ScrollMode.Disabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden
        };
    }

    private FrameworkElement TopologyDiagram()
    {
        diagram = new RegisteredTopologyGraph(id =>
        {
            if (topology.ItemsSource is not TopologyNode[] nodes || nodes.FirstOrDefault(row => row.Id == id) is not { } node)
                return;
            topology.SelectedItem = node;
            topology.ScrollIntoView(node);
        });
        topologyDiagram.ColumnDefinitions.Add(new ColumnDefinition());
        topologyDiagram.ColumnDefinitions.Add(new ColumnDefinition());
        topologyDiagram.Children.Add(topology);
        Grid.SetColumn(diagram.View, 1);
        topologyDiagram.Children.Add(diagram.View);
        return topologyDiagram;
    }

    private FrameworkElement TopologyActions()
    {
        TopologyId? Selected() => (topology.SelectedItem as TopologyNode)?.Id;
        terminalAction.Click += async (_, _) => await Navigate(focusTopologyTerminal ? "focus" : "terminal", Selected());
        executeAction.Click += async (_, _) => await Navigate("execute", Selected());
        proxyAction.Click += async (_, _) => await Navigate("proxy", Selected());
        tunnelAction.Click += async (_, _) =>
        {
            if (Selected() is { Kind: TopologyKind.Endpoint or TopologyKind.Tunnel } target)
                await Navigate("tunnels", target);
        };
        activityAction.Click += (_, _) => ShowView(ActivityView.Activity);
        return Bar(locateHost, terminalAction, executeAction, proxyAction, tunnelAction, activityAction);
    }

    private void SetTopologyMode(bool full)
    {
        if (topologyTools == null || diagram == null) return;
        topologyTools.Visibility = diagram.View.Visibility = full ? Visibility.Visible : Visibility.Collapsed;
        topologyDiagram.ColumnDefinitions[0].Width = full ? new GridLength(210) : new GridLength(1, GridUnitType.Star);
        topologyDiagram.ColumnDefinitions[1].Width = full ? new GridLength(1, GridUnitType.Star) : new GridLength(0);
        if (view != ActivityView.Overview) FilterTopology();
    }

    private void FilterTopology() => PaintTopology((topology.SelectedItem as TopologyNode)?.Id);

    private void PaintTopology(TopologyId? selected)
    {
        bool full = view == ActivityView.Topology;
        var original = selected;
        var kind = (TopologyKind?)null;
        var state = (TopologyState?)null;
        if (full && topologyKind.SelectedIndex > 0) kind = (TopologyKind)(topologyKind.SelectedIndex - 1);
        if (full && topologyState.SelectedIndex > 0) state = (TopologyState)(topologyState.SelectedIndex - 1);
        var visible = graph.Nodes.Where(node => MatchesTopology(node, full ? topologySearch.Text : "", kind, state)).ToArray();
        var identities = visible.Select(node => node.Id).ToHashSet();
        var edges = graph.Edges.Where(edge => identities.Contains(edge.From) && identities.Contains(edge.To)).ToArray();
        if (selected is { } id && !identities.Contains(id)) selected = null;
        if (original != selected) navigationRevision++;
        SetTopologyRows(visible, selected);
        if (full) diagram?.Render(new(visible, edges), selected);
        topologyStatus.Text = snapshot == null ? "请选择可读取的登记服务。" :
            (full ? $"{visible.Length} / {graph.Nodes.Length} 个节点 · {edges.Length} 条可见关系" :
                graph.Nodes.Length == 1 ? "暂无可见 SSH 主机。" : "") +
            (snapshot.TopologyNotices.Length > 0 ? "\n" + string.Join("\n", snapshot.TopologyNotices) : "");
        PaintTopologySelection();
    }

    private bool MatchesTopology(TopologyNode node, string query, TopologyKind? kind, TopologyState? state) =>
        node.Matches("", kind, state) && query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
            .All(term => node.Matches(term, null, null) || graph.Edges.Any(edge =>
                (edge.From == node.Id || edge.To == node.Id) &&
                TopologyModel.Title(edge.Relation).Contains(term, StringComparison.OrdinalIgnoreCase)));

    private void PaintGraphSelection(TopologyId? selected) => diagram?.Select(selected);

    private static bool SameTopologySelection(RegisteredActivitySnapshot previous, RegisteredActivitySnapshot latest, TopologyId selected)
    {
        var action = selected.Kind switch
        {
            TopologyKind.Host => "locate",
            TopologyKind.Proxy => "proxy",
            TopologyKind.Endpoint or TopologyKind.Tunnel => "tunnels",
            _ => null
        };
        if (action == null) return true;
        var frozen = RegisteredOverviewNavigation.Capture(previous, action, selected);
        return frozen?.Matches(latest, false) ?? RegisteredOverviewNavigation.Capture(latest, action, selected) == null;
    }

    private string TopologyActionNotice(TopologyId selected)
    {
        if (snapshot is not { } displayed || view != ActivityView.Topology) return "";
        var message = selected.Kind switch
        {
            TopologyKind.Host when displayed.Connections.Find(selected.Key)?.Route == null => "该主机缺少已核对的完整 SSH 路径。",
            TopologyKind.Host => string.Join(" ", new[] {
                RegisteredTerminalTarget.Refusal(displayed.Binding.Target),
                RegisteredOverviewNavigation.CanPrefill(displayed.Binding.Target) ? null :
                    "预填执行需要两端 daemon 支持绑定 SSH 路径。"
            }.OfType<string>()),
            TopologyKind.Proxy when RegisteredOverviewNavigation.Capture(displayed, "proxy", selected) == null =>
                "代理目录不可读或 ID 无法唯一定位。",
            TopologyKind.Endpoint or TopologyKind.Tunnel when
                RegisteredOverviewNavigation.Capture(displayed, "tunnels", selected) == null =>
                "端点关联的完整隧道规则不可读或无法唯一定位。",
            _ => null
        };
        return string.IsNullOrEmpty(message) ? "" : "\n" + message;
    }

    private void PaintViewControls()
    {
        overviewRefresh.IsEnabled = topologyRefresh.IsEnabled = refresh.IsEnabled;
        var selected = (topology.SelectedItem as TopologyNode)?.Id;
        bool ready = !locating && !manualRefresh && owner.RegisteredSettingsSource == selection?.Source && selection != null;
        bool full = view == ActivityView.Topology;
        var displayed = snapshot;
        bool Can(string action, TopologyId? node) => ready && displayed != null &&
            RegisteredOverviewNavigation.Capture(displayed, action, node) != null;
        bool host = selected is { Kind: TopologyKind.Host };
        bool proxy = selected is { Kind: TopologyKind.Proxy };
        bool tunnels = selected is { Kind: TopologyKind.Endpoint or TopologyKind.Tunnel };
        bool service = selected == TopologyModel.DaemonId;
        locateHost.IsEnabled = host && Can("locate", selected);
        locateHost.Visibility = full && !host ? Visibility.Collapsed : Visibility.Visible;
        terminalAction.Visibility = executeAction.Visibility = full && host ? Visibility.Visible : Visibility.Collapsed;
        proxyAction.Visibility = full && proxy ? Visibility.Visible : Visibility.Collapsed;
        tunnelAction.Visibility = full && tunnels ? Visibility.Visible : Visibility.Collapsed;
        activityAction.Visibility = full && service ? Visibility.Visible : Visibility.Collapsed;
        activityAction.IsEnabled = displayed != null;
        focusTopologyTerminal = host && displayed?.Connections.Find(selected!.Value.Key) is { Route: { } route } row &&
            owner.HasRegisteredTerminal(displayed.Binding.Target, row.Host, route);
        terminalAction.Content = focusTopologyTerminal ? "聚焦原终端" : "打开终端";
        terminalAction.IsEnabled = host && Can(focusTopologyTerminal ? "focus" : "terminal", selected);
        executeAction.IsEnabled = host && Can("execute", selected);
        proxyAction.IsEnabled = proxy && Can("proxy", selected);
        tunnelAction.Content = selected is { Kind: TopologyKind.Tunnel } ? "定位隧道规则" : "查看关联隧道";
        tunnelAction.IsEnabled = tunnels && Can("tunnels", selected);
    }
}
