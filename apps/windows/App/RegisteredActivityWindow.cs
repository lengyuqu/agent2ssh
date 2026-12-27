using System;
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

internal sealed partial class RegisteredActivityWindow : Window
{
    private sealed class Selection(DaemonClient source)
    {
        internal DaemonClient Source { get; } = source;
        internal Guid Identity { get; } = Guid.NewGuid();
        internal CancellationTokenSource Stop { get; } = new();
        internal RegisteredActivityEvents Events { get; } = new();
    }

    private readonly MainWindow owner;
    private readonly Func<DaemonClient, string, string, Guid, Guid, HostEntry, Func<bool>, Task<string?>> locate;
    private readonly CancellationTokenSource lifetime = new();
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(500) };
    private readonly Grid root = Id(new Grid { Padding = new Thickness(16), RowSpacing = 9 }, "Root");
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", PlaceholderText = "选择登记服务", MinWidth = 220 }, "Service");
    private readonly Button refreshServices = Button("刷新服务列表", "RefreshServices");
    private readonly Button refresh = Button("刷新活动", "Refresh");
    private readonly TextBlock status = Text("Status");
    private readonly TextBlock summary = Text("Summary");
    private readonly TextBlock usage = Text("Usage");
    private readonly ListView usageList = List("UsageList", "登记服务的会话占用");
    private readonly TextBox filter = Id(new TextBox { PlaceholderText = "按事件类型、主机或描述筛选" }, "Filter");
    private readonly TextBlock eventStatus = Text("EventStatus");
    private readonly ListView events = List("Events", "登记服务的实时事件", ListViewSelectionMode.Single);
    private readonly TextBlock topologyStatus = Text("TopologyStatus");
    private readonly ListView topology = List("Topology", "登记服务的连接拓扑", ListViewSelectionMode.Single);
    private readonly TextBlock topologyDetail = Text("TopologyDetail");
    private readonly Button locateHost = Button("定位到登记服务连接", "Locate");
    private readonly TextBlock result = Text("Result");

    private MonitorRegistry? registry;
    private DaemonClient? registrySource;
    private Selection? selection;
    private RegisteredActivitySnapshot? snapshot;
    private TopologyGraph graph = TopologyGraph.Empty;
    private RegisteredActivityEvent[] visibleEvents = [];
    private int eventRevision = -1;
    private int navigationRevision;
    private bool listed, loadingRegistry, changingServices, paintingTopology, locating, closed;

    internal RegisteredActivityWindow(MainWindow owner,
        Func<DaemonClient, string, string, Guid, Guid, HostEntry, Func<bool>, Task<string?>> locate)
    {
        this.owner = owner;
        this.locate = locate;
        Title = "登记服务活动 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(area.Width, 1120), Math.Min(area.Height, 760)));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 690;
            presenter.PreferredMinimumHeight = 550;
        }

        var close = Button("关闭", "Close");
        close.Click += (_, _) => ForceClose();
        AddRow(root, Bar(services, refreshServices, refresh, close));
        AddRow(root, status);
        AddRow(root, summary);
        AddRow(root, CredentialRow());
        AddRow(root, usage);
        usageList.MaxHeight = 102;
        AddRow(root, usageList);
        AddRow(root, Body(), fill: true);
        AddRow(root, result);
        Content = root;

        foreach (var control in new[] { status, eventStatus, result })
            AutomationProperties.SetLiveSetting(control, AutomationLiveSetting.Polite);
        AutomationProperties.SetName(filter, "筛选实时事件");

        root.Loaded += async (_, _) =>
        {
            if (listed || closed) return;
            listed = true;
            timer.Start();
            if (registry == null && !openingLinked) await ListServices();
        };
        Activated += (_, _) => CheckOwner();
        refreshServices.Click += async (_, _) => await ListServices();
        refresh.Click += (_, _) =>
        {
            if (services.SelectedItem is string alias) SelectService(alias);
        };
        services.SelectionChanged += (_, _) =>
        {
            if (!changingServices) SelectService(services.SelectedItem as string);
        };
        filter.TextChanged += (_, _) => PaintEventList();
        locateHost.Click += async (_, _) => await LocateSelected();
        topology.SelectionChanged += (_, _) =>
        {
            if (paintingTopology) return;
            navigationRevision++;
            result.Text = "";
            PaintTopologySelection();
        };
        topology.ContainerContentChanging += (_, change) =>
        {
            if (change.InRecycleQueue || change.Item is not TopologyNode node) return;
            AutomationProperties.SetAutomationId(change.ItemContainer,
                node.Id.Kind == TopologyKind.Host ? $"RegisteredActivityTopologyHost-{node.Id.Key}" :
                $"RegisteredActivityTopologyNode-{node.Id}");
            AutomationProperties.SetName(change.ItemContainer, node.Display);
        };
        timer.Tick += (_, _) => { CheckOwner(); PaintEvents(); };
        Closed += (_, _) =>
        {
            closed = true;
            timer.Stop();
            StopSelection();
            lifetime.Cancel();
            lifetime.Dispose();
        };

        status.Text = "请选择登记服务。";
        PaintControls();
    }

    internal void ForceClose()
    {
        if (!closed) Close();
    }

    private Grid Body()
    {
        var body = new Grid { ColumnSpacing = 16 };
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var eventPanel = new Grid { RowSpacing = 7 };
        var notices = Button("通知中心", "Notifications");
        notices.Click += (_, _) => owner.OpenRegisteredNotifications();
        AddRow(eventPanel, Bar(new TextBlock { Text = "实时活动", FontSize = 18 }, notices));
        AddRow(eventPanel, filter);
        AddRow(eventPanel, eventStatus);
        AddRow(eventPanel, events, fill: true);
        body.Children.Add(eventPanel);
        var topologyPanel = new Grid { RowSpacing = 7 };
        AddRow(topologyPanel, new TextBlock { Text = "连接拓扑", FontSize = 18 });
        AddRow(topologyPanel, new ScrollViewer { Content = topologyStatus, MaxHeight = 80 });
        AddRow(topologyPanel, topology, fill: true);
        AddRow(topologyPanel, new ScrollViewer { Content = topologyDetail, MaxHeight = 110 });
        AddRow(topologyPanel, locateHost);
        Grid.SetColumn(topologyPanel, 1);
        body.Children.Add(topologyPanel);
        return body;
    }

    private async Task ListServices()
    {
        if (closed || loadingRegistry) return;
        var preferred = services.SelectedItem as string;
        StopSelection();
        registry = null;
        registrySource = owner.RegisteredBroker;
        SetServices([], null);
        PaintSnapshot(null);
        eventStatus.Text = result.Text = "";
        if (registrySource is not { } source)
        {
            status.Text = "本机 daemon 未连接。连接后请刷新服务列表。";
            PaintControls();
            return;
        }

        loadingRegistry = true;
        status.Text = "正在读取本机登记服务…";
        PaintControls();
        try
        {
            var available = await DaemonClient.ReadMonitorRegistry(lifetime.Token);
            if (closed || registrySource != source) return;
            registry = available;
            if (available.Entries.All(entry => entry.Alias != preferred)) preferred = null;
            SetServices(available.Entries.Select(entry => entry.Alias).ToArray(), preferred);
            if (preferred == null)
                status.Text = available.Entries.Length == 0 ? "本机没有登记服务。" : "请选择登记服务。";
        }
        catch (Exception error)
        {
            if (!closed && registrySource == source) status.Text = DaemonClient.MonitorFailure(error).Message();
        }
        finally
        {
            loadingRegistry = false;
            if (!closed) PaintControls();
        }
        if (!closed && registrySource == source && preferred != null && registry != null) SelectService(preferred);
    }

    private void SetServices(string[] choices, string? selected)
    {
        changingServices = true;
        services.ItemsSource = choices;
        services.SelectedItem = selected;
        changingServices = false;
    }

    private void CheckOwner()
    {
        if (closed || registrySource == null || registrySource == owner.RegisteredBroker) return;
        registrySource = null;
        registry = null;
        Invalidate("本机 daemon 已变化。请刷新服务列表并重新选择。");
        SetServices([], null);
        PaintControls();
    }

    private void StopSelection()
    {
        var previous = selection;
        selection = null;
        previous?.Stop.Cancel();
        navigationRevision++;
        locating = false;
        eventRevision = -1;
        visibleEvents = [];
    }

    private void Invalidate(string reason, MonitorIssue? issue = null)
    {
        if (selection is { } current)
            endedNotificationSelection = (current.Identity, issue);
        StopSelection();
        changingServices = true;
        services.SelectedIndex = -1;
        changingServices = false;
        PaintSnapshot(null);
        PaintEventList();
        eventStatus.Text = result.Text = "";
        status.Text = reason;
        PaintControls();
    }

    private void SelectService(string? alias)
    {
        StopSelection();
        PaintSnapshot(null);
        PaintEventList();
        eventStatus.Text = result.Text = "";
        if (alias == null || registry == null || registrySource is not { } source || source != owner.RegisteredBroker)
        {
            status.Text = "请选择登记服务。";
            PaintControls();
            return;
        }
        var current = new Selection(source);
        selection = current;
        status.Text = $"正在读取登记服务「{alias}」…";
        eventStatus.Text = "等待服务读取…";
        PaintControls();
        _ = WatchSelection(current, alias, registry);
    }

    private bool Owns(Selection current) => !closed && selection == current && owner.RegisteredBroker == current.Source;

    private async Task WatchSelection(Selection current, string alias, MonitorRegistry selectedRegistry,
        RegisteredActivitySnapshot? first = null)
    {
        var ct = current.Stop.Token;
        Task? stream = null;
        try
        {
            var initial = first ?? await current.Source.OpenRegisteredActivity(alias, selectedRegistry, ct);
            if (!Owns(current)) return;
            PaintSnapshot(initial);
            stream = WatchStream(current, initial.Binding, ct);
            while (true)
            {
                await Task.Delay(TimeSpan.FromSeconds(10), ct);
                var latest = await current.Source.RefreshRegisteredActivity(initial.Binding, ct);
                if (!Owns(current)) return;
                PaintSnapshot(latest);
            }
        }
        catch (Exception error)
        {
            if (Owns(current))
            {
                var issue = DaemonClient.MonitorFailure(error);
                Invalidate($"登记服务「{alias}」 · {issue.Message()}。", issue);
            }
        }
        finally
        {
            if (selection == current) CheckOwner();
            await current.Stop.CancelAsync();
            if (stream != null) await stream;
            current.Stop.Dispose();
        }
    }

    private async Task WatchStream(Selection current, RegisteredActivityBinding binding, CancellationToken ct)
    {
        if (binding.EventIssue is { } reason)
        {
            current.Events.SetState(RegisteredActivityStreamState.Unavailable, reason);
            return;
        }
        while (!ct.IsCancellationRequested)
        {
            try
            {
                await current.Source.FollowRegisteredActivity(binding, value =>
                {
                    if (value.Type == "stream_connected") current.Events.SetState(RegisteredActivityStreamState.Online);
                    else if (current.Events.Add(value) && value.NeedsNotification)
                        DispatcherQueue.TryEnqueue(() => ObserveRegisteredNotification(current, binding, value));
                }, ct).ConfigureAwait(false);
            }
            catch (Exception error)
            {
                if (ct.IsCancellationRequested) return;
                var issue = DaemonClient.MonitorFailure(error);
                if (issue is MonitorIssue.Changed or MonitorIssue.Unsupported or MonitorIssue.Refused)
                {
                    current.Events.SetState(RegisteredActivityStreamState.Unavailable, issue);
                    return;
                }
                current.Events.SetState(RegisteredActivityStreamState.Interrupted, issue);
            }
            try { await Task.Delay(TimeSpan.FromSeconds(3), ct).ConfigureAwait(false); }
            catch (OperationCanceledException) { return; }
        }
    }

    private void PaintSnapshot(RegisteredActivitySnapshot? value)
    {
        var selected = (topology.SelectedItem as TopologyNode)?.Id;
        snapshot = value;
        UpdateCredentialState(value);
        graph = value == null ? TopologyGraph.Empty : BuildGraph(value);
        if (value == null)
        {
            summary.Text = usage.Text = topologyStatus.Text = "";
            usageList.ItemsSource = null;
            usageList.Visibility = Visibility.Collapsed;
            SetTopologyRows([], null);
            PaintTopologySelection();
            return;
        }

        var rows = value.Connections.Rows;
        var held = rows.Count(row => row.State == RegisteredConnectionState.Retained);
        var reconnecting = rows.Count(row => row.State == RegisteredConnectionState.Reconnecting);
        var unhealthy = rows.Count(row => row.State == RegisteredConnectionState.Unhealthy);
        var automatic = rows.Count(row => row.State == RegisteredConnectionState.Automatic);
        var unknown = rows.Count(row => row.State == RegisteredConnectionState.Unknown);
        status.Text = $"{value.Binding.Target.Label} · {value.ReadAt:HH:mm:ss}";
        summary.Text = $"可见 SSH 主机 {rows.Length}" + (value.ConnectionRead.Issue is { } issue
            ? $" · 保持连接状态不可读 · {issue.Message()}"
            : $" · 已保持 {held} · 重连中 {reconnecting} · 连接异常 {unhealthy} · 自动复用 {automatic}" +
                (unknown == 0 ? "" : $" · 状态未知 {unknown}"));
        var sessions = value.Usage.Value?.Sessions;
        usage.Text = value.Usage.Issue is { } usageIssue ? $"会话占用不可用 · {usageIssue.Message()}" :
            sessions is not { Length: > 0 } ? "暂无占用会话" :
            $"会话占用 {sessions.Length} · 待连接 {sessions.Count(session => session.Pending)}";
        usageList.Visibility = sessions is { Length: > 0 } ? Visibility.Visible : Visibility.Collapsed;
        usageList.ItemsSource = sessions?.Select(session => $"{session.Kind} · {session.Host} · {session.Source} · " +
            $"{(session.Pending ? "待连接" : "已建立")} · {string.Join(", ", session.Tags)} · {session.Id:D}").ToArray();
        topologyStatus.Text = (rows.Length == 0 ? "暂无可见 SSH 主机。\n" : "") +
            string.Join("\n", value.TopologyNotices);
        SetTopologyRows(graph.Nodes, selected);
        PaintTopologySelection();
    }

    private static TopologyGraph BuildGraph(RegisteredActivitySnapshot value)
    {
        var rows = value.Connections.Rows;
        var byName = rows.ToDictionary(row => row.Host.Name, StringComparer.Ordinal);
        var current = TopologyModel.Build(value.Binding.Target.Label, rows.Select(row => row.Host).ToArray(),
            value.Proxies, value.Rules, value.Retained, value.Stats);
        return current with
        {
            Nodes = current.Nodes.Select(node => node.Id.Kind == TopologyKind.Daemon
                ? node with { Label = value.Binding.Target.Alias, Facts = [$"daemon {value.Binding.Target.Peer.Version}"] }
                : node.Id.Kind == TopologyKind.Host && byName[node.Id.Key].State is
                    RegisteredConnectionState.Unknown or RegisteredConnectionState.Unavailable
                    ? node with { State = TopologyState.Unknown, Facts = node.Facts.Take(1).ToArray() }
                    : node).ToArray()
        };
    }

    private void SetTopologyRows(TopologyNode[] rows, TopologyId? selected)
    {
        if (topology.ItemsSource is TopologyNode[] previous && previous.Length == rows.Length &&
            previous.Zip(rows).All(pair => pair.First.Id == pair.Second.Id &&
                pair.First.Display == pair.Second.Display && pair.First.Subtitle == pair.Second.Subtitle)) return;
        paintingTopology = true;
        topology.ItemsSource = rows;
        topology.SelectedItem = rows.FirstOrDefault(node => node.Id == selected);
        paintingTopology = false;
    }

    private void PaintTopologySelection()
    {
        var node = topology.SelectedItem as TopologyNode;
        topologyDetail.Text = snapshot != null && node != null
            ? graph.Describe(graph.Nodes.First(item => item.Id == node.Id)) : "";
        PaintControls();
    }

    private void PaintEvents()
    {
        if (closed || selection is not { } current) return;
        var read = current.Events.Read(eventRevision);
        if (read.Events == null) return;
        if (read.Issue == MonitorIssue.Changed)
        {
            Invalidate(MonitorIssue.Changed.Message(), MonitorIssue.Changed);
            return;
        }
        eventRevision = read.Revision;
        visibleEvents = read.Events;
        eventStatus.Text = read.State switch
        {
            RegisteredActivityStreamState.Online => "事件流在线" + (read.Events.Length == 0 ? " · 暂无事件" : ""),
            RegisteredActivityStreamState.Interrupted => $"事件流已断开 · {read.Issue?.Message()} · 正在重试",
            RegisteredActivityStreamState.Unavailable => $"事件流不可用 · {read.Issue?.Message()}",
            _ => "正在连接事件流…"
        };
        PaintEventList();
    }

    private void PaintEventList()
    {
        var selectedId = (events.SelectedItem as RegisteredActivityEvent)?.Id;
        var filtered = visibleEvents.Where(value => value.Matches(filter.Text)).ToArray();
        events.ItemsSource = filtered;
        events.SelectedItem = selectedId.HasValue ? filtered.FirstOrDefault(value => value.Id == selectedId) : null;
        AutomationProperties.SetHelpText(events, $"显示 {filtered.Length} / {visibleEvents.Length} 条事件，最多保留 {RegisteredActivityEvents.Limit} 条。");
    }

    private async Task LocateSelected()
    {
        if (locating || owner.RegisteredSettingsSource is not { } source || selection is not { } current ||
            !Owns(current) || current.Source != source || snapshot is not { } displayed ||
            topology.SelectedItem is not TopologyNode { Id.Kind: TopologyKind.Host } node ||
            displayed.Connections.Find(node.Id.Key) is not { Route: { } route }) return;
        var marker = ++navigationRevision;
        locating = true;
        PaintControls();
        result.Text = "正在核对登记服务和所选 SSH 路径…";
        var binding = displayed.Binding.Target;
        bool SameSelection() => Owns(current) && navigationRevision == marker;
        bool Current() => SameSelection() && owner.RegisteredSettingsSource == source &&
            snapshot?.Connections.Find(node.Id.Key)?.Route is { } latest && RegisteredConnectionOperation.SameRoute(route, latest);
        try
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(current.Stop.Token);
            deadline.CancelAfter(TimeSpan.FromSeconds(25));
            var host = await source.ConfirmRegisteredActivityHost(displayed, node.Id.Key, deadline.Token);
            if (!SameSelection()) return;
            if (!Current() || host == null)
            {
                result.Text = "主机或 SSH 路径已变化，请刷新后重新选择。";
                return;
            }
            var failure = await locate(source, binding.Alias, binding.Registry.Revision, binding.Local.InstanceId!.Value,
                binding.Peer.InstanceId!.Value, host, Current);
            if (SameSelection()) result.Text = failure ?? (Current() ? $"已定位主机「{host.Name}」。" : "所选主机已变化。");
        }
        catch (Exception error)
        {
            if (SameSelection()) result.Text = DaemonClient.MonitorFailure(error).Message();
        }
        finally
        {
            if (Owns(current))
            {
                locating = false;
                PaintControls();
            }
        }
    }

    private void PaintControls()
    {
        services.IsEnabled = !loadingRegistry && registry != null && registrySource == owner.RegisteredBroker;
        refreshServices.IsEnabled = !loadingRegistry;
        refresh.IsEnabled = services.IsEnabled && services.SelectedItem is string;
        locateHost.IsEnabled = !locating && owner.RegisteredSettingsSource == selection?.Source &&
            topology.SelectedItem is TopologyNode { Id.Kind: TopologyKind.Host } node &&
            snapshot?.Connections.Find(node.Id.Key)?.Route != null;
    }

    private static void AddRow(Grid grid, FrameworkElement element, bool fill = false)
    {
        Grid.SetRow(element, grid.RowDefinitions.Count);
        grid.RowDefinitions.Add(new RowDefinition { Height = fill ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        grid.Children.Add(element);
    }

    private static StackPanel Bar(params FrameworkElement[] items)
    {
        var bar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foreach (var item in items) bar.Children.Add(item);
        return bar;
    }

    private static ListView List(string id, string name, ListViewSelectionMode mode = ListViewSelectionMode.None)
    {
        var list = Id(new ListView { SelectionMode = mode }, id);
        AutomationProperties.SetName(list, name);
        return list;
    }

    private static TextBlock Text(string id) => Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, id);
    private static Button Button(string text, string id) => Id(new Button { Content = text, VerticalAlignment = VerticalAlignment.Bottom }, id);
    private static T Id<T>(T element, string id) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, "RegisteredActivity" + id);
        return element;
    }
}
