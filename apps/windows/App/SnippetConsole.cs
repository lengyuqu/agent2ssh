using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace Agent2SSHNative;

/// <summary>
/// PW02 / F36 command snippets. The daemon owns the store; this file only renders it and
/// writes the chosen command into the active pane, never followed by a carriage return.
/// </summary>
public sealed partial class MainWindow
{
    private Snippet[] snippets = [];
    private bool snippetBusy, snippetsUnavailable;
    private int snippetRead;
    private string? snippetNotice;

    /// <summary>Reads the current list for both the toolbar menu and the settings page.</summary>
    private async Task<Snippet[]> LoadSnippets(DaemonClient source, CancellationToken ct)
    {
        if (snippetsUnavailable || source != client) return [];
        int request = ++snippetRead;
        try
        {
            var loaded = await source.Snippets(ct);
            if (client != source || closed) return [];
            if (request != snippetRead) return snippets;
            snippets = loaded;
            return loaded;
        }
        catch (System.Net.Http.HttpRequestException ex) when (ex.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            if (source != client || closed) return [];
            if (request != snippetRead) return snippets;
            // A daemon without /snippets answers 404.
            snippetsUnavailable = true;
            snippets = [];
            snippetNotice = "当前 daemon 没有命令片段接口";
            return [];
        }
    }

    private void ResetSnippets()
    {
        snippets = [];
        snippetsUnavailable = false;
        snippetNotice = null;
        snippetRead++;
        if (closed) return;
        SnippetList.ItemsSource = null;
        PaintSnippets();
    }

    /// <summary>The terminal toolbar menu: one item per snippet plus the way to the store.</summary>
    private async void OpenSnippetMenu(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { IsLocal: true, Session.Writable: true } pane || remotePage) return;
        var menu = new MenuFlyout();
        var heading = new MenuFlyoutItem { Text = "插入到当前窗格（不回车）", IsEnabled = false };
        AutomationProperties.SetAutomationId(heading, "SnippetMenuHeading");
        menu.Items.Add(heading);
        if (client is { } source)
        {
            try
            {
                using var cancel = new CancellationTokenSource(TimeSpan.FromSeconds(10));
                var loaded = await LoadSnippets(source, cancel.Token);
                if (closed || source != client || pane != currentPane || remotePage) return;
                if (loaded.Length == 0)
                {
                    var empty = new MenuFlyoutItem { Text = snippetNotice ?? "暂无片段", IsEnabled = false };
                    AutomationProperties.SetAutomationId(empty, "SnippetMenuEmpty");
                    menu.Items.Add(empty);
                }
                foreach (var snippet in OrderSnippets(loaded))
                {
                    var item = new MenuFlyoutItem { Text = (snippet.FavoriteOn ? "★ " : "") + snippet.Name, Tag = snippet };
                    AutomationProperties.SetAutomationId(item, "SnippetInsert-" + snippet.Name);
                    ToolTipService.SetToolTip(item, snippet.SingleLine);
                    item.Click += (_, _) => InsertSnippet(snippet, pane);
                    menu.Items.Add(item);
                }
            }
            catch (Exception ex) { menu.Items.Add(new MenuFlyoutItem { Text = $"读取片段失败 · {ex.Message}", IsEnabled = false }); }
        }
        else
        {
            menu.Items.Add(new MenuFlyoutItem { Text = "先连接本地 daemon", IsEnabled = false });
        }
        menu.Items.Add(new MenuFlyoutSeparator());
        var manage = new MenuFlyoutItem { Text = "管理片段…" };
        AutomationProperties.SetAutomationId(manage, "SnippetMenuManage");
        manage.Click += (_, _) => ShowSnippets();
        menu.Items.Add(manage);
        if (closed || pane != currentPane || remotePage) return;
        menu.ShowAt(SnippetButton, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
    }

    /// <summary>
    /// Writes the command into the focused pane. It goes through the same paste encoder the
    /// clipboard uses, so a multi-line snippet follows the established bracketed-paste rules,
    /// and nothing here ever appends Enter.
    /// </summary>
    private void InsertSnippet(Snippet snippet, TerminalPane? expectedPane = null)
    {
        if (closed || composing || remotePage || currentPane is not { IsLocal: true, Session.Writable: true } tab) return;
        if (expectedPane != null && expectedPane != tab)
        {
            ReportSnippet("插入前活动窗格已变化，请重新选择片段。");
            return;
        }
        var target = tab.Session.Vt;
        FocusTerminal();
        if (!AcceptInput) return;
        CommitText();
        var encoded = target.Paste(Encoding.UTF8.GetBytes(snippet.Command));
        if (encoded == null)
        {
            ReportSnippet($"终端拒绝了片段「{snippet.Name}」");
            return;
        }
        Capture("片段", encoded);
        if (remote == null) Echo(snippet.Command);
        ReportSnippet($"已插入「{snippet.Name}」，未回车");
    }

