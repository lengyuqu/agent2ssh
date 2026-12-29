using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW27 / F04, F07, F17 — the three Windows gaps left in the feature layer: naming a terminal
/// tab, showing a three-column comparison when a host was changed outside the editor, and
/// listing what an SSH config import actually added.
/// </summary>
public sealed partial class MainWindow
{
    // ---- F17: a tab's local name ------------------------------------------------------------

    /// <summary>
    /// A tab's name is a display-only label. It never changes the target the pane is connected
    /// to, so the host address stays visible in the tab's tooltip and in the pane header.
    /// </summary>
    private readonly Dictionary<TerminalTabGroup, string> tabNames = [];

    private void RenameCurrentTab(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } pane) return;
        _ = RenameTab(pane.Group);
    }

    /// <summary>Right-clicking a tab offers the same action for that tab, not only the active one.</summary>
    private void RenameTabFromMenu(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is TerminalTabGroup group) _ = RenameTab(group);
        else if (currentPane is { } pane) _ = RenameTab(pane.Group);
    }

    private async Task RenameTab(TerminalTabGroup? group)
    {
        // A ContentDialog is exclusive per XamlRoot; two at once crash the window in combase.
        if (group == null || closeDialog || editDialogOpen || closed) return;
        var name = Field("TabRenameInput", "标签名称", tabNames.GetValueOrDefault(group, ""));
        name.PlaceholderText = "留空恢复默认名称";
        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot, Title = "重命名标签", PrimaryButtonText = "保存", CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary, Content = name
        };
        closeDialog = true;
        try
        {
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            string text = name.Text.Trim();
            if (text.Length == 0) tabNames.Remove(group);
            else tabNames[group] = text;
            UpdateTabHeader(group.Active);
            // A renamed tab keeps its live target; only the header changed.
            if (currentPane?.Group == group && sidebarOpen) HostManagementNotice.Text =
                text.Length == 0 ? "已恢复默认标签名" : $"标签已命名为「{text}」，连接目标不变";
        }
        finally { closeDialog = false; }
    }

    /// <summary>The tab title: the local name when one was given, otherwise the pane's own label.</summary>
    private string TabTitle(TerminalTabGroup group, TerminalPane activePane, int count)
    {
        string title = tabNames.TryGetValue(group, out var named) && named.Length > 0
            ? $"{(activePane.IsShell ? activePane.TargetLabel : activePane.SourceLabel)} · {named}" : activePane.Label;
        if (count > 1) title += $" · {count} 格";
        if (activePane.Session.State == PtyState.Closed) title += "（已关闭）";
        return title;
    }

    // ---- F07: what an import added ----------------------------------------------------------

    internal async void ImportHosts(object sender, RoutedEventArgs e)
    {
        await RunManagement(async (source, ct) =>
        {
            var (path, input) = PathField("HostImportPath", "OpenSSH 配置文件");
            var result = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
            AutomationProperties.SetAutomationId(result, "HostImportResult");
            // A TextBlock's text is not its automation Name; publish it as help text too.
            result.RegisterPropertyChangedCallback(TextBlock.TextProperty, (sender, _) =>
                AutomationProperties.SetHelpText((TextBlock)sender!, ((TextBlock)sender!).Text));
            await EditDialog("导入 SSH 主机", "导入",
                Form(new TextBlock
                {
                    Text = "留空使用默认 .ssh/config。导入只添加新的别名，已存在的别名不会被覆盖。",
                    TextWrapping = TextWrapping.Wrap
                }, path, result),
                async () =>
                {
                    string? chosen = Optional(input);
                    var before = inventory?.Hosts.Select(host => host.Name).ToHashSet(StringComparer.Ordinal) ?? [];
                    var added = await source.ImportHosts(chosen, ct);
                    // The daemon answers with the hosts it created; an empty list means the file
                    // held nothing new, which is a result rather than a failure.
                    var names = added.Select(host => host.Name).OrderBy(name => name, StringComparer.Ordinal).ToArray();
                    ImportNotice.Text = names.Length == 0
                        ? $"{(chosen ?? "默认配置")}：没有新增主机"
                        : $"已从 {(chosen ?? "默认配置")} 新增 {names.Length} 台 · {string.Join("、", names)}";
                    result.Text = names.Length == 0
                        ? "没有新增主机。文件中每个别名都已存在，已存在的配置未被覆盖。"
                        : $"新增 {names.Length} 台：\n{string.Join("\n", names.Select(name => "· " + name))}";
                    _ = before;
                }, ct);
        });
    }

    // ---- F04: a three-column comparison when the host changed underneath ---------------------

    /// <summary>
    /// Shown when the daemon refuses an update because the profile changed since the editor was
    /// opened. It compares three columns — what the editor loaded, what the daemon has now, and
    /// what the editor would save — so the user can see the conflict instead of just being told
    /// it exists, and can reload the current configuration without losing the window.
    /// </summary>
    private async Task ShowHostConflict(DaemonClient source, HostEntry loaded, HostEntry current, HostEntry draft,
        CancellationToken ct)
    {
        var rows = CompareHost(loaded, current, draft);
        var table = new StackPanel { Spacing = 6 };
        var header = new Grid { ColumnSpacing = 10 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(110) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        AddCell(header, 0, "字段", strong: true);
        AddCell(header, 1, "打开时", strong: true);
        AddCell(header, 2, "当前配置", strong: true);
        AddCell(header, 3, "本次草稿", strong: true);
        table.Children.Add(header);
        table.Children.Add(new Border { Height = 1, Background = Hint() });
        foreach (var row in rows)
        {
            var line = new Grid { ColumnSpacing = 10 };
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(110) });
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            // A changed field is highlighted, so the comparison is readable without diffing by eye.
            var brush = row.Changed ? new Microsoft.UI.Xaml.Media.SolidColorBrush(Windows.UI.Color.FromArgb(255, 240, 182, 127)) : null;
            AddCell(line, 0, row.Field, strong: true, brush);
            AddCell(line, 1, row.Loaded, brush: brush);
            AddCell(line, 2, row.Current, brush: brush);
            AddCell(line, 3, row.Draft, brush: brush);
            table.Children.Add(line);
        }
        var note = new TextBlock
        {
            Text = rows.Any(row => row.Changed)
                ? "高亮字段与打开编辑器时不同。「放弃草稿并载入当前配置」会关闭本次编辑并重新读取。"
                : "字段内容一致；冲突可能来自改名或并发写入，请核对后再保存。",
            TextWrapping = TextWrapping.Wrap, Foreground = Hint()
        };
        await ConfirmManagement($"主机 {loaded.Name} 已被外部修改", "放弃草稿并载入当前配置",
            "", () => Task.CompletedTask, ct, content: Form(note, new ScrollViewer
            {
                Content = table, MaxHeight = 380, Padding = new Thickness(0, 0, 10, 0)
            }));
        if (inventory != null)
        {
            var refreshed = await source.Hosts(ct);
            if (!closed && client == source)
            {
                inventory = inventory with { Hosts = refreshed };
                RebuildList();
                HostManagementNotice.Text = $"已载入 {loaded.Name} 的当前配置";
            }
        }
    }

    private sealed record HostDiff(string Field, string Loaded, string Current, string Draft, bool Changed);

    /// <summary>
    /// The fields a user can see in the editor, compared column by column. A field counts as
    /// changed when the daemon's copy differs from what the editor loaded — that is the conflict
    /// the daemon refuses on, so it is the one worth showing.
    /// </summary>
    private static List<HostDiff> CompareHost(HostEntry loaded, HostEntry current, HostEntry draft)
    {
        var rows = new List<HostDiff>();
        void Add(string field, string? a, string? b, string? c)
        {
            string left = a ?? "", middle = b ?? "", right = c ?? "";
            rows.Add(new HostDiff(field, Or(left), Or(middle), Or(right),
                !StringComparer.Ordinal.Equals(left, middle)));
        }
        Add("别名", loaded.Name, current.Name, draft.Name);
        Add("主机地址", loaded.Host, current.Host, draft.Host);
        Add("用户", loaded.User, current.User, draft.User);
        Add("端口", loaded.Port?.ToString(), current.Port?.ToString(), draft.Port?.ToString());
        Add("私钥", loaded.KeyPath, current.KeyPath, draft.KeyPath);
        Add("跳板", loaded.JumpHost, current.JumpHost, draft.JumpHost);
        Add("代理", loaded.ProxyId, current.ProxyId, draft.ProxyId);
        Add("分组", loaded.Group, current.Group, draft.Group);
        Add("标签", string.Join(", ", loaded.Tags ?? []), string.Join(", ", current.Tags ?? []),
            string.Join(", ", draft.Tags ?? []));
        Add("环境", loaded.Env, current.Env, draft.Env);
        Add("角色", loaded.Role, current.Role, draft.Role);
        Add("负责人", loaded.Owner, current.Owner, draft.Owner);
        Add("连接后执行", loaded.InitCommand, current.InitCommand, draft.InitCommand);
        Add("风险覆盖", loaded.RiskOverride, current.RiskOverride, draft.RiskOverride);
        Add("允许 Agent", loaded.AiAllowed ? "是" : "否", current.AiAllowed ? "是" : "否",
            draft.AiAllowed ? "是" : "否");
        return rows;
    }

    private static string Or(string value) => value.Length == 0 ? "—" : value;

    private static void AddCell(Grid grid, int column, string text, bool strong = false,
        Microsoft.UI.Xaml.Media.Brush? brush = null)
    {
        var cell = new TextBlock
        {
            Text = text, TextWrapping = TextWrapping.Wrap, FontSize = 12,
            FontWeight = strong ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
            Foreground = brush ?? new Microsoft.UI.Xaml.Media.SolidColorBrush(Windows.UI.Color.FromArgb(255, 216, 225, 239))
        };
        Grid.SetColumn(cell, column);
        grid.Children.Add(cell);
    }
}
