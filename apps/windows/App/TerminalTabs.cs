using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Windowing;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private sealed class TerminalTabGroup(TabViewItem item, DaemonClient source, RegisteredTerminalTarget? target)
    {
        internal TabViewItem Item { get; } = item;
        internal DaemonClient Source { get; } = source;
        internal RegisteredTerminalTarget? Target { get; } = target;
        internal TerminalTabWorkspace Workspace { get; } = target is { } registered
            ? TerminalTabWorkspace.Registered(registered.Binding) : TerminalTabWorkspace.Local(source.DiscoveryInstanceId);
        internal PaneLayout Layout = null!;
        internal TerminalPane Active = null!;
        internal long LastActive;
    }

    private sealed class TerminalPane(HostEntry? host, int number, int id, PtySession session, TerminalTabGroup group, DaemonClient source)
    {
        internal HostEntry? Host { get; } = host;
        internal bool IsShell => Session.Kind == TerminalKind.LocalShell;
        internal string Address => Host?.Address ?? LocalShellNotice;
        internal int Number { get; } = number;
        internal PtySession Session { get; } = session;
        internal TerminalTabGroup Group { get; } = group;
        internal TerminalSurface View { get; } = new();
        internal int ViewId { get; } = id;
        internal DaemonClient Source { get; } = source;
        internal SharedHostRoute? ExecutionRoute { get; set; }
        internal TopologyHostBinding? TopologyRoute { get; init; }
        internal RegisteredTerminalTarget? RegisteredTarget { get; init; }
        internal bool IsLocal => RegisteredTarget == null;
        internal string TargetLabel => RegisteredTarget is { } registered ?
            $"{registered.Binding.Alias} / {Session.Target}" : Session.Target;
        internal TerminalFileWorkspace Files { get; } = new();
        internal Guid CredentialPaneId { get; } = Guid.NewGuid();
        internal TerminalCredentialActions CredentialActions { get; } = new(GetTickCount64);
        internal TerminalCredentialAdapter? CredentialAdapter { get; set; }
        internal string SourceLabel => RegisteredTarget is { } registered ? $"登记「{registered.Binding.Alias}」" : "本机";
        internal string ScopedTargetLabel => IsLocal && !IsShell ? $"{SourceLabel} · {TargetLabel}" : TargetLabel;
        internal string Label => $"{ScopedTargetLabel} · {Number}";
        internal bool CanReturn => Session.State is PtyState.Connecting or PtyState.Connected or PtyState.Streaming;
        internal Task Pump = Task.CompletedTask;
        internal (ushort Columns, ushort Rows, uint CellWidth, uint CellHeight) Size;
        internal PtyState? PreviousState;
        internal long LastActive, LastDrawn, Seen;
        internal string? Warning, RenderError;
        internal bool LocalSelection;
    }

    private readonly List<TerminalTabGroup> tabs = [];
    private IEnumerable<TerminalPane> Panes => tabs.SelectMany(group => group.Layout.Panes);
    private readonly List<Task> closingPanes = [];
    private readonly Queue<string> history = new();
    private readonly DispatcherTimer redraw = new() { Interval = TimeSpan.FromMilliseconds(16) };
    private TerminalPane? currentPane;
    private PtySession? remote => currentPane?.Session;
    private long activation;
    private int nextTabId, nextPaneId;
    private bool updatingTabs, closeDialog, exiting;
    private string demoBytes = "等待输入";
    private string? demoError;

    private void BindRemote()
    {
        redraw.Tick += (_, _) => PresentTabs();
        AppWindow.Closing += HandleMainWindowClosing;
        BindTerminalTabReordering();
    }

    private TerminalPane? FindTerminalTab(HostEntry host) => Panes
        .Where(tab => tab.IsLocal && tab.Source == client && tab.Host is { } profile && tab.CanReturn && !host.ChangesConnection(profile))
        .MaxBy(tab => tab.LastActive);

    internal void DoubleOpen(object sender, DoubleTappedRoutedEventArgs e)
    {
        for (var element = e.OriginalSource as DependencyObject; element != null && element != HostList;
             element = VisualTreeHelper.GetParent(element))
        {
            if (element is not ListViewItem container) continue;
            if (HostList.ItemFromContainer(container) is Item item)
                OpenTerminal(item.Host, alwaysNew: false);
            return;
        }
    }

    internal void OpenSelected(object sender, RoutedEventArgs e)
    {
        if (localShellSelected) OpenLocalShell(alwaysNew: false);
        else if (HostList.SelectedItem is Item item) OpenTerminal(item.Host, alwaysNew: false);
    }

    internal void OpenSelectedInNewTab(object sender, RoutedEventArgs e)
    {
        if (localShellSelected) OpenLocalShell(alwaysNew: true);
        else if (HostList.SelectedItem is Item item) OpenTerminal(item.Host, alwaysNew: true);
    }

    private void PopulateNewTerminalMenu(object sender, object e)
    {
        NewTerminalMenu.Items.Clear();
        bool canOpen = CanOpenNewTerminal();
        if (currentPane is not { IsLocal: false })
        {
            var local = new MenuFlyoutItem { Text = "本机 · 新建 Shell 进程", IsEnabled = canOpen };
            AutomationProperties.SetAutomationId(local, "NewLocalTerminal");
            ToolTipService.SetToolTip(local, LocalShellNotice);
            var menuSource = client;
            local.Click += (_, _) =>
            {
                if (client != menuSource) { SetStatusMessage("服务已变化，请重新打开新建菜单。"); return; }
                OpenLocalShell(alwaysNew: true);
            };
            NewTerminalMenu.Items.Add(local);
            NewTerminalMenu.Items.Add(EnvironmentMenuEntry("新建本机环境终端…", "NewTerminalEnvironment", menuSource));
            NewTerminalMenu.Items.Add(new MenuFlyoutSeparator());
        }
        if (currentPane is { RegisteredTarget: not null } registered)
        {
            var currentItem = new MenuFlyoutItem
            {
                Text = $"为 {registered.TargetLabel} 新建终端",
                Icon = new FontIcon { Glyph = "\uE710" },
                IsEnabled = registered.CanReturn
            };
            AutomationProperties.SetAutomationId(currentItem, "NewTerminalCurrentHost");
            currentItem.Click += async (_, _) => await OpenAnotherRegisteredPane(registered, split: false);
            NewTerminalMenu.Items.Add(currentItem);
            NewTerminalMenu.Items.Add(new MenuFlyoutSeparator());
        }
        else if (currentPane is { IsShell: true, Session.Alias: not "local" } shell)
        {
            var another = new MenuFlyoutItem
            {
                Text = $"新开 {shell.Session.Alias} 进程", IsEnabled = canOpen && shell.Source == client
            };
            AutomationProperties.SetAutomationId(another, "NewTerminalCurrentEnvironment");
            another.Click += (_, _) => ReopenLocalShell(shell);
            NewTerminalMenu.Items.Add(another);
            NewTerminalMenu.Items.Add(new MenuFlyoutSeparator());
        }
        else if (currentPane is { Host: not null } tab &&
            inventory?.Hosts.FirstOrDefault(host => host.Name == tab.Host?.Name) is { } currentProfile)
        {
            var currentItem = new MenuFlyoutItem
            {
                Text = $"为 {currentProfile.Name} 新建终端",
                Icon = new FontIcon { Glyph = "\uE710" },
                IsEnabled = canOpen
            };
            AutomationProperties.SetAutomationId(currentItem, "NewTerminalCurrentHost");
            currentItem.Click += (_, _) => OpenTerminal(currentProfile, alwaysNew: true);
            NewTerminalMenu.Items.Add(currentItem);
            NewTerminalMenu.Items.Add(new MenuFlyoutSeparator());
        }

        var groups = inventory?.Hosts
            .GroupBy(host => host.Group)
            .OrderBy(group => GroupOrder(group.Key))
            .ThenBy(group => GroupName(group.Key))
            .ToArray() ?? [];
        if (groups.Length == 0)
        {
            NewTerminalMenu.Items.Add(new MenuFlyoutItem
            {
                Text = "还没有保存的主机",
                IsEnabled = false
            });
        }
        else
        {
            for (int i = 0; i < groups.Length; i++)
            {
                if (i > 0) NewTerminalMenu.Items.Add(new MenuFlyoutSeparator());
                foreach (var host in groups[i].OrderBy(item => item.Name))
                {
                    var hostItem = new MenuFlyoutItem
                    {
                        Text = $"SSH · {host.Name}  ·  {host.Address}",
                        Icon = new FontIcon { Glyph = "\uE756" },
                        IsEnabled = canOpen
                    };
                    AutomationProperties.SetAutomationId(hostItem, $"NewTerminalHost-{host.Name}");
                    hostItem.Click += (_, _) => OpenTerminal(host, alwaysNew: true);
                    NewTerminalMenu.Items.Add(hostItem);
                }
            }
        }

        NewTerminalMenu.Items.Add(new MenuFlyoutSeparator());
        var searchItem = new MenuFlyoutItem
        {
            Text = "搜索主机…",
            Icon = new FontIcon { Glyph = "\uE721" }
        };
        AutomationProperties.SetAutomationId(searchItem, "NewTerminalSearchHosts");
        searchItem.Click += (_, _) => SetHostSidebar(true, focusSearch: true);
        NewTerminalMenu.Items.Add(searchItem);

        var createItem = new MenuFlyoutItem
        {
            Text = "新增主机…",
            Icon = new FontIcon { Glyph = "\uE968" },
            IsEnabled = HostCreateItem.IsEnabled
        };
        AutomationProperties.SetAutomationId(createItem, "NewTerminalAddHost");
        createItem.Click += (_, _) => CreateHost(sender, new RoutedEventArgs());
        NewTerminalMenu.Items.Add(createItem);
    }

    private void NewTerminalTab()
    {
        if (closeDialog || exiting) return;
        if (currentPane is { } tab && TerminalPage.Visibility == Visibility.Visible)
        {
            if (!tab.IsLocal)
            {
                _ = OpenAnotherRegisteredPane(tab, split: false);
                return;
            }
            if (tab.IsShell) { ReopenLocalShell(tab); return; }
            // Use the current saved profile if the host changed since opening.
            var profile = inventory?.Hosts.FirstOrDefault(host => host.Name == tab.Host?.Name);
            if (profile != null)
            {
                OpenTerminal(profile, alwaysNew: true);
                return;
            }
        }
        else if (sidebarOpen && localShellSelected) { OpenLocalShell(alwaysNew: true); return; }
        else if (sidebarOpen && HostList.SelectedItem is Item item)
        {
            OpenTerminal(item.Host, alwaysNew: true);
            return;
        }
        SetHostSidebar(true, focusSearch: true);
    }

    private void OpenTerminal(HostEntry profile, bool alwaysNew)
    {
        if (closed || exiting || closeDialog) return;
        if (!alwaysNew && FindTerminalTab(profile) is { } existing)
        {
            SelectTerminalTab(existing);
            return;
        }
        CreatePane(profile);
    }

    private void CreatePane(HostEntry profile, TerminalPane? split = null, bool right = false,
        TopologyHostBinding? topologyRoute = null, Guid? topologyInstance = null)
    {
        if (closed || exiting || closeDialog) return;
        if (client is not { } source || !CanOpenNewTerminal())
        {
            if (!remotePage) Bytes.Text = "执行已暂停或 daemon 尚未就绪";
            return;
        }

        try { MountTerminalPane(source, profile, split, right, topologyRoute, topologyInstance); }
        catch (Exception ex)
        {
            if (!remotePage && !TerminalContentVisible) WorkspaceHostNotice.Text = ex.Message;
            else if (sidebarOpen) HostManagementNotice.Text = ex.Message;
            else Bytes.Text = ex.Message;
        }
    }

    private void MountTerminalPane(DaemonClient source, HostEntry? profile, TerminalPane? split = null, bool right = false,
        TopologyHostBinding? topologyRoute = null, Guid? topologyInstance = null, RegisteredTerminalTarget? registered = null,
        string localEnvironment = "local")
    {
        if (split != null && (split.Source != source || split != currentPane || !Panes.Contains(split)))
            throw new InvalidOperationException("原窗格或服务已变化，请重新选择分屏目标。");
        VtSession? vt = null;
        try
        {
            if (version.Length == 0) (version, _) = Ghostty.Inspect();
            vt = new VtSession(columns, rows);
            var px = Math.Max(1u, cellWidthPx);
            var py = Math.Max(1u, cellHeightPx);
            vt.Resize(columns, rows, px, py);
            var session = profile == null
                ? new PtySession(localEnvironment, vt, columns, rows, TerminalKind.LocalShell, source.DiscoveryInstanceId)
                : new PtySession(profile.Name, vt, columns, rows);
            var group = split?.Group ?? new TerminalTabGroup(CreateTerminalTab(), source, registered);
            var sameHost = Panes.Where(tab => tab.Source == source && tab.Session.Kind == session.Kind && tab.Session.Alias == session.Alias &&
                tab.RegisteredTarget?.Binding.Alias == registered?.Binding.Alias);
            int number = sameHost.Select(tab => tab.Number).DefaultIfEmpty().Max() + 1;
            var created = new TerminalPane(profile, number, ++nextPaneId, session, group, source)
            {
                Size = (columns, rows, px, py),
                TopologyRoute = topologyRoute,
                RegisteredTarget = registered
            };
            created.View.Visibility = Visibility.Collapsed;
            BindSurface(created.View, created);
            TerminalLayoutHost.Children.Add(created.View);
            var leaf = new PaneLeaf(created);
            if (split == null)
            {
                group.Layout = leaf;
                group.Active = created;
                AutomationProperties.SetAutomationId(group.Item, $"TerminalSessionTab{++nextTabId}");
                group.Item.Tag = group;
                AddTerminalTabMenu(group);
                InvalidateTerminalTabMoves();
                tabs.Add(group);
                SshTabs.TabItems.Add(group.Item);
            }
            else
            {
                InvalidateTerminalTabMoves();
                group.Layout = group.Layout.Replace(split, new PaneBranch(right, new PaneLeaf(split), leaf));
                InvalidatePaneLayout(group);
            }
            vt = null;
            session.Error += message => DispatcherQueue.TryEnqueue(() =>
            {
                if (!closed && Panes.Contains(created))
                    WarnTab(created, $"请核对当前行，勿直接重发 · {message}");
            });
            created.Pump = ObserveTab(created, source, topologyRoute, topologyInstance, inventory?.Hosts ?? []);
            redraw.Start();
            SelectTerminalTab(created);
            PresentTabs();
        }
        finally { vt?.Dispose(); }
    }

    private async Task ObserveTab(TerminalPane tab, DaemonClient source, TopologyHostBinding? topologyRoute,
        Guid? topologyInstance, HostEntry[] openedHosts)
    {
        try
        {
            if (tab.Host == null)
            {
                await Task.Run(() => tab.Session.Run(source));
                return;
            }
            SharedHostRoute? route = topologyRoute == null ? null :
                ExecutionModel.ResolveEntryRoute(tab.Host, null, topologyRoute.Profiles, topologyRoute.Proxies);
            if (tab.IsLocal && topologyRoute == null && source.Supports("terminal.bound_route"))
            {
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
                try
                {
                    var proxies = await source.Proxies(timeout.Token);
                    route = ExecutionModel.ResolveEntryRoute(tab.Host, null, openedHosts, proxies);
                    if (route != null)
                        topologyInstance = await source.BoundTerminalInstance(timeout.Token, source.DiscoveryInstanceId);
                }
                catch (Exception)
                {
                    // Older or limited daemons can still open an ordinary terminal. The toolbar
                    // will require explicit selection if the pane has no verified route.
                    route = null;
                }
            }
            tab.ExecutionRoute = route;
            if (closed || !Panes.Contains(tab) || !tab.CanReturn) return;
            await Task.Run(() => tab.Session.Run(source, expectedRoute: route?.Expectation,
                expectedInstance: topologyInstance, registered: tab.RegisteredTarget));
        }
        catch (Exception ex)
        {
            if (closed || !Panes.Contains(tab)) return;
            var status = tab.Session.HttpStatus;
            WarnTab(tab, status switch
            {
                HttpStatusCode.Conflict when tab.IsShell => "本机服务实例已变化，请刷新后新建 Shell 进程。",
                HttpStatusCode.BadRequest or HttpStatusCode.NotFound or HttpStatusCode.PreconditionFailed
                    when tab.IsShell && tab.Session.Alias != "local" =>
                        $"无法打开环境 {tab.Session.Alias}，请刷新环境清单后重选。",
                HttpStatusCode.NotFound when tab.IsShell => DaemonClient.LocalUnsupported,
                HttpStatusCode.Conflict when !tab.IsLocal => RegisteredTerminalTarget.Changed,
                HttpStatusCode.PreconditionFailed or HttpStatusCode.NotFound when !tab.IsLocal =>
                    RegisteredTerminalTarget.Unavailable,
                HttpStatusCode.Unauthorized when !tab.IsLocal => "登记终端认证已失效，请刷新登记服务后重新选择。",
                HttpStatusCode.Conflict when tab.ExecutionRoute != null => "主机路由或 daemon 实例已变化，请重新选择主机。",
                HttpStatusCode.Unauthorized => "认证已失效，正在重新发现。请手动重开终端。",
                HttpStatusCode.TooManyRequests => "达到速率或会话上限，请稍后再试",
                HttpStatusCode.Forbidden => "请求被拒绝，请检查执行暂停状态与主机权限",
                _ => $"连接中断，未确认的输入不会重发 · {ex.Message}"
            });
            if (tab.IsLocal && status == HttpStatusCode.Unauthorized && client == source) _ = DiscoverHosts();
        }
        finally
        {
            if (!closed && Panes.Contains(tab)) PresentTabs();
        }
    }

    private void SelectTerminalTab(TerminalPane? tab, bool show = true)
    {
        if (closed || exiting) return;
        SelectTerminalItem(tab?.Group.Item ?? DemoTab);
        SetCurrentPane(tab);
        if (show) Page(TerminalPage);
    }

    private void SelectTerminalItem(TabViewItem item)
    {
        updatingTabs = true;
        try { SshTabs.SelectedItem = item; }
        finally { updatingTabs = false; }
    }

    private void TerminalTabChanged(object sender, SelectionChangedEventArgs e)
    {
        if (updatingTabs || closed || exiting || DemoTab == null || Input == null ||
            SshTabs.SelectedItem is not TabViewItem item) return;
        SetCurrentPane((item.Tag as TerminalTabGroup)?.Active);
        if (!remotePage) FocusTerminal();
    }

    private void SetCurrentPane(TerminalPane? tab)
    {
        if (currentPane == tab) return;
        InvalidateTerminalCredentialPresentation();
        CloseCommandPanels(false);
        if (currentPane?.Session.Vt is { } leavingVt)
        {
            leavingVt.SetCommandHighlight(null);
            commandCopyCenter.Cancel(CopySourceIdFor(leavingVt));
        }
        if (currentPane == null) demoBytes = Bytes.Text;
        LeaveTerminalInput();
        EndPointerGesture();
        var previous = currentPane;
        InputLayer.Children.Clear();
        currentPane = tab;
        if (tab != null)
        {
            tab.Group.Active = tab;
            tab.Group.LastActive = tab.LastActive = ++activation;
        }
        frame = null;
        selection = null;
        RenderPaneLayout();
        PaintPaneHeader(previous);
        PaintPaneHeader(tab);
        if (previous != null)
        {
            previous.View.Preview.Invalidate();
            UpdateTabHeader(previous);
        }
        if (tab != null) UpdateTabHeader(tab);
        ReplaceTerminalInput();
        SyncTerminalControls();
        ApplyLayout();
        SyncFiles();
        SyncGrips();
        if (!remotePage)
        {
            LayoutTerminal(force: true);
            Refresh(true);
            MarkTabRead();
        }
        UpdateFocus();
        UpdateActivity();
        UpdateOpenHost();
    }

    private void SyncTerminalControls()
    {
        bool offline = currentPane == null;
        ExecuteButton.IsEnabled = currentPane is not { IsShell: true } || currentPane.Session.Writable && currentPane.Source == client;
        TerminalLayoutHost.Visibility = TerminalContentVisible ? Visibility.Visible : Visibility.Collapsed;
        FootStatus.Visibility = TerminalContentVisible && AttentionBar.Visibility != Visibility.Visible
            ? Visibility.Visible : Visibility.Collapsed;
        demoSurface.Visibility = OfflineDemoBanner.Visibility = offline && offlineDemoOpen ? Visibility.Visible : Visibility.Collapsed;
        UpdateResidentTarget();
        BytesLabel.Text = offline ? "输入字节" : currentPane!.IsShell ? "本机" : "SSH";
        Reload.Visibility = Alternate.Visibility = Events.Visibility = offline && offlineDemoOpen ? Visibility.Visible : Visibility.Collapsed;
        SplitTerminal.Visibility = Disconnect.Visibility = offline ? Visibility.Collapsed : Visibility.Visible;
        if (!offline) Disconnect.Content = remote!.State switch
        {
            PtyState.Closed => currentPane!.Group.Layout is PaneBranch ? "关闭窗格" : "关闭标签",
            PtyState.Connecting => "取消连接",
            _ => "断开"
        };
        MouseMode.Content = offline ? "鼠标上报" : "本地选区";
        MouseMode.IsChecked = offline ? mouse : currentPane!.LocalSelection;
        ToolTipService.SetToolTip(MouseMode, offline ? "捕获鼠标按键，按住 Shift 临时拖选" : "启用后不向远端上报鼠标");
        ToolTipService.SetToolTip(Bytes, currentPane?.Warning);
        AutomationProperties.SetHelpText(Bytes, offline ? Log.Text : "");
        Bytes.Text = currentPane is { } tab ? TabStatus(tab) : demoBytes;
        Input.IsEnabled = AcceptInput;
        ShowTerminalError(offline ? demoError : currentPane!.RenderError);
    }

    private void ShowTerminalError(string? message)
        => activeSurface.ShowError(message);

    private static string Phase(PtyState state) => state switch
    {
        PtyState.Connecting => "正在连接",
        PtyState.Connected => "SSH 已连接，等待输出",
        PtyState.Streaming => "已收到远端输出",
        PtyState.Draining => "服务正在关闭，接收尾部输出",
        PtyState.Closing => "正在关闭",
        _ => "已关闭"
    };

    private static string TabStatus(TerminalPane tab) => tab.Warning == null ?
        tab.IsShell && tab.Session.Writable ? LocalShellNotice : Phase(tab.Session.State) :
        tab.Session.State == PtyState.Closed ? $"已关闭 · {tab.Warning}" : tab.Warning;

    private void UpdateTabHeader(TerminalPane tab)
    {
        var group = tab.Group;
        var activePane = group.Active;
        int count = group.Layout.Panes.Count();
        bool unread = group.Layout.Panes.Any(pane => pane.Session.Received > pane.Seen && (pane != currentPane || remotePage));
        // PW27: a local name replaces the display label only; the real target stays in the tooltip.
        string title = TabTitle(group, activePane, count);
        if (unread) title += " •";
        if (!Equals(group.Item.Header, title)) group.Item.Header = title;
        string endpoint = activePane.IsShell ? activePane.ScopedTargetLabel :
            $"{activePane.ScopedTargetLabel} · {activePane.Address}";
        AutomationProperties.SetName(group.Item, title);
        AutomationProperties.SetHelpText(group.Item, endpoint);
        ToolTipService.SetToolTip(group.Item, tabNames.TryGetValue(group, out var named) && named.Length > 0
            ? $"{named} · {endpoint} · {TabStatus(activePane)}"
            : $"{endpoint} · {TabStatus(activePane)}");
        PaintPaneHeader(tab);
    }

    private void MarkTabRead()
    {
        if (currentPane is not { } tab) return;
        tab.Seen = tab.Session.Received;
        UpdateTabHeader(tab);
    }

    private void Warn(string message)
    {
        if (currentPane is { } tab) WarnTab(tab, message);
        else Bytes.Text = message;
    }

    private void WarnTab(TerminalPane tab, string message)
    {
        tab.Warning = message;
        UpdateTabHeader(tab);
        if (currentPane != tab) return;
        Bytes.Text = TabStatus(tab);
        ToolTipService.SetToolTip(Bytes, message);
        UpdateActivity();
    }

    private void PresentTabs()
    {
        if (closed || exiting) return;
        bool live = false;
        foreach (var tab in Panes)
        {
            var state = tab.Session.State;
            live |= state != PtyState.Closed;
            if (tab.PreviousState != state)
            {
                tab.PreviousState = state;
                if (tab.IsLocal && tab.Host != null && tab.Source == client && state is (PtyState.Connected or PtyState.Streaming))
                    RememberRecentHost(tab.Source, tab.Host);
                if (tab.IsShell && tab.Source == client && tab.Session.Writable) RememberLocalEnvironment(tab);
                if (state == PtyState.Closed)
                {
                    tab.Files.Remote.Reading?.Cancel();
                    tab.Files.Transfer?.Stop.Cancel();
                }
                if (history.Count == 32) history.Dequeue();
                history.Enqueue($"{DateTime.Now:HH:mm:ss}    {tab.Label}    {TabStatus(tab)}    {tab.Session.Id}");
                UpdateTabHeader(tab);
                if (currentPane == tab)
                {
                    if (!tab.Session.Writable) CancelComposition();
                    SyncTerminalControls();
                    if (tab.Session.Writable && !remotePage && !focused &&
                        FocusManager.GetFocusedElement(Root.XamlRoot) is not TextBox and not ListViewItem) FocusTerminal();
                    UpdateFocus();
                    UpdateActivity();
                    SyncFiles();
                }
                else if (state == PtyState.Closed && currentPane is { IsShell: true }) SyncFiles();
                UpdateOpenHost();
            }
            var received = tab.Session.Received;
            if (tab.LastDrawn == received) continue;
            tab.LastDrawn = received;
            if (tab == currentPane && !remotePage)
            {
                tab.Seen = received;
                selection = null;
                Refresh();
                UpdateTerminalDirectoryButton();
            }
            else if (tab == currentPane && ActivityPage.Visibility == Visibility.Visible &&
                ReviewTabs.SelectedIndex == ActivityPaneIndex)
                UpdateActivity();
            else if (!remotePage && tab.Group == currentPane?.Group)
                RefreshPassivePane(tab);
            UpdateTabHeader(tab);
        }
        if (!live) redraw.Stop();
    }

    private void EndTerminalConnections()
    {
        foreach (var tab in Panes) tab.Session.Dispose();
    }

    private async Task ReleasePane(TerminalPane tab)
    {
        try
        {
            try { NotifyPaneClosing(tab.Session, false); } catch { }
            tab.Files.Close();
            // A removed background pane no longer participates in PresentTabs.
            // Invalidate any visible local browser borrowing its SSH attachment.
            if (!closed && !exiting && !tab.IsShell && currentPane is { IsShell: true }) SyncFiles();
            PaintWorkspaceTransfers();
            TerminalLayoutHost.Children.Remove(tab.View);
            tab.View.Dispose();
            tab.Session.Dispose();
            try { await tab.Pump; } catch { }
            try { tab.Session.Vt.Dispose(); } catch { }
        }
        catch { }
    }

    private async Task<bool> ConfirmTerminalAction(string title, string message, string action)
    {
        if (closeDialog || managementBusy || editDialogOpen || gateDialog != null || exiting) return false;
        closeDialog = true;
        try
        {
            var dialog = new ContentDialog
            {
                XamlRoot = Root.XamlRoot,
                Title = title,
                Content = message,
                PrimaryButtonText = action,
                CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Close
            };
            return await dialog.ShowThemedAsync() == ContentDialogResult.Primary;
        }
        finally { closeDialog = false; }
    }

    private async void DisconnectPty(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || exiting || closeDialog) return;
        if (tab.Session.State == PtyState.Closed)
        {
            await RemovePane(tab);
            return;
        }
        if (!tab.Session.Writable || await ConfirmTerminalAction($"断开 {tab.Label}？",
                tab.IsShell ? "断开将结束本机 Shell 及其子进程。再次打开会新建进程。" :
                tab.Files.Transfer == null ? "断开后保留这个窗格的最后画面。" :
                "断开时将停止该窗格的文件传输，并保留最后画面。", "断开"))
            tab.Session.Dispose();
    }

    private async void CloseTerminalTab(TabView sender, TabViewTabCloseRequestedEventArgs args)
    {
        if (args.Tab.Tag is TerminalTabGroup group) await CloseTab(group);
    }

    private async Task CloseTab(TerminalTabGroup group)
    {
        if (exiting || closeDialog || !tabs.Contains(group)) return;
        var panes = group.Layout.Panes.ToArray();
        string message = panes.Any(p => p.IsShell)
            ? $"关闭将结束 {panes.Length} 个终端会话，包括本机 Shell 及其子进程。"
            : panes.Length == 1 ? "关闭将结束这个标签的 SSH 会话。" : $"关闭将结束这个标签中的 {panes.Length} 个 SSH 会话。";
        if (panes.Any(pane => pane.Files.Transfer != null)) message += "该标签的文件传输也会停止。";
        if (panes.All(pane => pane.Session.State == PtyState.Closed) ||
            await ConfirmTerminalAction($"关闭 {group.Active.Label} 标签？", message, "关闭"))
            await RemoveTab(group);
    }

    private async Task ClosePane(TerminalPane pane)
    {
        if (exiting || closeDialog || !Panes.Contains(pane)) return;
        if (pane.Group.Layout is PaneLeaf)
        {
            await CloseTab(pane.Group);
            return;
        }
        string message = pane.IsShell ? "关闭将结束本机 Shell 及其子进程。" : pane.Files.Transfer == null ? "关闭将结束这个窗格的 SSH 会话。" :
            "关闭将结束这个窗格的 SSH 会话并停止其文件传输。";
        if (pane.Session.State == PtyState.Closed ||
            await ConfirmTerminalAction($"关闭 {pane.Label} 窗格？", message, "关闭"))
            await RemovePane(pane);
    }

    private async Task RemovePane(TerminalPane pane)
    {
        InvalidateTerminalTabMoves();
        var group = pane.Group;
        var remaining = group.Layout.Remove(pane);
        if (remaining == null)
        {
            await RemoveTab(group);
            return;
        }
        group.Layout = remaining;
        InvalidatePaneLayout(group);
        if (currentPane == pane) SelectTerminalTab(remaining.Panes.MaxBy(item => item.LastActive), show: false);
        else RenderPaneLayout();
        UpdateTabHeader(group.Active);
        if (!remotePage) FocusTerminal();
        await TrackRelease(new[] { pane });
    }

    private async Task RemoveTab(TerminalTabGroup group)
    {
        if (!tabs.Remove(group)) return;
        InvalidateTerminalTabMoves();
        bool wasCurrent = currentPane?.Group == group;
        var next = wasCurrent ? tabs.MaxBy(item => item.LastActive)?.Active : currentPane;
        if (wasCurrent) SelectTerminalTab(next, show: false);
        updatingTabs = true;
        try { SshTabs.TabItems.Remove(group.Item); }
        finally { updatingTabs = false; }
        SelectTerminalItem(next?.Group.Item ?? DemoTab);
        if (wasCurrent && !remotePage) FocusTerminal();
        await TrackRelease(group.Layout.Panes);
    }

    private async Task TrackRelease(IEnumerable<TerminalPane> panes)
    {
        var release = Task.WhenAll(panes.Select(ReleasePane));
        closingPanes.Add(release);
        try { await release; }
        finally { closingPanes.Remove(release); }
        if (!closed) UpdateOpenHost();
    }

    private void CycleTerminalTabs(int direction)
    {
        if (TerminalTabOrder.Cycle(tabs, currentPane?.Group, direction) is { } next)
            SelectTerminalTab(next.Active);
    }

}