    private void ReportSnippet(string message)
    {
        snippetNotice = message;
        if (ManagementPage.Visibility == Visibility.Visible) PaintSnippets();
        else if (!remotePage)
        {
            // The queue strip shows connection state while a PTY is live, so the snippet
            // feedback goes to the status bar where it is visible in every page.
            Status.Text = message;
            ToolTipService.SetToolTip(Status, message);
            AutomationProperties.SetHelpText(Status, message);
        }
    }

    /// <summary>Moves to the snippet page of the management surface, from the rail or the title menu.</summary>
    private void ShowSnippets()
    {
        Page(ManagementPage);
        ManagementTabs.SelectedIndex = SnippetPaneIndex;
        if (client is { } source) _ = LoadManagement(source);
        else if (finding == null) _ = DiscoverHosts();
    }

    private void ShowSnippets(object sender, RoutedEventArgs e) => ShowSnippets();

    // A Pivot creates its content lazily, so the first paint has to wait for the page itself;
    // SelectionChanged can run before the controls exist.
    internal void SnippetPaneLoaded(object sender, RoutedEventArgs e) => PaintSnippets();

    internal void SnippetFilterChanged(object sender, TextChangedEventArgs e) => PaintSnippets();

    internal void SnippetSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintSnippets();

    private static IOrderedEnumerable<Snippet> OrderSnippets(IEnumerable<Snippet> items) =>
        items.OrderByDescending(item => item.FavoriteOn).ThenBy(item => item.Name, StringComparer.OrdinalIgnoreCase);

    /// <summary>Renders the list, its empty state and the read-only command preview.</summary>
    private void PaintSnippets()
    {
        if (SnippetList == null) return;
        string query = SnippetSearch.Text.Trim();
        var visible = OrderSnippets(snippets.Where(item => query.Length == 0 ||
                item.Name.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                (item.Description?.Contains(query, StringComparison.OrdinalIgnoreCase) ?? false) ||
                item.Command.Contains(query, StringComparison.OrdinalIgnoreCase))).ToArray();
        if (SnippetList.ItemsSource is not Snippet[] current || !current.SequenceEqual(visible))
        {
            var selected = (SnippetList.SelectedItem as Snippet)?.Name;
            SnippetList.ItemsSource = visible;
            if (selected != null) SnippetList.SelectedItem = visible.FirstOrDefault(item => item.Name == selected);
        }
        bool ready = client != null && !snippetBusy;
        SnippetCreate.IsEnabled = ready && !snippetsUnavailable;
        var chosen = SnippetList.SelectedItem as Snippet;
        SnippetEdit.IsEnabled = ready && chosen != null;
        SnippetDelete.IsEnabled = ready && chosen != null;
        SnippetInsertSelected.IsEnabled = chosen != null && currentPane is { IsLocal: true, Session.Writable: true };
        SnippetRunSelected.Visibility = Supports("snippets.params") ? Visibility.Visible : Visibility.Collapsed;
        SnippetRunSelected.IsEnabled = ready && chosen != null && Supports("snippets.params");
        SnippetRunRegistered.Visibility = Supports("remote.workflow") ? Visibility.Visible : Visibility.Collapsed;
        SnippetRunRegistered.IsEnabled = ready;
        SnippetDetails.Text = chosen == null ? "" : chosen.Command;
        SnippetStatus.Text = snippetNotice ?? (snippetsUnavailable ? "当前 daemon 没有命令片段接口" :
            snippets.Length == 0 ? "暂无片段。新建一条即可在终端工具栏的「片段」中插入。" :
            query.Length == 0 ? $"{snippets.Length} 条片段" : $"{visible.Length} / {snippets.Length} 条匹配");
        SnippetInsertHint.Text = currentPane is { IsLocal: true, Session.Writable: true } pane
            ? $"插入到「{pane.Host.Name}」的当前窗格，不会自动回车。"
            : "先打开一个 SSH 终端窗格，才能插入片段。";
    }

