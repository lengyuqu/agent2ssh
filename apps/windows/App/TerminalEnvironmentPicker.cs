using System;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private StackPanel? welcomeActions;
    private Button welcomeShell = null!, welcomeEnvironments = null!, reopenEnvironment = null!;
    private LocalShellBookmark? previousShell;
    private string ShellBookmarkPath => Path.Combine(layoutStore.Directory, "recent-local-shell.json");

    private bool CanChooseEnvironment => client is { DiscoveryInstanceId: not null } source &&
        source.Supports("terminal.local") && source.Supports(DaemonClient.NamedTerminalCapability) &&
        CanOpenNewTerminal();

    private string EnvironmentHint() => client?.Supports("terminal.local") == true &&
        !client.Supports(DaemonClient.NamedTerminalCapability)
            ? DaemonClient.NamedTerminalUnsupported : LocalShellHint();

    private void BindEnvironmentPicker()
    {
        HostSidebarViewHost.LocalShellEnvironmentButton.Click += async (_, _) => await ChooseEnvironment(client);
        if (WorkspaceWelcome.Child is StackPanel welcome)
        {
            Button Action(string id, string label)
            {
                var button = new Button { Content = label };
                AutomationProperties.SetAutomationId(button, id);
                return button;
            }
            welcomeShell = Action("WelcomeLocalTerminal", "本机 · 默认 Shell");
            welcomeShell.Click += (_, _) => OpenLocalShell(false);
            welcomeEnvironments = Action("WelcomeLocalEnvironment", "选择环境…");
            welcomeEnvironments.Click += async (_, _) => await ChooseEnvironment(client);
            var actions = welcomeActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            UiTheme.ToolActions(quiet: [welcomeEnvironments]);
            actions.Children.Add(welcomeShell);
            actions.Children.Add(welcomeEnvironments);
            welcome.Children.Add(actions);
            reopenEnvironment = Action("WelcomeReopenEnvironment", "");
            reopenEnvironment.Visibility = Visibility.Collapsed;
            reopenEnvironment.Click += (_, _) =>
            {
                if (previousShell?.Matches(client) == true)
                    OpenLocalShell(true, id: previousShell.Id);
                else SetStatusMessage("上次的服务已变化，请重新选择环境。");
            };
            welcome.Children.Add(reopenEnvironment);
        }
        if (TopMenuTerminal.Flyout is MenuFlyout main)
        {
            MenuFlyoutItem? picker = null;
            main.Opening += (_, _) =>
            {
                if (picker != null) main.Items.Remove(picker);
                picker = EnvironmentMenuEntry("选择本机交互环境…", "MenuLocalEnvironment", client);
                if (currentPane is not { IsLocal: false }) main.Items.Insert(1, picker);
            };
        }
        if (SplitTerminal.Flyout is MenuFlyout split)
        {
            MenuFlyoutItem? right = null, below = null;
            split.Opening += (_, _) =>
            {
                if (right != null) split.Items.Remove(right);
                if (below != null) split.Items.Remove(below);
                if (currentPane is not { IsLocal: true } pane || pane.Source != client) return;
                right = EnvironmentMenuEntry("选择本机环境并向右分屏…", "SplitEnvironmentRight", client, pane, true);
                below = EnvironmentMenuEntry("选择本机环境并向下分屏…", "SplitEnvironmentBelow", client, pane);
                split.Items.Add(right);
                split.Items.Add(below);
            };
        }
        try
        {
            previousShell = JsonSerializer.Deserialize<LocalShellBookmark>(File.ReadAllText(ShellBookmarkPath));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException) { }
    }

    private MenuFlyoutItem EnvironmentMenuEntry(string text, string automationId, DaemonClient? source,
        TerminalPane? split = null, bool right = false)
    {
        var item = new MenuFlyoutItem { Text = text, IsEnabled = CanChooseEnvironment };
        AutomationProperties.SetAutomationId(item, automationId);
        AutomationProperties.SetHelpText(item, EnvironmentHint());
        item.Click += async (_, _) => await ChooseEnvironment(source, split, right);
        return item;
    }

    private void SyncWelcomeActions()
    {
        if (welcomeActions == null) return;
        // Keep local entry accessible on first use, even without any SSH profiles.
        welcomeActions.Visibility = sidebarOpen && inventory?.Hosts.Length > 0
            ? Visibility.Collapsed : Visibility.Visible;
    }

    private void SyncEnvironmentPicker()
    {
        var button = HostSidebarViewHost.LocalShellEnvironmentButton;
        button.IsEnabled = !batchMode && CanChooseEnvironment;
        AutomationProperties.SetHelpText(button, EnvironmentHint());
        ToolTipService.SetToolTip(button, EnvironmentHint());
        if (welcomeShell == null) return;
        SyncWelcomeActions();
        welcomeShell.IsEnabled = client != null && CanOpenNewTerminal();
        welcomeEnvironments.IsEnabled = CanChooseEnvironment;
        ToolTipService.SetToolTip(welcomeEnvironments, EnvironmentHint());
        var bookmark = previousShell;
        bool shown = bookmark?.SameDirectory(client) == true;
        reopenEnvironment.Visibility = shown ? Visibility.Visible : Visibility.Collapsed;
        if (shown && bookmark != null)
        {
            bool matches = bookmark.Matches(client);
            reopenEnvironment.IsEnabled = matches && CanChooseEnvironment;
            reopenEnvironment.Content = $"上次 · {bookmark.Id} · " + (matches ? "新开进程" : "服务已变更");
            ToolTipService.SetToolTip(reopenEnvironment, matches
                ? "上次会话已结束，新进程使用当前定义，不重发输入。" : "请重新选择本机环境。");
        }
    }

    private async Task ChooseEnvironment(DaemonClient? source, TerminalPane? split = null, bool right = false)
    {
        if (closed || exiting || closeDialog || editDialogOpen || gateDialog != null || managementBusy) return;
        if (source == null || !CanChooseEnvironment) { SetStatusMessage(EnvironmentHint()); return; }
        bool Current() => !closed && !exiting && client == source &&
            (split == null || split == currentPane && split.Source == source && split.IsLocal && Panes.Contains(split));
        if (!Current()) { SetStatusMessage("服务或分屏目标已变化，请重新选择。"); return; }

        var rows = new ListView { MaxHeight = 310, SelectionMode = ListViewSelectionMode.Single };
        AutomationProperties.SetAutomationId(rows, "TerminalEnvironmentList");
        var notice = new TextBlock { TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetAutomationId(notice, "TerminalEnvironmentNotice");
        var refresh = new Button { Content = "刷新环境" };
        AutomationProperties.SetAutomationId(refresh, "RefreshTerminalEnvironments");
        var body = new StackPanel { Spacing = 10, MinWidth = 340, MaxWidth = 450 };
        UiTheme.ToolLists(rows);
        UiTheme.ToolStatus(notice);
        body.Children.Add(notice);
        body.Children.Add(rows);
        body.Children.Add(refresh);
        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot, Title = "选择本机交互环境", Content = body,
            PrimaryButtonText = split == null ? "新建标签" : right ? "向右分屏" : "向下分屏",
            CloseButtonText = "取消", IsPrimaryButtonEnabled = false
        };
        using var lifetime = new CancellationTokenSource();
        async Task ReadRows()
        {
            refresh.IsEnabled = false;
            rows.Items.Clear();
            dialog.IsPrimaryButtonEnabled = false;
            notice.Text = "正在读取本机环境…";
            try
            {
                using var budget = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
                budget.CancelAfter(TimeSpan.FromSeconds(10));
                var catalog = await source.TerminalEnvironments(source.DiscoveryInstanceId, budget.Token);
                if (lifetime.IsCancellationRequested) return;
                if (!Current()) { notice.Text = "服务或原窗格已变化，请关闭后重新选择。"; return; }
                int diagnostic = 0;
                string Group(LocalEnvironment item) =>
                    item.Id == "local:wsl" || item.Id.StartsWith("local:wsl:", StringComparison.Ordinal) ? "WSL" :
                    item.Id is "local:pwsh" or "local:cmd" or "local:gitbash" or "local:vs" ? "Windows" : "自定义";
                foreach (var group in catalog.GroupBy(Group))
                foreach (var entry in group)
                {
                    var problem = entry.TerminalDisabledReason;
                    var label = string.IsNullOrWhiteSpace(entry.Description) || entry.Description == entry.Id
                        ? entry.Id : $"{entry.Id} · {entry.Description}";
                    var copy = new StackPanel { Spacing = 2 };
                    copy.Children.Add(new TextBlock
                    {
                        Text = string.IsNullOrWhiteSpace(entry.Description) ? entry.Id : entry.Description,
                        FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap
                    });
                    copy.Children.Add(new TextBlock
                    {
                        Text = $"{group.Key}  ·  {entry.Id}", FontSize = 12, Foreground = UiTheme.Text2Brush,
                        TextWrapping = TextWrapping.Wrap
                    });
                    if (problem != null)
                        copy.Children.Add(new TextBlock { Text = $"不可用 · {problem}", FontSize = 12,
                            Foreground = UiTheme.RiskMediumBrush, TextWrapping = TextWrapping.Wrap });
                    var item = new ListViewItem { Tag = entry, IsEnabled = problem == null, Content = copy,
                        HorizontalContentAlignment = HorizontalAlignment.Stretch };
                    AutomationProperties.SetAutomationId(item, entry.Valid ? "TerminalEnvironment-" + entry.Id :
                        $"TerminalEnvironmentDiagnostic-{++diagnostic}");
                    AutomationProperties.SetName(item, label);
                    if (problem != null) AutomationProperties.SetHelpText(item, problem);
                    rows.Items.Add(item);
                }
                notice.Text = catalog.Length == 0 ? "没有具名环境，可从主机栏打开默认 Shell。" : LocalShellNotice;
            }
            catch (Exception e)
            {
                if (!lifetime.IsCancellationRequested) notice.Text = $"读取失败 · {e.Message}";
            }
            finally { if (!lifetime.IsCancellationRequested) refresh.IsEnabled = Current(); }
        }
        rows.SelectionChanged += (_, _) => dialog.IsPrimaryButtonEnabled =
            rows.SelectedItem is ListViewItem { IsEnabled: true } && Current();
        refresh.Click += async (_, _) => await ReadRows();
        dialog.Opened += async (_, _) => await ReadRows();
        closeDialog = true;
        ContentDialogResult result;
        try { result = await dialog.ShowThemedAsync(); }
        catch (Exception e) { if (!closed) SetStatusMessage(e.Message); return; }
        finally { closeDialog = false; lifetime.Cancel(); }
        if (result != ContentDialogResult.Primary ||
            rows.SelectedItem is not ListViewItem { Tag: LocalEnvironment { TerminalDisabledReason: null } chosen }) return;
        if (!Current()) { if (!closed) SetStatusMessage("服务或原窗格已变化，未打开终端。"); return; }
        OpenLocalShell(true, split, right, chosen.Id);
    }

    private void ReopenLocalShell(TerminalPane pane)
    {
        if (pane.Source != client || pane.Session.Instance != client?.DiscoveryInstanceId ||
            !Panes.Contains(pane) || pane.Session.LocalEnvironmentId is not { } id)
        {
            SetStatusMessage("服务或原窗格已变化，请重新选择本机环境。");
            return;
        }
        OpenLocalShell(true, id: id);
    }

    private void RememberLocalEnvironment(TerminalPane pane)
    {
        if (pane.Session.LocalEnvironmentId is not { } id || id == "local" || pane.Session.Instance is not Guid instance) return;
        var next = new LocalShellBookmark(pane.Source.BackupConfigDirectory, instance, id);
        if (previousShell == next) return;
        previousShell = next;
        string temp = ShellBookmarkPath + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            Directory.CreateDirectory(layoutStore.Directory);
            File.WriteAllText(temp, JsonSerializer.Serialize(next));
            File.Move(temp, ShellBookmarkPath, overwrite: true);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
        finally
        {
            try { File.Delete(temp); } catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
        }
    }
}
