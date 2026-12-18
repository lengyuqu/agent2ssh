using System;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private sealed record Item(HostEntry Host, string Detail, string GroupHeading)
    {
        public string Name => Host.Name;
        public string Label => $"{Host.Name}  {Detail}";
        public Visibility GroupVisibility => GroupHeading.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        public override string ToString() => Label;
    }

    private bool SidebarOverlays => Root.ActualWidth < 940;

    /// <summary>The host panel is a layout region, so its open state is the stored preference.</summary>
    private bool sidebarOpen
    {
        get => ModePreferences.Shows(LayoutRegion.Side);
        set
        {
            if (value == ModePreferences.Shows(LayoutRegion.Side)) return;
            ModePreferences[LayoutRegion.Side] = value ? RegionState.On : RegionState.Off;
            SaveLayout();
        }
    }

    private void ToggleHostSidebar(object sender, RoutedEventArgs e) =>
        SetHostSidebar(!sidebarOpen, focusSearch: true);

    private void DismissHostSidebar(object sender, TappedRoutedEventArgs e)
    {
        e.Handled = true;
        // Dismissing the overlay is a temporary layout decision: it must not overwrite
        // the stored preference, so only the docked state is written here.
        if (peeking != null) { EndPeek(); return; }
        SetHostSidebar(false, focusSearch: true);
    }

    private void SetHostSidebar(bool open, bool focusSearch = false)
    {
        if (open == sidebarOpen) return;
        sidebarOpen = open;
        ApplyLayout();
        SyncLayoutSwitches();
        ToolTipService.SetToolTip(HostsTab, open ? "收起主机侧栏 · Ctrl+Shift+H" : "显示主机侧栏 · Ctrl+Shift+H");
        AutomationProperties.SetHelpText(HostsTab, open ? "主机侧栏已展开" : "主机侧栏已收起");
        if (open)
        {
            if (focusSearch) Search.Focus(FocusState.Programmatic);
            if (finding == null && inventory == null) _ = DiscoverHosts();
        }
        else if (focusSearch)
        {
            if (!remotePage && AcceptInput) FocusTerminal();
            else HostsTab.Focus(FocusState.Programmatic);
        }
    }

    private void LayoutHostSidebar()
    {
        if (HostSidebar == null) return;
        bool open = sidebarOpen || peeking == LayoutRegion.Side;
        // The toggle's accessible state is set here, not only when it is clicked, so the
        // sidebar's initial state is readable before any interaction.
        ToolTipService.SetToolTip(HostsTab, open ? "收起主机侧栏 · Ctrl+Shift+H" : "显示主机侧栏 · Ctrl+Shift+H");
        AutomationProperties.SetHelpText(HostsTab, open ? "主机侧栏已展开" : "主机侧栏已收起");
        // A docked panel takes its stored width; a narrow window overlays it instead.
        bool docked = open && !SidebarOverlays;
        double width = ModePreferences.SidebarWidth;
        SidebarColumn.Width = new GridLength(docked ? width : 0);
        HostSidebar.Width = width;
        HostSidebar.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        SidebarBackdrop.Visibility = open && !docked ? Visibility.Visible : Visibility.Collapsed;
        Show(LayoutRegion.Side, open);
    }

    private void FilterHosts(object sender, TextChangedEventArgs e)
    {
        if (HostList != null) RebuildList(selectMatch: true);
    }

    private void RebuildList(bool selectMatch = false)
    {
        var selection = (HostList.SelectedItem as Item)?.Host.Name;
        HostList.Items.Clear();
        if (inventory is { } snapshot)
        {
            var matches = snapshot.Hosts.Where(host => host.Matches(Search.Text, GroupName(host.Group)))
                .GroupBy(host => host.Group).OrderBy(group => GroupOrder(group.Key)).ThenBy(group => GroupName(group.Key));
            foreach (var group in matches)
            {
                string heading = GroupName(group.Key);
                foreach (var host in group.OrderBy(host => host.Name))
                {
                    var retained = snapshot.Connections.FirstOrDefault(connection => connection.Host == host.Name && connection.Connected);
                    string detail = host.Address + (retained == null ? "" : retained.Healthy ? " · 已保留连接" : " · 保留连接异常");
                    var item = new Item(host, detail, heading);
                    HostList.Items.Add(item);
                    if (selection == host.Name) HostList.SelectedItem = item;
                    heading = "";
                }
            }
        }
        if (selectMatch && HostList.SelectedItem == null && HostList.Items.Count > 0 && Search.Text.Length != 0)
            HostList.SelectedIndex = 0;
        UpdateHostEmpty();
        UpdateOpenHost();
        SyncPassphraseHosts();
    }

    private void UpdateHostEmpty()
    {
        if (HostEmpty == null) return;
        HostEmpty.Visibility = HostList.Items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        HostEmpty.Text = finding != null ? "正在读取主机…" : inventory == null ? "刷新以连接本地 daemon" :
            inventory.Hosts.Length == 0 ? "新增主机或导入 SSH 配置" : "没有匹配的主机";
    }

    private void HostSearchKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Escape && Search.Text.Length == 0 && SidebarOverlays)
        {
            e.Handled = true;
            SetHostSidebar(false, focusSearch: true);
        }
        if (e.Key == VirtualKey.Enter && (HostList.SelectedItem ?? HostList.Items.FirstOrDefault()) is Item item)
        {
            e.Handled = true;
            OpenTerminal(item.Host, alwaysNew: false);
        }
    }

    private void ChooseHost(object sender, SelectionChangedEventArgs e)
    {
        // One handler serves both selection modes: a batch only refreshes its own bar, and
        // never reaches the single-host actions.
        if (batchMode) { UpdateBatchBar(); return; }
        UpdateOpenHost();
    }

    private void HostRowChanged(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue)
        {
            args.ItemContainer.ContextFlyout = null;
            return;
        }
        if (args.Item is not Item item) return;
        AutomationProperties.SetName(args.ItemContainer, item.Label);
        var menu = new MenuFlyout();
        var open = new MenuFlyoutItem();
        var newTab = new MenuFlyoutItem { Text = "在新标签中打开" };
        var right = new MenuFlyoutItem { Text = "向右分屏" };
        var below = new MenuFlyoutItem { Text = "向下分屏" };
        var tunnel = new MenuFlyoutItem { Text = "新建隧道…" };
        var execute = new MenuFlyoutItem { Text = "执行命令…" };
        AutomationProperties.SetAutomationId(newTab, "SidebarContextNewTab");
        AutomationProperties.SetAutomationId(right, "SidebarContextRight");
        AutomationProperties.SetAutomationId(below, "SidebarContextBelow");
        AutomationProperties.SetAutomationId(tunnel, "SidebarContextTunnel");
        AutomationProperties.SetAutomationId(execute, "SidebarContextExecute");
        menu.Items.Add(open);
        menu.Items.Add(newTab);
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(right);
        menu.Items.Add(below);
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(tunnel);
        menu.Items.Add(execute);
        menu.Opening += (_, _) =>
        {
            bool existing = FindTerminalTab(item.Host) != null;
            open.Text = existing ? "返回终端" : "打开终端";
            open.IsEnabled = existing || CanOpenNewTerminal();
            newTab.IsEnabled = CanOpenNewTerminal();
            right.IsEnabled = below.IsEnabled = newTab.IsEnabled && currentPane != null;
            tunnel.IsEnabled = TunnelCapable && !tunnelBusy;
            execute.IsEnabled = ExecutionCapable;
        };
        open.Click += (_, _) => OpenTerminal(item.Host, alwaysNew: false);
        newTab.Click += (_, _) => OpenTerminal(item.Host, alwaysNew: true);
        right.Click += (_, _) => SplitPane(item.Host, right: true);
        below.Click += (_, _) => SplitPane(item.Host, right: false);
        tunnel.Tag = item.Host;
        tunnel.Click += (_, _) => CreateTunnelForHost(tunnel, new RoutedEventArgs());
        execute.Tag = item.Host;
        execute.Click += (_, _) => ShowExecutionForHost(item.Host);
        args.ItemContainer.ContextFlyout = menu;
    }
}