    internal async void CreateSnippet(object sender, RoutedEventArgs e) => await SnippetForm(null);

    internal async void EditSnippet(object sender, RoutedEventArgs e)
    {
        if (SnippetList.SelectedItem is Snippet chosen) await SnippetForm(chosen);
    }

    internal void InsertSelectedSnippet(object sender, RoutedEventArgs e)
    {
        if (SnippetList.SelectedItem is not Snippet chosen || currentPane is not { IsLocal: true, Session.Writable: true } pane) return;
        Page(TerminalPage);
        InsertSnippet(chosen, pane);
    }

    /// <summary>Opens the non-modal parameterised run window; the dialog never blocks the
    /// main window's approval sidebar while the daemon waits on a run request.</summary>
    internal async void RunSelectedSnippet(object sender, RoutedEventArgs e)
    {
        if (SnippetList.SelectedItem is not Snippet chosen) return;
        if (await OpenLocalSnippetAsync(chosen, multi: false) is { } reason && !closed)
        {
            ReportSnippet(reason);
        }
    }

    internal Task<string?> OpenMultiSnippetAsync(Snippet chosen) => OpenLocalSnippetAsync(chosen, multi: true);

    private async Task<string?> OpenLocalSnippetAsync(Snippet chosen, bool multi)
    {
        if (client is not { } source || !source.Supports("snippets.params"))
            return "当前 daemon 不支持片段参数执行。";
        if (multi && !source.Supports("exec.bound_routes"))
            return "当前 daemon 不支持绑定多主机路由。";
        var selectedHost = (HostList.SelectedItem as Item)?.Host.Name;
        try
        {
            var service = await source.BindSnippetService(null, null, CancellationToken.None);
            return await OpenBoundSnippet(source, service, chosen, selectedHost, multi);
        }
        catch (Exception error)
        {
            return $"无法打开参数执行窗口 · {SharedCoreModel.ErrorText(error)}";
        }
    }

