using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    internal sealed record Item(HostEntry Host, string Detail, string Attributes)
    {
        public string Name => Host.Name;
        internal Retained? Connection { get; init; }
        public string StatusGlyph => Connection switch
        {
            { Reconnecting: true } => "\uE72C",
            { Connected: true, Healthy: true } => "\uE73E",
            { Connected: true } => "\uE7BA",
            _ => "\uE7F8"
        };
        public Microsoft.UI.Xaml.Media.SolidColorBrush StatusInk => Connection switch
        {
            { Reconnecting: true } => UiTheme.RiskMediumBrush,
            { Connected: true, Healthy: true } => UiTheme.RiskLowBrush,
            { Connected: true } => UiTheme.RiskHighBrush,
            _ => UiTheme.Text2Brush
        };
        public string Label => $"{Host.Name}  {Detail}" + (Attributes.Length == 0 ? "" : $" · {Attributes}");
        public Visibility AttributeVisibility => Attributes.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        public override string ToString() => Label;
    }

    private bool SidebarOverlays => Root.ActualWidth < WorkspaceLayout.HostDockWidth;
    private bool sidebarOpen => WorkspaceLayout.Shows(overlay, LayoutRegion.Side,
        SidebarOverlays, ModePreferences.Shows(LayoutRegion.Side));

    private void ToggleHostSidebar(object sender, RoutedEventArgs e) =>
        SetHostSidebar(!sidebarOpen, focusSearch: true);

    private void SetHostSidebar(bool open, bool focusSearch = false)
    {
        SetWorkspaceSidebar(LayoutRegion.Side, open);
        if (open)
        {
            if (focusSearch) Search.Focus(FocusState.Programmatic);
            if (finding == null && inventory == null) _ = DiscoverHosts();
        }
        else if (focusSearch)
        {
            RestoreSidebarFocus(LayoutRegion.Side);
        }
    }

    private void LayoutHostSidebar()
    {
        if (HostSidebar == null) return;
        bool open = sidebarOpen;
        SyncWelcomeActions();
        HostsTab.Background = open ? UiTheme.Canvas3Brush : UiTheme.TransparentBrush;
        HostsTab.Foreground = open ? UiTheme.Text1Brush : UiTheme.Text2Brush;
        ToolTipService.SetToolTip(HostsTab, open ? "收起主机侧栏 · Ctrl+Shift+H" : "显示主机侧栏 · Ctrl+Shift+H");
        AutomationProperties.SetHelpText(HostsTab, open ? "主机侧栏已展开" : "主机侧栏已收起");
        MenuHosts.Text = open ? "收起主机侧栏" : "显示主机侧栏";
        bool docked = open && overlay.Region != LayoutRegion.Side;
        double width = ModePreferences.SidebarWidth;
        HostToolbarTitle.Visibility = width < 240 ? Visibility.Collapsed : Visibility.Visible;
        SidebarColumn.Width = new GridLength(docked ? width : 0);
        HostSidebar.Width = width;
        Grid.SetColumnSpan(HostSidebar, docked ? 1 : 2);
        Canvas.SetZIndex(HostSidebar, docked ? 1 : 4);
        HostSidebar.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        UpdateHostSortButton(HostConnectionSnapshot() is { Length: > 0 });
        QueueHostContextSummaries();
    }

    private readonly HostDirectoryContext hostDirectoryContext = new();
    private CancellationTokenSource? hostContextSummaryRead;

    private void QueueHostContextSummaries(bool refresh = false)
    {
        if (HostList == null) return;
        bool hadScope = hostDirectoryContext.HasScope;
        if (!closed && sidebarOpen && inventory != null && review is { } connection &&
            ReferenceEquals(client, connection.Client) && connection.Client.HasHostContext())
        {
            var batch = hostDirectoryContext.Begin(connection, hostDirectory.VisibleHosts, Search.Text,
                hostFilter.Revision, browsedHost, refresh);
            if (batch != null)
            {
                hostContextSummaryRead?.Cancel();
                var cancel = hostContextSummaryRead = CancellationTokenSource.CreateLinkedTokenSource(connection.Token);
                ApplyHostContextHints();
                _ = ReadHostContextSummaries(connection, batch, cancel);
                return;
            }
            if (hostDirectoryContext.HasScope) return;
        }
        else hostDirectoryContext.Clear();

        if (hadScope)
        {
            hostContextSummaryRead?.Cancel();
            ApplyHostContextHints();
        }
    }

    private async Task ReadHostContextSummaries(ReviewConnection connection, HostDirectoryContext.Batch batch,
        CancellationTokenSource cancel)
    {
        try
        {
            // Coalesce typing and rapid selection changes before posting the batch.
            await Task.Delay(200, cancel.Token);
            var result = await connection.Client.HostContextList(batch.Hosts.Select(host => host.Name).ToArray(), cancel.Token);
            if (IsCurrentReview(connection) && !cancel.IsCancellationRequested && sidebarOpen &&
                hostDirectoryContext.Complete(batch, result.Hosts))
                ApplyHostContextHints();
        }
        catch (OperationCanceledException) when (cancel.IsCancellationRequested) { }
        catch (Exception ex) when (IdentityFailure(ex))
        {
            if (!cancel.IsCancellationRequested) RediscoverReview(connection);
        }
        catch (Exception ex) when (ex is HostContextApiException or System.IO.IOException or System.IO.InvalidDataException or
            System.Net.Http.HttpRequestException or System.Text.Json.JsonException or OperationCanceledException or ObjectDisposedException)
        {
            if (IsCurrentReview(connection) && !cancel.IsCancellationRequested && sidebarOpen &&
                hostDirectoryContext.Complete(batch, [], HostContextCopy.L("连接档案与共享记忆摘要暂不可用",
                    "Connection profile and shared memory summaries are temporarily unavailable")))
                ApplyHostContextHints();
        }
        finally
        {
            if (ReferenceEquals(hostContextSummaryRead, cancel)) hostContextSummaryRead = null;
            cancel.Dispose();
        }
    }

    private void ApplyHostContextHints()
    {
        UpdateSelectedContext();
        foreach (var item in HostList.Items.OfType<Item>())
            if (HostList.ContainerFromItem(item) is SelectorItem container) SetHostContextHint(container, item);
    }

    private void UpdateSelectedContext()
    {
        var item = HostList.SelectedItem as Item;
        var source = !batchMode && item != null && client == review?.Client ? client : null;
        bool profile = source?.HasHostContext(DaemonClient.HostContextCapability) == true;
        bool memory = source?.HasHostContext(DaemonClient.HostMemoryCapability) == true;
        var row = item == null ? null : hostDirectoryContext.Summary(item.Name);
        var hint = item == null ? null : hostDirectoryContext.Hint(item.Name);
        string summary = !profile && !memory ? "" :
            row?.Profile is { } snapshot ? HostContextCopy.Summary(snapshot) :
            row?.ProfileError?.Text ?? row?.MemoryError?.Text ?? (row == null ? hint : null) ?? "";
        HostSidebarViewHost.ShowContextActions(profile, memory, summary,
            HostContextCopy.MemoryLabel(row?.Memory?.Count), hint, !managementBusy);
    }

    internal async void ShowSelectedContext(HostContextTab tab)
    {
        if (!batchMode && !managementBusy && HostList.SelectedItem is Item item &&
            client == review?.Client && client?.HasHostContext() == true)
            await OpenHostContext(item.Host, tab);
    }

    private void SetHostContextHint(SelectorItem container, Item item)
    {
        string? context = hostDirectoryContext.Hint(item.Name);
        string source = HostContextCopy.L("来源 · 本机", "Source · Local");
        AutomationProperties.SetHelpText(container, context == null ? source : $"{source}\n{context}");
        ToolTipService.SetToolTip(container, context == null ? item.Label : $"{item.Label}\n{context}");
    }

    private readonly HostAttributeFilter hostFilter = new();
    private HostDirectoryView hostDirectory = new([], 0);
    private string? browsedHost, locatedHost;
    private bool rebuildingHosts;
    private bool readingHostSortConnections;
    private DateTimeOffset nextHostSortRead;
    private Retained[]? failedHostSortSnapshot;

    internal void ShowHostSort(object sender, RoutedEventArgs e)
    {
        var menu = new MenuFlyout();
        foreach (var order in Enum.GetValues<HostSortOrder>())
        {
            var option = new ToggleMenuFlyoutItem { Text = order.Title(), IsChecked = order == layout.HostSidebarSortOrder };
            AutomationProperties.SetAutomationId(option, $"HostSort-{order}");
            option.Click += (_, _) =>
            {
                if (order == layout.HostSidebarSortOrder) return;
                layout.HostSidebarSortOrder = order;
                SaveLayout();
                RebuildList();
            };
            menu.Items.Add(option);
        }
        menu.ShowAt(HostSortButton);
    }

    internal void BindHostSortRefresh(object sender, RoutedEventArgs e) => reviewClock.Tick += ReadHostSortConnections;

    internal void UnbindHostSortRefresh(object sender, RoutedEventArgs e) => reviewClock.Tick -= ReadHostSortConnections;

    // Refresh only while status sorting is visible. GET /connections reports
    // the supervisor snapshot; it never opens an SSH connection.
    private async void ReadHostSortConnections(object? sender, object e)
    {
        if (closed || !sidebarOpen || !layout.HostSidebarSortOrder.UsesStatus() || managementBusy ||
            readingHostSortConnections || DateTimeOffset.UtcNow < nextHostSortRead ||
            review is not { } connection || inventory is not { } before) return;

        bool CurrentSnapshot() => IsCurrentReview(connection) && !managementBusy &&
            ReferenceEquals(inventory?.Connections, before.Connections);
        static (string Host, bool Connected, bool Reconnecting, bool Healthy) Indicator(Retained row) =>
            (row.Host, row.Connected, row.Reconnecting, row.Healthy);

        readingHostSortConnections = true;
        nextHostSortRead = DateTimeOffset.UtcNow.AddSeconds(2);
        try
        {
            var rows = await connection.Client.Connections(connection.Token);
            if (!CurrentSnapshot()) return;
            if (!ReferenceEquals(failedHostSortSnapshot, before.Connections) &&
                before.Connections.Select(Indicator).SequenceEqual(rows.Select(Indicator))) return;
            failedHostSortSnapshot = null;
            inventory = inventory! with { Connections = rows };
            RebuildList();
        }
        catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); }
        catch (Exception)
        {
            if (!CurrentSnapshot() || ReferenceEquals(failedHostSortSnapshot, before.Connections)) return;
            failedHostSortSnapshot = before.Connections;
            RebuildList();
        }
        finally { readingHostSortConnections = false; }
    }

    private Retained[]? HostConnectionSnapshot()
    {
        var rows = inventory?.Connections;
        return rows == null || layout.HostSidebarSortOrder.UsesStatus() && ReferenceEquals(rows, failedHostSortSnapshot)
            ? null
            : rows;
    }

    private void UpdateHostSortButton(bool hasSnapshot)
    {
        if (HostSortButton == null) return;
        var order = layout.HostSidebarSortOrder;
        string status = order.UsesStatus() && !hasSnapshot ? " · 状态未知，暂用默认顺序" : "";
        string hint = $"主机排序 · {order.Title()}{status}";
        AutomationProperties.SetHelpText(HostSortButton, hint);
        ToolTipService.SetToolTip(HostSortButton, hint);
    }

    internal void FilterHosts(object sender, TextChangedEventArgs e)
    {
        if (HostList == null) return;
        locatedHost = null;
        RebuildList();
    }

    internal void ResetHostFilters(object sender, RoutedEventArgs e) => ClearHostFilters();

    private void ClearHostFilters()
    {
        hostFilter.Clear();
        locatedHost = null;
        if (Search.Text.Length > 0) Search.Text = "";
        else RebuildList();
    }

    private void RebuildList()
    {
        if (HostList == null) return;
        var snapshot = inventory;
        var connections = HostConnectionSnapshot()?.ToLookup(connection => connection.Host, StringComparer.Ordinal);
        var sortOrder = layout.HostSidebarSortOrder;
        hostDirectory = HostDirectoryView.Build(snapshot?.Hosts ?? [], GroupName, GroupOrder,
            Search.Text, hostFilter, ModePreferences.CollapsedGroups, locatedHost, sortOrder, connections);
        if (snapshot != null)
        {
            var names = snapshot.Hosts.Select(host => host.Name).ToHashSet(StringComparer.Ordinal);
            batchHostNames.IntersectWith(names);
            if (browsedHost != null && !names.Contains(browsedHost)) browsedHost = null;
            if (locatedHost != null && !names.Contains(locatedHost)) locatedHost = null;
        }

        rebuildingHosts = true;
        try
        {
            HostList.Items.Clear();
            bool filtering = HostDirectoryView.IsFiltering(Search.Text, hostFilter);
            UpdateHostSortButton(connections is { Count: > 0 });
            var fields = HostAttributes.All.Where(layout.HostDisplayFields.Contains).ToArray();
            foreach (var group in hostDirectory.Groups)
            {
                HostList.Items.Add(HostGroupHeading(group, filtering));
                if (!group.Expanded) continue;
                foreach (var host in group.Hosts)
                {
                    var retained = connections?[host.Name].FirstOrDefault();
                    string state = retained switch
                    {
                        { Reconnecting: true } => " · 保持连接正在重连",
                        { Connected: true, Healthy: true } => " · 已保留连接",
                        { Connected: true } => " · 保留连接异常",
                        null when sortOrder.UsesStatus() => " · 连接状态未知",
                        not null when sortOrder.UsesStatus() => " · 未保持连接",
                        _ => ""
                    };
                    string detail = (host.Name is "local" or "本机" || host.Name.StartsWith("local:", StringComparison.Ordinal) ? "SSH · " : "") + host.Address + state;
                    var item = new Item(host, detail, HostAttributes.Display(host, fields)) { Connection = retained };
                    HostList.Items.Add(item);
                    if (batchMode)
                    {
                        if (batchHostNames.Contains(host.Name)) HostList.SelectedItems.Add(item);
                    }
                    else if (browsedHost == host.Name) HostList.SelectedItem = item;
                }
            }
            HostFilterButton.Content = hostFilter.ActiveCount == 0 ? "筛选" : $"筛选（{hostFilter.ActiveCount}）";
            HostFieldsButton.Content = fields.Length == 0 ? "显示字段" : $"显示字段（{fields.Length}）";
            HostFilterReset.Visibility = filtering ? Visibility.Visible : Visibility.Collapsed;
            HostFilterCount.Visibility = (filtering || locatedHost != null) && snapshot != null ? Visibility.Visible : Visibility.Collapsed;
            string count = filtering ? $"匹配 {hostDirectory.MatchCount} / {snapshot?.Hosts.Length ?? 0} 台" : "";
            HostFilterCount.Text = locatedHost == null ? count : string.IsNullOrEmpty(count)
                ? $"已定位 {locatedHost}" : $"{count} · 已定位 {locatedHost}";
        }
        finally { rebuildingHosts = false; }
        UpdateHostEmpty();
        UpdateOpenHost();
        SyncPassphraseHosts();
        QueueHostContextSummaries();
    }

    private ListViewItem HostGroupHeading(HostSidebarGroup group, bool filtering)
    {
        var heading = UiTheme.StyleButton(new Button
        {
            Content = $"{(group.Expanded ? "▾" : "▸")}  {group.Title}（{group.Hosts.Length}）",
            Tag = group.Id,
            FontSize = 11.5,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = UiTheme.Text2Brush,
            MinHeight = 26,
            Padding = new Thickness(6, 3, 6, 3),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Left,
            IsEnabled = !filtering
        }, "GhostButtonStyle");
        string state = filtering ? "筛选期间已展开" : group.Expanded ? "收起分组" : "展开分组";
        AutomationProperties.SetName(heading, $"{state} · {group.Title} · {group.Hosts.Length} 台");
        AutomationProperties.SetAutomationId(heading, "HostGroup-" + group.Id);
        ToolTipService.SetToolTip(heading, $"{state} · {group.Title}");
        heading.Click += ToggleHostGroup;
        return new ListViewItem
        {
            Content = heading,
            IsTabStop = false,
            MinHeight = 26,
            Padding = new Thickness(0),
            Margin = new Thickness(2, 6, 2, 1),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Center
        };
    }

    private void ToggleHostGroup(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string id } ||
            HostDirectoryView.IsFiltering(Search.Text, hostFilter)) return;
        // A temporary reveal behaves like its rendered state if the user clicks it.
        var group = hostDirectory.Groups.FirstOrDefault(item => item.Id == id);
        if (group == null) return;
        if (group.Expanded) ModePreferences.CollapsedGroups[id] = true;
        else ModePreferences.CollapsedGroups.Remove(id);
        if (group.Hosts.Any(host => host.Name == locatedHost)) locatedHost = null;
        SaveLayout();
        RebuildList();
        if (HostList.Items.OfType<ListViewItem>().Select(item => item.Content).OfType<Button>()
                .FirstOrDefault(button => Equals(button.Tag, id)) is { } next)
            next.Focus(FocusState.Programmatic);
    }

    internal void ShowHostFilters(object sender, RoutedEventArgs e)
    {
        var fields = new StackPanel { Spacing = 4 };
        var hosts = inventory?.Hosts ?? [];
        foreach (var field in HostAttributes.All)
        {
            var options = new StackPanel { Spacing = 1 };
            var clear = new Button { Content = "清除本字段" };
            AutomationProperties.SetAutomationId(clear, $"HostFilter-{field}-Clear");
            var choices = new List<CheckBox>();
            foreach (var value in hostFilter.Options(field, hosts))
            {
                var choice = new CheckBox { Content = value ?? "未设置", IsChecked = hostFilter.Contains(field, value) };
                AutomationProperties.SetAutomationId(choice, $"HostFilter-{field}-{(value == null ? "Unset" : $"Value-{value}")}");
                choice.Click += (_, _) =>
                {
                    hostFilter.Set(field, value, choice.IsChecked == true);
                    locatedHost = null;
                    clear.IsEnabled = choices.Any(item => item.IsChecked == true);
                    RebuildList();
                };
                choices.Add(choice);
                options.Children.Add(choice);
            }
            if (choices.Count == 0) options.Children.Add(new TextBlock { Text = "没有可选值" });
            clear.IsEnabled = choices.Any(item => item.IsChecked == true);
            clear.Click += (_, _) =>
            {
                hostFilter.Clear(field);
                foreach (var choice in choices) choice.IsChecked = false;
                clear.IsEnabled = false;
                locatedHost = null;
                RebuildList();
            };
            options.Children.Add(clear);
            var expander = new Expander { Header = field.Title(), Content = options, HorizontalAlignment = HorizontalAlignment.Stretch };
            AutomationProperties.SetAutomationId(expander, $"HostFilter-{field}");
            fields.Children.Add(expander);
        }
        new Flyout { Content = new ScrollViewer { Width = 240, MaxHeight = 360, Content = fields } }
            .ShowAt(HostFilterButton);
    }

    internal void ShowHostFields(object sender, RoutedEventArgs e)
    {
        var menu = new MenuFlyout();
        foreach (var field in HostAttributes.All)
        {
            var toggle = new ToggleMenuFlyoutItem { Text = field.Title(), IsChecked = layout.HostDisplayFields.Contains(field) };
            AutomationProperties.SetAutomationId(toggle, $"HostField-{field}");
            toggle.Click += (_, _) =>
            {
                if (toggle.IsChecked) layout.HostDisplayFields.Add(field);
                else layout.HostDisplayFields.Remove(field);
                SaveLayout();
                RebuildList();
            };
            menu.Items.Add(toggle);
        }
        menu.Items.Add(new MenuFlyoutSeparator());
        var reset = new MenuFlyoutItem { Text = "全部隐藏", IsEnabled = layout.HostDisplayFields.Count > 0 };
        AutomationProperties.SetAutomationId(reset, "HostFieldsReset");
        reset.Click += (_, _) =>
        {
            layout.HostDisplayFields.Clear();
            SaveLayout();
            RebuildList();
        };
        menu.Items.Add(reset);
        menu.ShowAt(HostFieldsButton);
    }

    private void UpdateHostEmpty()
    {
        if (HostEmpty == null) return;
        bool hasVisibleHosts = HostList.Items.OfType<Item>().Any();
        HostEmpty.Visibility = hasVisibleHosts ? Visibility.Collapsed : Visibility.Visible;
        HostEmpty.Text = finding != null && inventory == null ? "正在读取主机…" :
            inventory == null ? "刷新以连接本地 daemon" :
            inventory.Hosts.Length == 0 ? "新增主机或导入 SSH 配置" :
            hostDirectory.MatchCount == 0 ? "没有匹配的主机" : "所有分组均已折叠，可选一个分组展开";
    }

    private bool hostSearchComposing;

    internal void HostSearchKey(object sender, KeyRoutedEventArgs e)
    {
        // Esc is handled by the workspace overlay before the search box sees it.
        if (batchMode || hostSearchComposing || Held(VirtualKey.Control) ||
            Held(VirtualKey.Menu) || Held(VirtualKey.Shift)) return;
        if (e.Key is VirtualKey.Up or VirtualKey.Down)
        {
            var rows = HostList.Items.OfType<Item>().ToList();
            int index = HostDirectoryView.MoveSelection(HostList.SelectedItem is Item selected ? rows.IndexOf(selected) : -1,
                e.Key == VirtualKey.Up ? -1 : 1, rows.Count);
            if (index < 0) return;
            e.Handled = true;
            HostList.SelectedItem = rows[index];
            HostList.ScrollIntoView(rows[index]);
        }
        if (e.Key == VirtualKey.Enter && HostList.SelectedItem is Item item)
        {
            e.Handled = true;
            OpenTerminal(item.Host, alwaysNew: false);
        }
    }

    internal void ChooseHost(object sender, SelectionChangedEventArgs e)
    {
        if (rebuildingHosts) return;
        if (batchMode)
        {
            foreach (var item in e.RemovedItems.OfType<Item>()) batchHostNames.Remove(item.Host.Name);
            foreach (var item in e.AddedItems.OfType<Item>()) batchHostNames.Add(item.Host.Name);
        }
        // A heading is a control, not a selectable SSH target. Use the previous host
        // if ListView moved its selection onto a heading via pointer or keyboard.
        var invalid = e.AddedItems.OfType<ListViewItem>().ToArray();
        if (invalid.Length > 0)
        {
            rebuildingHosts = true;
            try
            {
                if (batchMode)
                    foreach (var heading in invalid) HostList.SelectedItems.Remove(heading);
                else HostList.SelectedItem = HostList.Items.OfType<Item>().FirstOrDefault(row => row.Host.Name == browsedHost);
            }
            finally { rebuildingHosts = false; }
        }
        if (!batchMode)
        {
            browsedHost = (HostList.SelectedItem as Item)?.Host.Name;
            if (browsedHost != null) localShellSelected = false;
            // A result located by Save or the palette is temporary. Do not leave
            // its name above a different selection or write back filter changes.
            if (locatedHost != null && browsedHost != null && locatedHost != browsedHost)
            {
                if (HostManagementNotice.Text == $"已保存 {locatedHost}")
                    HostManagementNotice.Text = "";
                locatedHost = null;
                if (HostDirectoryView.IsFiltering(Search.Text, hostFilter) ||
                    ModePreferences.CollapsedGroups.ContainsValue(true))
                    DispatcherQueue.TryEnqueue(() => { if (!closed && locatedHost == null) RebuildList(); });
                else
                {
                    HostFilterCount.Visibility = Visibility.Collapsed;
                    HostFilterCount.Text = "";
                }
            }
        }
        UpdateOpenHost();
        QueueHostContextSummaries();
    }

    internal void HostRowChanged(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue)
        {
            args.ItemContainer.ContextFlyout = null;
            ToolTipService.SetToolTip(args.ItemContainer, null);
            args.ItemContainer.ClearValue(AutomationProperties.NameProperty);
            args.ItemContainer.ClearValue(AutomationProperties.HelpTextProperty);
            return;
        }
        if (args.Item is not Item item) return;
        AutomationProperties.SetName(args.ItemContainer, item.Label);
        SetHostContextHint(args.ItemContainer, item);
        var menu = new MenuFlyout();
        var open = new MenuFlyoutItem();
        var newTab = new MenuFlyoutItem { Text = "在新标签中打开" };
        var right = new MenuFlyoutItem { Text = "向右分屏" };
        var below = new MenuFlyoutItem { Text = "向下分屏" };
        var tunnel = new MenuFlyoutItem { Text = "新建隧道…" };
        var tunnels = new MenuFlyoutItem { Text = "查看隧道" };
        var execute = new MenuFlyoutItem { Text = "执行命令…" };
        var files = new MenuFlyoutItem { Text = "查看文件" };
        var ping = new MenuFlyoutItem { Text = "检查连通性…" };
        var edit = new MenuFlyoutItem { Text = "编辑主机" };
        var context = new MenuFlyoutItem { Text = HostContextCopy.ContextLabel + "…" };
        AutomationProperties.SetAutomationId(context, "SidebarHostContext");
        var retain = new MenuFlyoutItem { Text = "保持连接" };
        var fingerprint = new MenuFlyoutItem { Text = "核对指纹" };
        var trust = new MenuFlyoutItem { Text = "移除 OpenSSH 信任记录…" };
        var remove = new MenuFlyoutItem { Text = "删除主机", Foreground = UiTheme.RiskHighBrush };
        AutomationProperties.SetAutomationId(edit, "SidebarContextEdit");
        AutomationProperties.SetAutomationId(retain, "SidebarContextRetain");
        AutomationProperties.SetAutomationId(fingerprint, "SidebarContextFingerprint");
        AutomationProperties.SetAutomationId(trust, "SidebarContextSystemTrust");
        AutomationProperties.SetAutomationId(remove, "SidebarContextDelete");
        var original = client;
        AutomationProperties.SetAutomationId(newTab, "SidebarContextNewTab");
        AutomationProperties.SetAutomationId(right, "SidebarContextRight");
        AutomationProperties.SetAutomationId(below, "SidebarContextBelow");
        AutomationProperties.SetAutomationId(tunnel, "SidebarContextTunnel");
        AutomationProperties.SetAutomationId(tunnels, "SidebarContextTunnels");
        AutomationProperties.SetAutomationId(execute, "SidebarContextExecute");
        AutomationProperties.SetAutomationId(files, "SidebarContextFiles");
        AutomationProperties.SetAutomationId(ping, "SidebarContextPing");
        menu.Items.Add(open);
        menu.Items.Add(newTab);
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(right);
        menu.Items.Add(below);
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(tunnel);
        menu.Items.Add(tunnels);
        menu.Items.Add(execute);
        menu.Items.Add(files);
        menu.Items.Add(ping);
        menu.Items.Add(new MenuFlyoutSeparator());
        if (original?.HasHostContext() == true) menu.Items.Add(context);
        menu.Items.Add(edit);
        menu.Items.Add(retain);
        menu.Items.Add(fingerprint);
        menu.Items.Add(trust);
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(remove);
        menu.Opening += (_, _) =>
        {
            bool existing = FindTerminalTab(item.Host) != null;
            open.Text = existing ? "返回终端" : "连接";
            open.IsEnabled = existing || CanOpenNewTerminal();
            newTab.IsEnabled = CanOpenNewTerminal();
            right.IsEnabled = below.IsEnabled = newTab.IsEnabled && currentPane is { IsLocal: true };
            tunnel.IsEnabled = TunnelCapable && !tunnelBusy;
            execute.IsEnabled = ExecutionCapable;
            bool live = original != null && original == client && !managementBusy;
            tunnels.IsEnabled = live && !batchMode;
            ping.IsEnabled = live && !batchMode;
            bool retained = IsRetained(item.Host.Name);
            retain.Text = retained ? "解除保持" : "保持连接";
            retain.IsEnabled = live && (retained || CanOpenNewTerminal());
            fingerprint.IsEnabled = live && Supports("hosts.fingerprint") &&
                item.Host.Name is not ("." or "..");
            bool canWrite = live && Supports("hosts.write");
            edit.IsEnabled = canWrite;
            context.IsEnabled = live && original?.HasHostContext() == true;
            remove.IsEnabled = canWrite && item.Host.Name is not ("." or ".." or "import");
            trust.IsEnabled = live && original!.Endpoint.IsLoopback &&
                Supports("known-hosts.system-forget") && MayOpenServiceTools;
        };
        open.Click += (_, _) => OpenTerminal(item.Host, alwaysNew: false);
        newTab.Click += (_, _) => OpenTerminal(item.Host, alwaysNew: true);
        right.Click += (_, _) => SplitPane(item.Host, right: true);
        below.Click += (_, _) => SplitPane(item.Host, right: false);
        tunnel.Tag = item.Host;
        tunnel.Click += (_, _) => CreateTunnelForHost(tunnel, new RoutedEventArgs());
        tunnels.Click += (_, _) =>
        {
            if (original != null && original == client && !managementBusy && !batchMode)
                OpenTunnelsForHost(item.Host);
        };
        execute.Tag = item.Host;
        execute.Click += (_, _) => ShowExecutionForHost(item.Host);
        files.Click += (_, _) => OpenFilesForHost(item.Host);
        ping.Click += (_, _) =>
        {
            if (original != null && original == client && !managementBusy && !batchMode)
                ShowHostPing(item.Host);
        };
        context.Click += async (_, _) =>
        {
            if (original == client && original?.HasHostContext() == true && !managementBusy)
                await OpenHostContext(item.Host);
        };
        edit.Click += async (_, _) =>
        {
            if (original != null && original == client && !managementBusy)
                await EditHostEntry(item.Host);
        };
        retain.Click += async (_, _) =>
        {
            if (original != null && original == client && !managementBusy)
                await ToggleRetainedForHost(item.Host);
        };
        fingerprint.Click += async (_, _) =>
        {
            if (original != null && original == client && !managementBusy)
                await ShowFingerprintForHost(item.Host);
        };
        trust.Click += async (_, _) =>
        {
            if (original != null && original == client && MayOpenServiceTools && !managementBusy)
                await ReviewSystemTrust(item.Host, original);
        };
        remove.Click += async (_, _) =>
        {
            if (original != null && original == client && !managementBusy)
                await DeleteHostEntry(item.Host);
        };
        args.ItemContainer.ContextFlyout = menu;
    }
}
