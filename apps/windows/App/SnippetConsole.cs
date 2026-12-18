using System;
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

    /// <summary>An unreachable route (an older daemon) hides the entry instead of failing on click.</summary>
    private bool SnippetCapable => client != null && !snippetsUnavailable;

    /// <summary>Reads the snippet list once per daemon, for both the toolbar menu and the settings page.</summary>
    private async Task<Snippet[]> LoadSnippets(DaemonClient source, CancellationToken ct)
    {
        if (snippetsUnavailable) return [];
        try
        {
            var loaded = await source.Snippets(ct);
            if (client != source) return snippets;
            snippets = loaded;
            snippetNotice = null;
            return loaded;
        }
        catch (System.Net.Http.HttpRequestException ex) when (ex.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            // A daemon without /snippets answers 404; the entry then stays out of the UI.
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
        if (currentPane is not { Session.Writable: true } || remotePage) return;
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
                if (closed) return;
                if (loaded.Length == 0)
                {
                    var empty = new MenuFlyoutItem { Text = snippetNotice ?? "暂无片段", IsEnabled = false };
                    AutomationProperties.SetAutomationId(empty, "SnippetMenuEmpty");
                    menu.Items.Add(empty);
                }
                foreach (var snippet in loaded.OrderBy(item => item.Name, StringComparer.OrdinalIgnoreCase))
                {
                    var item = new MenuFlyoutItem { Text = snippet.Name, Tag = snippet };
                    AutomationProperties.SetAutomationId(item, "SnippetInsert-" + snippet.Name);
                    ToolTipService.SetToolTip(item, snippet.SingleLine);
                    item.Click += (_, _) => InsertSnippet(snippet);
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
        menu.ShowAt(SnippetButton, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
    }

    /// <summary>
    /// Writes the command into the focused pane. It goes through the same paste encoder the
    /// clipboard uses, so a multi-line snippet follows the established bracketed-paste rules,
    /// and nothing here ever appends Enter.
    /// </summary>
    private void InsertSnippet(Snippet snippet)
    {
        if (closed || composing || remotePage || currentPane is not { } tab || !tab.Session.Writable) return;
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
    private void SnippetPaneLoaded(object sender, RoutedEventArgs e) => PaintSnippets();

    private void SnippetFilterChanged(object sender, TextChangedEventArgs e) => PaintSnippets();

    private void SnippetSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintSnippets();

    /// <summary>Renders the list, its empty state and the read-only command preview.</summary>
    private void PaintSnippets()
    {
        if (SnippetList == null) return;
        string query = SnippetSearch.Text.Trim();
        var visible = snippets
            .Where(item => query.Length == 0 ||
                item.Name.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                (item.Description?.Contains(query, StringComparison.OrdinalIgnoreCase) ?? false) ||
                item.Command.Contains(query, StringComparison.OrdinalIgnoreCase))
            .OrderBy(item => item.Name, StringComparer.OrdinalIgnoreCase).ToArray();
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
        SnippetInsertSelected.IsEnabled = chosen != null && currentPane is { Session.Writable: true } && !remotePage;
        SnippetDetails.Text = chosen == null ? "" : chosen.Command;
        SnippetStatus.Text = snippetNotice ?? (snippetsUnavailable ? "当前 daemon 没有命令片段接口" :
            snippets.Length == 0 ? "暂无片段。新建一条即可在终端工具栏的「片段」中插入。" :
            query.Length == 0 ? $"{snippets.Length} 条片段" : $"{visible.Length} / {snippets.Length} 条匹配");
        SnippetInsertHint.Text = currentPane is { Session.Writable: true } && !remotePage
            ? "插入只写入当前窗格的终端，不会自动回车。"
            : "先打开一个 SSH 终端窗格，才能插入片段。";
    }

    private async void CreateSnippet(object sender, RoutedEventArgs e) => await SnippetForm(null);

    private async void EditSnippet(object sender, RoutedEventArgs e)
    {
        if (SnippetList.SelectedItem is Snippet chosen) await SnippetForm(chosen);
    }

    private void InsertSelectedSnippet(object sender, RoutedEventArgs e)
    {
        if (SnippetList.SelectedItem is Snippet chosen) InsertSnippet(chosen);
    }

    private async Task SnippetForm(Snippet? original)
    {
        if (client is not { } source || snippetBusy || closeDialog) return;
        var name = Field("SnippetName", "名称", original?.Name);
        var command = Field("SnippetCommand", "命令", original?.Command);
        command.AcceptsReturn = true;
        command.TextWrapping = TextWrapping.Wrap;
        command.Height = 96;
        var description = Field("SnippetDescription", "说明（可选）", original?.Description);
        snippetBusy = true;
        PaintSnippets();
        try
        {
            await EditDialog(original == null ? "新建命令片段" : $"编辑 {original.Name}", "保存",
                Form(new TextBlock
                {
                    Text = "同名保存会整体替换该片段。插入终端时不自动回车。",
                    TextWrapping = TextWrapping.Wrap, Foreground = Hint()
                }, name, command, description),
                async () =>
                {
                    string alias = Required(name);
                    if (alias.Length > 128) throw new ArgumentException("名称最多 128 个字符");
                    if (alias.Any(char.IsControl)) throw new ArgumentException("名称不能包含控制字符");
                    if (command.Text.Trim().Length == 0) throw new ArgumentException("请输入命令");
                    var saved = await source.SaveSnippet(new Snippet(alias, command.Text, Optional(description)), CancellationToken.None);
                    snippets = saved;
                    snippetNotice = $"已保存「{alias}」";
                }, CancellationToken.None);
            if (!closed) PaintSnippets();
        }
        finally
        {
            snippetBusy = false;
            if (!closed) PaintSnippets();
        }
    }

    private async void DeleteSnippet(object sender, RoutedEventArgs e)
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
                    snippetNotice = removed ? $"已删除「{chosen.Name}」" : $"「{chosen.Name}」已不在 daemon 中";
                    snippets = await source.Snippets(CancellationToken.None);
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