    internal async void RunRegisteredSnippet(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || !source.Supports("remote.workflow") || snippetBusy || closeDialog) return;
        snippetBusy = true;
        PaintSnippets();
        try
        {
            var registry = await DaemonClient.ReadMonitorRegistry(CancellationToken.None);
            if (closed || client != source) return;
            if (registry.Entries.Length == 0)
            {
                ReportSnippet("没有可选择的登记服务。");
                return;
            }
            var alias = await PickSnippetOption("选择登记服务", "SnippetRunService",
                registry.Entries.Select(item => item.Alias).OrderBy(name => name, StringComparer.Ordinal).ToArray());
            if (alias == null || closed || client != source) return;
            var service = await source.BindSnippetService(alias, registry.Revision, CancellationToken.None);
            var definitions = await source.ReadServiceSnippets(service, CancellationToken.None);
            if (closed || client != source) return;
            if (definitions.Length == 0)
            {
                ReportSnippet($"「{alias}」没有已保存的片段。");
                return;
            }
            var chosen = await PickSnippetOption($"选择片段 · {alias}", "SnippetRunRegisteredSnippet",
                OrderSnippets(definitions).ToArray());
            if (chosen == null || closed || client != source) return;
            if (await OpenBoundSnippet(source, service, chosen, null, multi: true) is { } reason && !closed)
                ReportSnippet(reason);
        }
        catch (Exception error)
        {
            if (!closed && client == source) ReportSnippet($"无法打开登记服务片段 · {SharedCoreModel.ErrorText(error)}");
        }
        finally
        {
            snippetBusy = false;
            if (!closed) PaintSnippets();
        }
    }

    private async Task<T?> PickSnippetOption<T>(string title, string automationId, T[] options) where T : class
    {
        var choice = new ComboBox { ItemsSource = options, MinWidth = 280 };
        AutomationProperties.SetAutomationId(choice, automationId);
        AutomationProperties.SetName(choice, title);
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot, Content = choice, Title = title,
            PrimaryButtonText = "继续", CloseButtonText = "取消", IsPrimaryButtonEnabled = false
        };
        choice.SelectionChanged += (_, _) => dialog.IsPrimaryButtonEnabled = choice.SelectedItem is T;
        return await dialog.ShowAsync() == ContentDialogResult.Primary ? choice.SelectedItem as T : null;
    }

    private async Task<string?> OpenBoundSnippet(DaemonClient source, SnippetServiceBinding service,
        Snippet chosen, string? selectedHost, bool multi)
    {
        if (multi && !service.BoundRoutes) return "当前 daemon 不支持绑定多主机路由。";
        var snapshot = await source.ReadSnippetInventory(service, CancellationToken.None);
        var groups = await source.ReadSnippetGroups(service, CancellationToken.None);
        if (closed || client != source) return "daemon 连接已变化，请重新选择服务。";
        if (snapshot.Hosts.Length == 0)
            return $"{service.Label}没有可选的 SSH 主机。";
        return SnippetRunWindow.Show(source, service, snapshot, groups, chosen, selectedHost, multi);
    }

    private async Task SnippetForm(Snippet? original)
    {
        if (client is not { } source || snippetBusy || closeDialog) return;
        var name = Field("SnippetName", "名称", original?.Name);
        var command = new SnippetTextField("命令", original?.Command, multiline: true);
        command.Input.Height = 96;
        AutomationProperties.SetAutomationId(command.Input, "SnippetCommand");
        var description = new SnippetTextField("说明（可选）", original?.Description, multiline: true);
        AutomationProperties.SetAutomationId(description.Input, "SnippetDescription");
        var favorite = new CheckBox
        {
            Content = "收藏（列表中置顶显示 ★）",
            IsChecked = original?.Favorite == true
        };
        AutomationProperties.SetAutomationId(favorite, "SnippetFavorite");
        var parameters = new SnippetParameterEditor(original?.Params)
        {
            Visibility = source.Supports("snippets.params") ? Visibility.Visible : Visibility.Collapsed
        };
        snippetBusy = true;
        PaintSnippets();
        try
        {
            await EditDialog(original == null ? "新建命令片段" : $"编辑 {original.Name}", "保存",
                Form(new TextBlock
                {
                    Text = "同名保存会整体替换该片段。插入终端时不自动回车；带参数片段可在「参数执行…」中预览绑定后执行。",
                    TextWrapping = TextWrapping.Wrap, Foreground = Hint()
                }, name, command.Input, description.Input, favorite, parameters),
                async () =>
                {
                    string alias = name.Text.Trim();
                    var current = snippets.FirstOrDefault(item => item.Name == alias);
                    if (parameters.ValidateRows() is { } paramError) throw new ArgumentException(paramError);
                    bool? favoriteValue = favorite.IsChecked == true ? true
                        : (current?.Favorite ?? original?.Favorite) != null ? false : null;
                    var candidate = new Snippet(alias, command.Value ?? "", description.Value)
                    {
                        Favorite = favoriteValue,
                        Params = SnippetModel.ParametersForSave(current ?? original, parameters.Read())
                    };
                    if (SnippetModel.Validate(candidate) is { } invalid) throw new ArgumentException(invalid);
                    var saved = await source.SaveSnippet(candidate, CancellationToken.None);
                    if (client != source || closed) return;
                    snippetRead++;
                    snippets = saved;
                    snippetNotice = $"已保存「{alias}」" +
                        (candidate.ParameterCount == 0 ? "" : $" · {candidate.ParameterCount} 个参数");
                }, CancellationToken.None);
            if (!closed) PaintSnippets();
        }
        finally
        {
            snippetBusy = false;
            if (!closed) PaintSnippets();
        }
    }

    internal async void DeleteSnippet(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || snippetBusy || SnippetList.SelectedItem is not Snippet chosen) return;
        snippetBusy = true;
        PaintSnippets();
        try
        {
            await ConfirmManagement($"删除片段「{chosen.Name}」？", "删除",
                "片段会从 daemon 的片段存储中移除。已插入终端的内容不受影响。",
                async () =>
                {
                    bool removed = await source.DeleteSnippet(chosen.Name, CancellationToken.None);
                    var loaded = await source.Snippets(CancellationToken.None);
                    if (client != source || closed) return;
                    snippetRead++;
                    snippets = loaded;
                    snippetNotice = removed ? $"已删除「{chosen.Name}」" : $"「{chosen.Name}」已不在 daemon 中";
                }, CancellationToken.None);
            if (!closed) PaintSnippets();
        }
        finally
        {
            snippetBusy = false;
            if (!closed) PaintSnippets();
        }
    }

    private static Microsoft.UI.Xaml.Media.Brush Hint() =>
        new Microsoft.UI.Xaml.Media.SolidColorBrush(Windows.UI.Color.FromArgb(255, 138, 153, 176));
}
