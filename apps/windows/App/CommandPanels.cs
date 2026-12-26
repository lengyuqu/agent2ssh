using System;
using System.Collections.Generic;
using System.Linq;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Text;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Text;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;
using Windows.System;
using Windows.UI;
using Windows.UI.Text;

namespace Agent2SSHNative;

/// <summary>F20/F21 UI for command blocks (B3/B4) and current-session history search (B5),
/// plus fail-closed redacted text/PNG clipboard copy (B6). The overlay lives in
/// CommandPanelOverlay (absolute canvas-space child of TerminalPage) and never participates in
/// TerminalPage row sizing, so opening or resizing it never changes the remote PTY size.</summary>
public sealed partial class MainWindow
{
    internal TerminalCommandPanelMode? commandPanelMode;
    private readonly ClipboardCopyCoordinator commandCopyCenter = new();
    private readonly ConditionalWeakTable<VtSession, CommandSourceIdBox> commandSourceIds = new();
    private readonly HashSet<Guid> expandedCommandDetails = new();
    private readonly Dictionary<TerminalSurface, string> gutterSignatures = new();

    private sealed class CommandSourceIdBox
    {
        internal readonly Guid Value = Guid.NewGuid();
    }

    private Border? commandPanelCard;
    private TextBlock? commandPanelTitle, commandPanelSummary, commandPanelStatus;
    private TextBox? commandSearchBox;
    private ComboBox? commandScopeBox;
    private ScrollViewer? commandScrollViewer;
    private StackPanel? commandListHost;
    private bool commandSearchComposing;

    private VtSession? commandPanelSource;
    private PtySession? commandPanelSession;
    private TerminalPane? commandPanelPane;
    private int commandPanelToken;
    private int commandHistoryIndex, commandBlockIndex;
    private List<TerminalHistoryEntry> commandHistoryMatches = new();
    private List<TerminalCommandBlockInfo> commandBlockMatches = new();
    private readonly Dictionary<Guid, string?> commandTextCache = new();
    private DispatcherTimer? commandPanelTimer;
    private InMemoryRandomAccessStream? lastClipboardStream;

    private void BindCommandPanels()
    {
        commandPanelTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(500) };
        commandPanelTimer.Tick += (_, _) =>
        {
            if (commandPanelMode == null || closed) { commandPanelTimer.Stop(); return; }
            if (commandPanelSource == null || commandPanelMode == TerminalCommandPanelMode.Blocks)
            {
                double offset = commandScrollViewer?.VerticalOffset ?? 0;
                RenderCommandPanel(preserveOffset: offset);
            }
            // Keep fold badges and gutter markers fresh even when output is idle.
            if (commandPanelMode != null && !remotePage && terminal != null && commandPanelPane != null &&
                ReferenceEquals(commandPanelPane, currentPane))
                Refresh(true);
        };
        CommandPanelOverlay.Tapped += (_, e) =>
        {
            if (ReferenceEquals(e.OriginalSource, CommandPanelOverlay)) CloseCommandPanels(true);
        };
        Closed += (_, _) =>
        {
            commandCopyCenter.CancelAll();
            commandPanelTimer.Stop();
            gutterSignatures.Clear();
            lastClipboardStream?.Dispose();
            lastClipboardStream = null;
        };
    }

    private Guid CopySourceIdFor(VtSession vt) =>
        commandSourceIds.GetValue(vt, _ => new CommandSourceIdBox()).Value;

    private void ShowCommandBlocksPanel(object sender, RoutedEventArgs e) =>
        ToggleCommandPanel(TerminalCommandPanelMode.Blocks);

    private void ShowCommandHistoryPanel(object sender, RoutedEventArgs e)
    {
        if (commandPanelMode == TerminalCommandPanelMode.History) { CloseCommandPanels(true); return; }
        OpenCommandPanel(TerminalCommandPanelMode.History);
    }

    private void ToggleCommandPanel(TerminalCommandPanelMode mode)
    {
        if (commandPanelMode == mode) { CloseCommandPanels(true); return; }
        OpenCommandPanel(mode);
    }

    private void OpenCommandPanel(TerminalCommandPanelMode mode)
    {
        if (closed) return;
        if (remotePage) Page(TerminalPage);
        var vt = terminal;
        if (vt == null) { ReportCommandNotice("没有可显示的终端会话。"); return; }
        if (mode == TerminalCommandPanelMode.History && !CanOpenHistoryPanel(vt))
        {
            ReportCommandNotice("当前不在可识别的 shell 输入行（可能正在运行程序、vim/less、鼠标捕获或密码输入），未打开历史搜索。");
            return;
        }

        // Re-bind to the current pane even if the panel was already open in the other mode.
        commandPanelSource = vt;
        commandPanelSession = remote;
        commandPanelPane = currentPane;
        commandPanelMode = mode;
        int token = ++commandPanelToken;
        expandedCommandDetails.Clear();
        commandHistoryIndex = 0;
        commandBlockIndex = 0;
        commandTextCache.Clear();

        EnsureCommandPanelShell(mode);
        if (commandSearchBox != null) commandSearchBox.Text = "";
        CommandPanelOverlay.Background = new SolidColorBrush(Color.FromArgb(168, 8, 12, 18));
        CommandPanelOverlay.Visibility = Visibility.Visible;
        RenderCommandPanel();

        commandPanelTimer?.Start();
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Normal, () =>
        {
            if (!closed && commandPanelToken == token && commandPanelMode == mode && commandSearchBox != null)
                commandSearchBox.Focus(FocusState.Programmatic);
        });
    }

    internal void CloseCommandPanels(bool restoreFocus = true, bool clearHighlight = true)
    {
        bool wasOpen = commandPanelMode != null || CommandPanelOverlay.Visibility == Visibility.Visible;
        commandPanelMode = null;
        commandPanelToken++;
        commandPanelTimer?.Stop();
        commandSearchComposing = false;
        CommandPanelOverlay.Visibility = Visibility.Collapsed;
        CommandPanelOverlay.Background = new SolidColorBrush(Colors.Transparent);
        if (clearHighlight && commandPanelSource != null)
            try { commandPanelSource.SetCommandHighlight(null); } catch (ObjectDisposedException) { }
        commandPanelSource = null;
        commandPanelSession = null;
        commandPanelPane = null;
        commandHistoryMatches = new List<TerminalHistoryEntry>();
        commandBlockMatches = new List<TerminalCommandBlockInfo>();
        commandTextCache.Clear();
        if (wasOpen && clearHighlight && !closed && terminal != null && !remotePage)
            Refresh(true);
        if (restoreFocus && !closed && !remotePage) FocusTerminal();
    }

    /// <summary>Hook point for pane/window lifecycle code (e.g. Agent C's Closing): cancels any
    /// in-flight redacted copy for that pane, closes the overlay if it belongs to the pane, and
    /// optionally restores terminal focus.</summary>
    internal void NotifyPaneClosing(PtySession session, bool restoreFocus = false)
    {
        foreach (var pane in Panes.Where(p => ReferenceEquals(p.Session, session)).ToArray())
        {
            commandCopyCenter.Cancel(CopySourceIdFor(pane.Session.Vt));
            try { pane.Session.Vt.SetCommandHighlight(null); } catch (ObjectDisposedException) { }
        }
        if (commandPanelSession != null && ReferenceEquals(commandPanelSession, session) ||
            commandPanelPane != null && ReferenceEquals(commandPanelPane.Session, session) ||
            commandPanelSource != null && Panes.Any(p => ReferenceEquals(p.Session, session) && ReferenceEquals(p.Session.Vt, commandPanelSource)))
            CloseCommandPanels(restoreFocus);
    }

    private static bool CanOpenHistoryPanel(VtSession vt)
    {
        try
        {
            return vt.GetData<int>(6) == 0 && !vt.MouseTracking && vt.CanSearchCommandHistory;
        }
        catch (ObjectDisposedException) { return false; }
    }

    private void EnsureCommandPanelShell(TerminalCommandPanelMode mode)
    {
        if (commandPanelCard != null && commandPanelTitle != null && commandPanelSearchReady(mode))
            return;

        var title = new TextBlock
        {
            FontSize = 16, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Color.FromArgb(255, 223, 231, 243)),
            VerticalAlignment = VerticalAlignment.Center
        };
        AutomationProperties.SetAutomationId(title, "CommandPanelTitle");
        var summary = new TextBlock
        {
            FontSize = 12, Foreground = new SolidColorBrush(Color.FromArgb(255, 154, 176, 205)),
            TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 4, 0, 0)
        };
        AutomationProperties.SetAutomationId(summary, "CommandPanelSummary");
        var titleStack = new StackPanel { Spacing = 2 };
        titleStack.Children.Add(title);
        titleStack.Children.Add(summary);

        var close = new Button
        {
            Content = "关闭 (Esc)", Padding = new Thickness(12, 5, 12, 5), FontSize = 12,
            VerticalAlignment = VerticalAlignment.Top
        };
        AutomationProperties.SetAutomationId(close, "CommandPanelClose");
        AutomationProperties.SetName(close, "关闭命令面板");
        close.Click += (_, _) => CloseCommandPanels(true);

        var header = new Grid { ColumnSpacing = 12 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.Children.Add(titleStack);
        Grid.SetColumn(close, 1);
        header.Children.Add(close);

        var search = new TextBox
        {
            PlaceholderText = mode == TerminalCommandPanelMode.History
                ? "搜索当前会话历史命令…" : "搜索命令文本…",
            FontSize = 13, MinHeight = 34, Padding = new Thickness(10, 6, 10, 6)
        };
        AutomationProperties.SetAutomationId(search, "CommandPanelSearch");
        AutomationProperties.SetName(search, "命令/历史搜索输入框");
        search.TextChanged += (_, _) =>
        {
            if (commandPanelMode != null) { commandHistoryIndex = 0; commandBlockIndex = 0; RenderCommandPanel(); }
        };
        search.TextCompositionStarted += (_, _) => commandSearchComposing = true;
        search.TextCompositionEnded += (_, _) =>
        {
            commandSearchComposing = false;
            commandHistoryIndex = 0; commandBlockIndex = 0;
            if (commandPanelMode != null) RenderCommandPanel();
        };

        var scope = new ComboBox { MinWidth = 112, FontSize = 12, SelectedIndex = 0, VerticalAlignment = VerticalAlignment.Center };
        scope.Items.Add(new ComboBoxItem { Content = "搜命令", Tag = 0 });
        scope.Items.Add(new ComboBoxItem { Content = "搜输出", Tag = 1 });
        scope.Items.Add(new ComboBoxItem { Content = "命令+输出", Tag = 2 });
        AutomationProperties.SetAutomationId(scope, "CommandSearchScope");
        scope.SelectionChanged += (_, _) => { if (commandPanelMode == TerminalCommandPanelMode.Blocks) RenderCommandPanel(); };

        var expandAll = new Button { Content = "展开全部", FontSize = 12, Padding = new Thickness(10, 6, 10, 6) };
        AutomationProperties.SetAutomationId(expandAll, "CommandExpandAll");
        expandAll.Click += (_, _) =>
        {
            if (commandPanelSource == null) return;
            commandPanelSource.ExpandAllFolds();
            RefreshAfterFoldChange();
        };
        var foldAll = new Button { Content = "折叠已完成", FontSize = 12, Padding = new Thickness(10, 6, 10, 6) };
        AutomationProperties.SetAutomationId(foldAll, "CommandFoldAll");
        foldAll.Click += (_, _) =>
        {
            if (commandPanelSource == null) return;
            bool changed = commandPanelSource.FoldAllCompleted();
            ReportPanelStatus(changed ? "已折叠当前可折叠的已完成命令输出。" : "当前没有可折叠的已完成输出。");
            RefreshAfterFoldChange();
        };
        var refresh = new Button { Content = "刷新", FontSize = 12, Padding = new Thickness(10, 6, 10, 6) };
        AutomationProperties.SetAutomationId(refresh, "CommandPanelRefresh");
        refresh.Click += (_, _) => { commandTextCache.Clear(); RenderCommandPanel(); };

        var toolbar = new Grid { ColumnSpacing = 8, Margin = new Thickness(0, 10, 0, 10) };
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        toolbar.Children.Add(search);
        Grid.SetColumn(scope, 1); toolbar.Children.Add(scope);
        Grid.SetColumn(foldAll, 2); toolbar.Children.Add(foldAll);
        Grid.SetColumn(expandAll, 3); toolbar.Children.Add(expandAll);
        Grid.SetColumn(refresh, 4); toolbar.Children.Add(refresh);

        var historyHint = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(255, 24, 38, 48)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(255, 65, 125, 115)),
            BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(5),
            Padding = new Thickness(10, 7, 10, 7), Margin = new Thickness(0, 8, 0, 8),
            Child = new TextBlock
            {
                Text = "仅检索当前终端会话的历史（最多 200 条、去重）。↑/↓ 选择，Enter 或点击回填到原输入行；绝不自动执行，须由你手动按 Enter。Esc 关闭。",
                FontSize = 12, TextWrapping = TextWrapping.Wrap, Foreground = new SolidColorBrush(Color.FromArgb(255, 175, 232, 216))
            }
        };
        AutomationProperties.SetAutomationId(historyHint, "CommandHistoryHint");

        var listHost = new StackPanel { Spacing = 6 };
        var listScroll = new ScrollViewer
        {
            Content = listHost,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
        };
        AutomationProperties.SetAutomationId(listScroll, "CommandPanelScroll");

        var status = new TextBlock
        {
            FontSize = 12, Foreground = new SolidColorBrush(Color.FromArgb(255, 115, 228, 195)),
            TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 8, 0, 0)
        };
        AutomationProperties.SetAutomationId(status, "CommandPanelStatus");
        AutomationProperties.SetLiveSetting(status, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);

        var footer = new Grid();
        footer.Children.Add(status);

        var body = new Grid();
        body.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        body.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        body.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        body.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        body.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        body.Children.Add(header);
        Grid.SetRow(toolbar, 1); body.Children.Add(toolbar);
        Grid.SetRow(historyHint, 2); body.Children.Add(historyHint);
        Grid.SetRow(listScroll, 3); body.Children.Add(listScroll);
        Grid.SetRow(footer, 4); body.Children.Add(footer);

        toolbar.Tag = "blocksToolbar";
        historyHint.Tag = "historyHint";
        body.Tag = "commandPanelBody";

        var card = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(252, 17, 25, 38)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(255, 72, 108, 128)),
            BorderThickness = new Thickness(1.5), CornerRadius = new CornerRadius(10),
            Padding = new Thickness(18, 14, 18, 14), MaxWidth = 920,
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Stretch,
            Margin = new Thickness(0, 18, 0, 18), Child = body,
            Shadow = new Microsoft.UI.Xaml.Media.ThemeShadow()
        };
        AutomationProperties.SetAutomationId(card, "CommandPanelCard");

        CommandPanelOverlay.Children.Clear();
        CommandPanelOverlay.Children.Add(card);

        commandPanelCard = card;
        commandPanelTitle = title;
        commandPanelSummary = summary;
        commandSearchBox = search;
        commandScopeBox = scope;
        commandScrollViewer = listScroll;
        commandListHost = listHost;
        commandPanelStatus = status;
    }

    private bool commandPanelSearchReady(TerminalCommandPanelMode mode) =>
        commandSearchBox != null && commandListHost != null && commandPanelCard != null;

    private void ApplyCommandToolbarVisibility()
    {
        if (commandPanelCard?.Child is not Grid body) return;
        bool blocks = commandPanelMode == TerminalCommandPanelMode.Blocks;
        foreach (var child in body.Children)
        {
            if (child is Grid g && Equals(g.Tag, "blocksToolbar"))
            {
                foreach (var control in g.Children)
                    control.Visibility = blocks || control == commandSearchBox ? Visibility.Visible : Visibility.Collapsed;
                if (commandSearchBox != null) Grid.SetColumnSpan(commandSearchBox, blocks ? 1 : g.ColumnDefinitions.Count);
            }
            if (child is Border b && Equals(b.Tag, "historyHint")) b.Visibility = !blocks ? Visibility.Visible : Visibility.Collapsed;
        }
        if (commandSearchBox != null)
        {
            string placeholder = blocks ? "搜索命令或输出…" : "搜索当前会话历史命令…";
            commandSearchBox.PlaceholderText = placeholder;
        }
    }

    private void RenderCommandPanel(double preserveOffset = 0)
    {
        if (commandPanelMode is not { } mode || commandPanelSource is not { } vt ||
            commandListHost == null || commandPanelTitle == null || commandPanelSummary == null)
            return;

        ApplyCommandToolbarVisibility();
        commandTextCache.Clear();
        string query = commandSearchBox?.Text ?? string.Empty;
        string flatQuery = query.Trim();
        commandListHost.Children.Clear();

        if (mode == TerminalCommandPanelMode.History)
        {
            var all = vt.CommandHistory.Where(h => h.OwnerId == vt.Commands.OwnerId).ToList();
            commandHistoryMatches = flatQuery.Length == 0 ? all
                : all.Where(h => h.Text.Contains(flatQuery, StringComparison.OrdinalIgnoreCase)).ToList();
            if (commandHistoryMatches.Count > 0)
                commandHistoryIndex = Math.Clamp(commandHistoryIndex, 0, commandHistoryMatches.Count - 1);
            else commandHistoryIndex = -1;

            commandPanelTitle.Text = "当前会话历史搜索";
            commandPanelSummary.Text = $"{SourceTitle()}: 共 {all.Count} 条去重历史，显示 {commandHistoryMatches.Count} 条 · 回填后绝不自动回车";
            for (int i = 0; i < commandHistoryMatches.Count; i++)
            {
                var entry = commandHistoryMatches[i];
                bool selected = i == commandHistoryIndex;
                string summary = CommandShortcutPolicy.Summary(entry.Text, 150);
                string meta = $"{entry.SubmittedAt:HH:mm:ss} · {TerminalCommandLabels.OriginTitle(entry.Origin)}" +
                    (entry.Text.Contains('\n') ? " · 多行（回填依赖 bracketed paste）" : string.Empty);
                var card = new Border
                {
                    Background = new SolidColorBrush(selected ? Color.FromArgb(255, 30, 54, 64) : Color.FromArgb(255, 23, 33, 49)),
                    BorderBrush = new SolidColorBrush(selected ? Color.FromArgb(255, 115, 228, 195) : Color.FromArgb(255, 49, 67, 92)),
                    BorderThickness = new Thickness(selected ? 2 : 1), CornerRadius = new CornerRadius(6),
                    Padding = new Thickness(10, 6, 10, 6)
                };
                var button = new Button
                {
                    Background = new SolidColorBrush(Colors.Transparent),
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Left,
                    Padding = new Thickness(4),
                    Content = BuildHistoryItemContent(summary, meta)
                };
                AutomationProperties.SetAutomationId(button, $"HistoryItem-{i}");
                AutomationProperties.SetName(button, summary);
                AutomationProperties.SetHelpText(button, meta);
                var captured = entry;
                button.Click += (_, _) => InsertHistoryEntry(captured);
                card.Child = button;
                commandListHost.Children.Add(card);
            }
            if (commandHistoryMatches.Count == 0)
                commandListHost.Children.Add(EmptyMessage("没有匹配的历史命令。命令须在当前 shell 提示符下正常提交后才会记录（密码输入与全屏程序不会记录）。"));
        }
        else
        {
            var blocks = vt.CommandBlocks;
            int scope = (commandScopeBox?.SelectedItem as ComboBoxItem)?.Tag is int tag ? tag : 0;
            var matches = new List<TerminalCommandBlockInfo>();
            foreach (var block in blocks)
            {
                if (flatQuery.Length == 0) { matches.Add(block); continue; }
                bool hit = false;
                if (scope != 1 && block.Command != null && block.Command.Contains(flatQuery, StringComparison.OrdinalIgnoreCase))
                    hit = true;
                if (!hit && scope != 0)
                {
                    string? text = CachedBlockText(vt, block.Id);
                    if (text != null && text.Contains(flatQuery, StringComparison.OrdinalIgnoreCase)) hit = true;
                }
                if (hit) matches.Add(block);
            }
            matches.Reverse(); // Newest first in the browser; terminal keeps chronological order.
            commandBlockMatches = matches;
            if (matches.Count > 0) commandBlockIndex = Math.Clamp(commandBlockIndex, 0, matches.Count - 1);
            else commandBlockIndex = -1;

            commandPanelTitle.Text = "命令块浏览与搜索";
            int foldedCount = 0;
            if (vt.Frame(true).FoldStates is { } fs) foreach (var s in fs.Values) if (s.IsFolded) foldedCount++;
            commandPanelSummary.Text = $"{SourceTitle()}: 共 {blocks.Count} 块，匹配 {matches.Count} 块，当前折叠 {foldedCount} 块 · " +
                "OSC 133 优先、提示符保守推断 · 面板覆盖显示不改变远端 PTY 尺寸";

            for (int i = 0; i < matches.Count; i++)
                commandListHost.Children.Add(BuildBlockCard(vt, matches[i], i == commandBlockIndex));
            if (matches.Count == 0)
                commandListHost.Children.Add(EmptyMessage(blocks.Count == 0
                    ? "当前会话尚未识别到命令块。支持 OSC 133 的 shell 自动上报精确边界；普通 bash 通过提示符与输入回显保守推断。"
                    : "没有匹配的命令块。可切换上方搜索范围（搜命令 / 搜输出 / 命令+输出）。"));
        }

        if (preserveOffset > 0 && commandScrollViewer != null)
        {
            double targetOffset = preserveOffset;
            DispatcherQueue.TryEnqueue(() => commandScrollViewer?.ChangeView(null, targetOffset, null, true));
        }
    }

    private static UIElement BuildHistoryItemContent(string summary, string meta)
    {
        var stack = new StackPanel { Spacing = 3 };
        stack.Children.Add(new TextBlock
        {
            Text = summary, FontFamily = new FontFamily("Cascadia Mono"), FontSize = 14,
            Foreground = new SolidColorBrush(Color.FromArgb(255, 232, 239, 249)),
            TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = false
        });
        stack.Children.Add(new TextBlock
        {
            Text = meta, FontSize = 11, Foreground = new SolidColorBrush(Color.FromArgb(255, 150, 170, 196))
        });
        return stack;
    }

    private string SourceTitle()
    {
        if (commandPanelSession != null)
            return $"会话 {commandPanelSession.Alias} · {(commandPanelSession.Writable ? "已连接" : "已断开（历史只读，不可回填）")}";
        return "本地演示终端";
    }

    private string? CachedBlockText(VtSession vt, Guid id)
    {
        if (commandTextCache.TryGetValue(id, out var text)) return text;
        try { text = vt.CommandBlockText(id); } catch (Exception) { text = null; }
        commandTextCache[id] = text;
        return text;
    }

    private Border BuildBlockCard(VtSession vt, TerminalCommandBlockInfo block, bool selected)
    {
        bool expanded = expandedCommandDetails.Contains(block.Id);
        bool isFolded = false;
        int hiddenRows = 0;
        try
        {
            var frame = vt.Frame();
            if (frame.FoldStates != null && frame.FoldStates.TryGetValue(block.Id, out var st))
            { isFolded = st.IsFolded; hiddenRows = st.HiddenRows; }
        }
        catch (Exception) { }

        var card = new Border
        {
            Background = new SolidColorBrush(selected ? Color.FromArgb(255, 28, 48, 58) : Color.FromArgb(255, 23, 33, 49)),
            BorderBrush = new SolidColorBrush(selected ? Color.FromArgb(255, 115, 228, 195) : Color.FromArgb(255, 49, 67, 92)),
            BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(6),
            Padding = new Thickness(10, 6, 10, 8)
        };
        var stack = new StackPanel { Spacing = 6 };

        string commandLine = CommandShortcutPolicy.Summary(block.Command, 120);
        var headerButton = new Button
        {
            Background = new SolidColorBrush(Colors.Transparent),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Left,
            Padding = new Thickness(2),
            Content = new TextBlock
            {
                Text = $"{(expanded ? "▾" : "▸")} {commandLine}", FontFamily = new FontFamily("Cascadia Mono"),
                FontSize = 14, Foreground = new SolidColorBrush(Color.FromArgb(255, 232, 239, 249)),
                TextWrapping = TextWrapping.Wrap
            }
        };
        AutomationProperties.SetAutomationId(headerButton, $"CommandDetailToggle-{block.Id:N}");
        AutomationProperties.SetName(headerButton, commandLine);
        AutomationProperties.SetHelpText(headerButton, $"{block.StatusSummary} · 退出码 {(block.ExitCode?.ToString() ?? "未知")} · 退出码说明 {(block.ExitCode.HasValue ? "Shell 报告" : "未报告（保持为空）")}" +
            (isFolded ? $" · 已折叠 {hiddenRows} 行" : string.Empty));
        var blockId = block.Id;
        headerButton.Click += (_, _) =>
        {
            if (expandedCommandDetails.Contains(blockId)) expandedCommandDetails.Remove(blockId);
            else expandedCommandDetails.Add(blockId);
            RenderCommandPanel(commandScrollViewer?.VerticalOffset ?? 0);
        };
        stack.Children.Add(headerButton);

        string exitText = block.ExitCode.HasValue ? $"退出码 {block.ExitCode.Value}" : "退出码未知（不将提示符返回视为成功）";
        string foldText = isFolded ? $" · 已折叠 {hiddenRows} 行" : string.Empty;
        stack.Children.Add(new TextBlock
        {
            Text = $"{block.StatusSummary} · {exitText}{foldText}\n{block.StartedAt:HH:mm:ss}" +
                (block.EndedAt.HasValue ? $" – {block.EndedAt.Value:HH:mm:ss}" : " – 进行中/待确认") +
                (block.CanLocate ? string.Empty : " · 锚点已淘汰不可定位"),
            FontSize = 11, Foreground = new SolidColorBrush(block.ExitCode is > 0
                ? Color.FromArgb(255, 240, 182, 127) : Color.FromArgb(255, 150, 170, 196)),
            TextWrapping = TextWrapping.Wrap
        });

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var locate = ActionButton("定位高亮", $"CommandLocate-{block.Id:N}", block.CanLocate, () => LocateBlock(blockId));
        var fold = ActionButton(isFolded ? "展开输出" : "原位折叠", $"CommandFoldToggle-{block.Id:N}", block.CanFold || isFolded, () =>
        {
            vt.ToggleCommandFold(blockId);
            RefreshAfterFoldChange();
            RenderCommandPanel(commandScrollViewer?.VerticalOffset ?? 0);
        });
        var details = ActionButton(expanded ? "收起详情" : "详情", $"CommandDetailsButton-{block.Id:N}", true, () =>
        {
            if (expandedCommandDetails.Contains(blockId)) expandedCommandDetails.Remove(blockId);
            else expandedCommandDetails.Add(blockId);
            RenderCommandPanel(commandScrollViewer?.VerticalOffset ?? 0);
        });
        var copyText = ActionButton("复制完整块文本", $"CommandCopyText-{block.Id:N}", true, async () =>
        {
            string? raw = CachedBlockText(vt, blockId);
            if (raw == null)
            {
                ReportPanelStatus("块文本超过 1 MiB 上限或已滚出缓冲区，未写入剪贴板；原有剪贴板内容保持不变。");
                return;
            }
            ReportPanelStatus("正在按复制脱敏规则处理完整块文本…");
            var result = await CopyRedactedTextAsync(raw ?? string.Empty, CopySourceIdFor(vt), asPng: false, expectedVt: vt);
            if (commandPanelMode == TerminalCommandPanelMode.Blocks)
                ReportPanelStatus(result.Status == ClipboardCopyStatus.Copied ? $"完整块文本已复制（{result.Message}）" : result.Message);
        });
        var copyPng = ActionButton("复制为 PNG（脱敏重绘）", $"CommandCopyPng-{block.Id:N}", true, async () =>
        {
            string? raw = CachedBlockText(vt, blockId);
            if (raw == null)
            {
                ReportPanelStatus("块文本超过 1 MiB 上限或已滚出缓冲区，未生成 PNG 且剪贴板保持不变。");
                return;
            }
            ReportPanelStatus("正在脱敏并从脱敏文本重绘 PNG…");
            var result = await CopyRedactedTextAsync(raw ?? string.Empty, CopySourceIdFor(vt), asPng: true, expectedVt: vt);
            if (commandPanelMode == TerminalCommandPanelMode.Blocks)
                ReportPanelStatus(result.Status == ClipboardCopyStatus.Copied
                    ? $"已用脱敏后文本按当前终端字体/配色重绘 PNG 并写入剪贴板（{result.Message}）" : result.Message);
        });
        actions.Children.Add(locate);
        actions.Children.Add(fold);
        actions.Children.Add(details);
        actions.Children.Add(copyText);
        actions.Children.Add(copyPng);
        stack.Children.Add(actions);

        if (expanded)
        {
            string? full = CachedBlockText(vt, blockId);
            var detailBox = new TextBox
            {
                IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
                FontFamily = new FontFamily("Cascadia Mono"), FontSize = 12, MaxHeight = 190,
                Text = full ?? "块文本已滚出 scrollback 或超过大小上限，无法完整读取。",
                Background = new SolidColorBrush(Color.FromArgb(255, 13, 19, 29)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(255, 45, 60, 80)),
                BorderThickness = new Thickness(1), Padding = new Thickness(8)
            };
            AutomationProperties.SetAutomationId(detailBox, $"CommandDetailText-{block.Id:N}");
            AutomationProperties.SetName(detailBox, "命令块完整文本详情");
            stack.Children.Add(detailBox);
        }

        card.Child = stack;
        return card;
    }

    private static Button ActionButton(string label, string automationId, bool enabled, Action action)
    {
        var button = new Button
        {
            Content = label, IsEnabled = enabled, FontSize = 11,
            Padding = new Thickness(8, 4, 8, 4), MinHeight = 28
        };
        AutomationProperties.SetAutomationId(button, automationId);
        AutomationProperties.SetName(button, label);
        button.Click += (_, _) => action();
        return button;
    }

    private static Button ActionButton(string label, string automationId, bool enabled, Func<Task> action)
    {
        var button = new Button
        {
            Content = label, IsEnabled = enabled, FontSize = 11,
            Padding = new Thickness(8, 4, 8, 4), MinHeight = 28
        };
        AutomationProperties.SetAutomationId(button, automationId);
        AutomationProperties.SetName(button, label);
        button.Click += async (_, _) => await action();
        return button;
    }

    private static TextBlock EmptyMessage(string text) => new()
    {
        Text = text, TextWrapping = TextWrapping.Wrap, FontSize = 12,
        Margin = new Thickness(4, 10, 4, 10), Foreground = new SolidColorBrush(Color.FromArgb(255, 150, 170, 196))
    };

    private void LocateBlock(Guid id)
    {
        var vt = commandPanelSource;
        if (vt == null) return;
        bool located = vt.LocateCommandBlock(id);
        CloseCommandPanels(false, clearHighlight: false);
        if (located)
        {
            vt.SetCommandHighlight(id);
            Refresh(true);
            ReportCommandNotice("已定位到原始滚屏中的命令块并以青色边框高亮；点击终端或 Esc 可继续操作。");
        }
        else ReportCommandNotice("该命令块的锚点已滚出 scrollback，无法定位。");
        FocusTerminal();
    }

    private void ToggleBlockFoldById(VtSession vt, Guid id)
    {
        bool ok = vt.ToggleCommandFold(id);
        RefreshAfterFoldChange();
        if (!ok) ReportCommandNotice("该命令块当前不可折叠（仅已完成且位于光标上方的命令输出可折叠）。");
    }

    private void RefreshAfterFoldChange()
    {
        if (commandPanelSource == null) return;
        Refresh(true);
        foreach (var pane in Panes.ToArray())
            if (ReferenceEquals(pane.Session.Vt, commandPanelSource) && pane != currentPane && pane.Group == currentPane?.Group)
                RefreshPassivePane(pane, true);
    }

    private bool CommandPanelPreviewKey(KeyRoutedEventArgs e, bool ctrl, bool shift, bool alt)
    {
        if (commandPanelMode is not { } mode) return false;
        if (commandSearchComposing) return false; // IME composition owns its candidate keys.

        if (ctrl && !alt && !shift && e.Key == VirtualKey.R)
        {
            // Ctrl+R inside the already-open history panel re-focuses the query box; it never
            // leaks 0x12 to the shell while the overlay is covering the terminal.
            if (mode == TerminalCommandPanelMode.History && commandSearchBox != null)
            {
                commandSearchBox.Focus(FocusState.Programmatic);
                commandSearchBox.SelectAll();
            }
            return true;
        }
        if (e.Key == VirtualKey.Escape) { CloseCommandPanels(true); return true; }
        if (ctrl && e.Key == VirtualKey.F && commandSearchBox != null)
        {
            commandSearchBox.Focus(FocusState.Programmatic);
            commandSearchBox.SelectAll();
            return true;
        }
        if (e.Key == VirtualKey.Up || e.Key == VirtualKey.Down)
        {
            int delta = e.Key == VirtualKey.Up ? -1 : 1;
            if (mode == TerminalCommandPanelMode.History && commandHistoryMatches.Count > 0)
            {
                commandHistoryIndex = (Math.Max(0, commandHistoryIndex) + delta + commandHistoryMatches.Count) % commandHistoryMatches.Count;
                double offset = commandScrollViewer?.VerticalOffset ?? 0;
                RenderCommandPanel(offset);
                BringItemIntoView(commandHistoryIndex, history: true);
            }
            else if (mode == TerminalCommandPanelMode.Blocks && commandBlockMatches.Count > 0)
            {
                commandBlockIndex = (Math.Max(0, commandBlockIndex) + delta + commandBlockMatches.Count) % commandBlockMatches.Count;
                double offset = commandScrollViewer?.VerticalOffset ?? 0;
                RenderCommandPanel(offset);
                BringItemIntoView(commandBlockIndex, history: false);
            }
            return true;
        }
        if (e.Key == VirtualKey.Enter && !ctrl && !alt && !shift)
        {
            if (mode == TerminalCommandPanelMode.History)
            {
                if (commandHistoryIndex >= 0 && commandHistoryIndex < commandHistoryMatches.Count)
                    InsertHistoryEntry(commandHistoryMatches[commandHistoryIndex]);
                return true;
            }
            if (commandBlockIndex >= 0 && commandBlockIndex < commandBlockMatches.Count)
            {
                var id = commandBlockMatches[commandBlockIndex].Id;
                if (expandedCommandDetails.Contains(id)) expandedCommandDetails.Remove(id);
                else expandedCommandDetails.Add(id);
                RenderCommandPanel(commandScrollViewer?.VerticalOffset ?? 0);
                return true;
            }
        }
        // Plain typing and other chords stay inside the overlay; Input.OnKey never forwards
        // them to the PTY while commandPanelMode is non-null.
        return false;
    }

    private void BringItemIntoView(int index, bool history)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (commandListHost == null || index < 0 || index >= commandListHost.Children.Count) return;
            commandListHost.Children[index].StartBringIntoView();
        });
    }

    private void InsertHistoryEntry(TerminalHistoryEntry entry)
    {
        var vt = commandPanelSource;
        var session = commandPanelSession;
        // Hard isolation checks: a stale entry can never be sent to a different PTY, a switched
        // tab/split, a closed pane or a pane that moved onto an alternate screen.
        bool valid = commandPanelMode == TerminalCommandPanelMode.History
            && entry.OwnerId == vt?.Commands.OwnerId
            && vt != null && !closed
            && ReferenceEquals(terminal, vt)
            && ReferenceEquals(commandPanelPane, currentPane)
            && !composing && !commandSearchComposing
            && CanOpenHistoryPanel(vt)
            && (session == null || (ReferenceEquals(remote, session) && session.Writable))
            && AcceptInput;

        if (!valid || vt == null)
        {
            ReportPanelStatus("会话目标或输入状态已改变（切窗格、断线、全屏程序或组合输入中），历史未发送。");
            CloseCommandPanels(true);
            ReportCommandNotice("历史搜索已失效关闭：目标会话或输入状态已改变，未向远端发送任何内容。");
            return;
        }

        string? clean = CommandShortcutPolicy.PrepareHistoryInsertion(entry.Text);
        if (clean == null)
        {
            ReportPanelStatus("该历史条目仅包含换行，已忽略，未发送任何内容。");
            return;
        }

        byte[]? encoded;
        try { encoded = vt.Paste(Encoding.UTF8.GetBytes(clean)); }
        catch (Exception error)
        {
            ReportPanelStatus($"粘贴编码失败，未发送：{error.Message}");
            return;
        }
        if (encoded == null || encoded.Length == 0 || encoded[^1] is (byte)'\r' or (byte)'\n')
        {
            ReportPanelStatus("终端当前拒绝粘贴（多行历史须启用 bracketed paste 才能安全插入），未发送任何内容。");
            return;
        }

        bool sent = session != null
            ? session.SendUserInput(encoded)
            : CaptureLocalHistoryInsertion(vt, encoded);
        if (!sent)
        {
            ReportPanelStatus("输入队列已关闭或已满，历史未完整入队；请核对远端输入行。");
            return;
        }

        CloseCommandPanels(false);
        FocusTerminal();
        ReportCommandNotice($"已回填历史到「{(session != null ? session.Alias : "本地终端")}」输入行，未回车、未执行；请核对后手动按 Enter。");
    }

    private bool CaptureLocalHistoryInsertion(VtSession vt, byte[] encoded)
    {
        Capture("片段", encoded);
        if (remote == null)
        {
            // Demo pane has local echo only; strip the bracketed-paste wrapper if present for display.
            string plain = Encoding.UTF8.GetString(encoded);
            if (plain.StartsWith("\u001b[200~", StringComparison.Ordinal) && plain.EndsWith("\u001b[201~", StringComparison.Ordinal))
                plain = plain[6..^6];
            Echo(plain);
        }
        return true;
    }

    private void ReportPanelStatus(string message)
    {
        if (commandPanelStatus != null)
        {
            commandPanelStatus.Text = message;
            AutomationProperties.SetHelpText(commandPanelStatus, message);
        }
    }

    private void ReportCommandNotice(string message)
    {
        if (commandPanelMode != null) ReportPanelStatus(message);
        Bytes.Text = message;
        ToolTipService.SetToolTip(Bytes, message);
        AutomationProperties.SetHelpText(Bytes, message);
        if (currentPane != null) Status.Text = message;
        AutomationProperties.SetHelpText(Status, message);
        ToolTipService.SetToolTip(Status, message);
    }

    // ---- B6: redacted clipboard copy (text and re-rendered PNG) ----

    private Task<ClipboardCopyResult> CopyRedactedTextAsync(string text, Guid sourceId)
        => CopyRedactedTextAsync(text, sourceId, asPng: false, expectedVt: null);

    private Task<ClipboardCopyResult> CopyRedactedTextAsync(string? text, Guid sourceId, bool asPng, VtSession? expectedVt)
    {
        var source = client;
        VtSession? vt = expectedVt ?? terminal;
        var session = vt != null
            ? Panes.FirstOrDefault(p => ReferenceEquals(p.Session.Vt, vt))?.Session ?? (ReferenceEquals(remote?.Vt, vt) ? remote : null)
            : null;

        Func<string, CancellationToken, Task<string>>? redact = source != null && source.Supports("redact.clipboard")
            ? async (raw, ct) => (await source.RedactClipboard(raw, ct).ConfigureAwait(false)).Redacted
            : null;

        return commandCopyCenter.CopyAsync(text, sourceId, redact, redacted =>
        {
            if (closed || !ReferenceEquals(client, source))
                throw new InvalidOperationException("window or daemon closed");
            if (session != null && !session.Writable)
                throw new InvalidOperationException("session disconnected");
            if (asPng)
            {
                byte[] png = RenderRedactedPng(redacted);
                RunOnUiThreadSync(() => WritePngToClipboard(png));
            }
            else
            {
                RunOnUiThreadSync(() => WriteTextToClipboard(redacted));
            }
        });
    }

    private void RunOnUiThreadSync(Action action)
    {
        if (Root.DispatcherQueue.HasThreadAccess) { action(); return; }
        var completion = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!Root.DispatcherQueue.TryEnqueue(() =>
        {
            try { action(); completion.TrySetResult(true); }
            catch (Exception error) { completion.TrySetException(error); }
        })) throw new InvalidOperationException("UI dispatcher unavailable");
        completion.Task.GetAwaiter().GetResult();
    }

    private static void WriteTextToClipboard(string text)
    {
        var package = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
        package.SetText(text);
        Clipboard.SetContent(package);
        Clipboard.Flush();
    }

    private void WritePngToClipboard(byte[] png)
    {
        var stream = new InMemoryRandomAccessStream();
        using (var writer = new DataWriter(stream))
        {
            writer.WriteBytes(png);
            writer.StoreAsync().AsTask().GetAwaiter().GetResult();
            // DataWriter.Dispose closes the underlying stream; detach so Seek/SetBitmap can use it.
            writer.DetachStream();
        }
        stream.Seek(0);
        var package = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
        package.SetBitmap(RandomAccessStreamReference.CreateFromStream(stream));
        Clipboard.SetContent(package);
        Clipboard.Flush();
        lastClipboardStream?.Dispose();
        lastClipboardStream = stream;
    }

    /// <summary>Renders ONLY the redacted text with the current terminal font family/size and
    /// terminal foreground/background colors. Never screenshots the terminal surface.</summary>
    private byte[] RenderRedactedPng(string redactedText)
    {
        float pointSize = fontSize;
        float charWidth = pointSize * 0.6f;
        float lineHeight = pointSize * 1.5f;
        int wrapUnits = Math.Clamp((int)(7600 / charWidth), 24, 200);
        var lines = WrapForPng(redactedText.Replace("\r\n", "\n").Replace('\r', '\n'), wrapUnits);
        int maxLines = Math.Max(2, Math.Min(800, (int)((16000 - 32) / lineHeight)));
        bool truncated = lines.Count > maxLines;
        if (truncated) lines = lines.Take(maxLines - 1).Concat(new[] { "…（块过长，图片已截断；请改用复制完整块文本查看全部）" }).ToList();

        int maxUnits = lines.Count == 0 ? 1 : lines.Max(LineUnits);
        float width = Math.Clamp((float)Math.Ceiling(maxUnits * charWidth) + 32, 160, 8192);
        float height = Math.Clamp((float)Math.Ceiling(lines.Count * lineHeight) + 32, 64, 16000);

        using var device = new CanvasDevice();
        using var target = new CanvasRenderTarget(device, width, height, 96f);
        using (var session = target.CreateDrawingSession())
        {
            session.Clear(Renderer.TerminalBackground);
            var format = new CanvasTextFormat
            {
                FontFamily = "Cascadia Mono", FontSize = pointSize,
                WordWrapping = CanvasWordWrapping.NoWrap, Options = CanvasDrawTextOptions.EnableColorFont
            };
            session.DrawText(string.Join("\n", lines), new Vector2(16, 16), Renderer.TerminalForeground, format);
            format.Dispose();
        }

        byte[] pixels = target.GetPixelBytes();
        using var stream = new InMemoryRandomAccessStream();
        var encoder = BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream).AsTask().GetAwaiter().GetResult();
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, (uint)width, (uint)height, 96, 96, pixels);
        encoder.FlushAsync().AsTask().GetAwaiter().GetResult();
        using var reader = new DataReader(stream.GetInputStreamAt(0)) { InputStreamOptions = InputStreamOptions.Partial };
        reader.LoadAsync((uint)stream.Size).AsTask().GetAwaiter().GetResult();
        byte[] png = new byte[stream.Size];
        reader.ReadBytes(png);
        return png;
    }

    private static int LineUnits(string line)
    {
        int units = 0;
        foreach (char c in line) units += c < 0x7f ? 1 : 2;
        return units;
    }

    private static List<string> WrapForPng(string text, int maxUnits)
    {
        var result = new List<string>();
        foreach (string raw in text.Split('\n'))
        {
            if (raw.Length == 0) { result.Add(string.Empty); continue; }
            var current = new StringBuilder();
            int units = 0;
            foreach (char c in raw)
            {
                int w = c < 0x7f ? 1 : 2;
                if (units + w > maxUnits && current.Length > 0)
                {
                    result.Add(current.ToString());
                    current.Clear();
                    units = 0;
                }
                current.Append(c);
                units += w;
            }
            result.Add(current.ToString());
        }
        return result.Count == 0 ? new List<string> { string.Empty } : result;
    }

    // ---- B4 UI: left-edge command gutter markers & context menu ----

    private void UpdateCommandMarkers(TerminalSurface view, TerminalPane? pane, VtFrame frame)
    {
        if (view.Gutter == null) return;
        var ranges = frame.CommandRanges;
        var sb = new StringBuilder();
        sb.Append(frame.Alternate ? 'A' : 'P').Append(frame.RawRows != null ? 'F' : 'U')
          .Append('|').Append(cellHeight.ToString("F2")).Append('|');
        if (ranges != null && !frame.Alternate)
            foreach (var r in ranges)
                sb.Append(r.Id.ToString("N")).Append(':').Append(r.HeaderRow?.ToString() ?? "-").Append(':')
                  .Append(r.FoldState?.IsFolded == true ? "1" : "0").Append(';');
        string signature = sb.ToString();
        if (gutterSignatures.TryGetValue(view, out var previousSig) && previousSig == signature) return;
        gutterSignatures[view] = signature;

        view.Gutter.Children.Clear();
        if (ranges == null || frame.Alternate || !ranges.Any(r => r.HeaderRow != null))
        {
            view.Gutter.Visibility = Visibility.Collapsed;
            return;
        }

        VtSession? vt = pane?.Session.Vt ?? (ReferenceEquals(view, demoSurface) ? demoTerminal : null);
        if (vt == null) { view.Gutter.Visibility = Visibility.Collapsed; return; }

        view.Gutter.Visibility = Visibility.Visible;
        double rowHeight = Math.Max(18, cellHeight);
        double topInset = view.Surface.Margin.Top; // Preview sits inside Surface's 16px top margin.
        foreach (var range in ranges)
        {
            if (range.HeaderRow is not int header) continue;
            bool folded = range.FoldState is { IsFolded: true };
            bool foldable = range.FoldState != null;
            var button = new Button
            {
                Width = 18, Height = Math.Min(rowHeight - 2, 26), MinWidth = 0, MinHeight = 0,
                Padding = new Thickness(0), FontSize = 12,
                HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top,
                Content = new FontIcon { Glyph = folded ? "\uE76C" : foldable ? "\uE70D" : "\uE782", FontSize = 11 },
                Background = new SolidColorBrush(folded
                    ? Color.FromArgb(235, 26, 66, 62) : Color.FromArgb(190, 26, 36, 50)),
                Foreground = new SolidColorBrush(folded
                    ? Color.FromArgb(255, 115, 228, 195) : Color.FromArgb(255, 158, 182, 210)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(180, 72, 108, 128)),
                BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(3)
            };
            string label = folded ? $"展开已折叠输出（{range.FoldState?.HiddenRows ?? 0} 行）" : foldable ? "折叠此命令输出" : "定位此命令块";
            AutomationProperties.SetName(button, label);
            AutomationProperties.SetAutomationId(button, foldable
                ? $"CommandGutterFold-{range.Id:N}" : $"CommandGutterMark-{range.Id:N}");
            ToolTipService.SetToolTip(button, $"{label} · 命令块");
            Guid id = range.Id;
            button.Click += (_, _) =>
            {
                if (pane != null && pane != currentPane) ActivatePane(pane);
                if (foldable) ToggleBlockFoldById(vt, id);
                else
                {
                    OpenCommandPanel(TerminalCommandPanelMode.Blocks);
                    LocateBlockFromExternal(vt, id);
                }
            };
            Canvas.SetTop(button, topInset + header * cellHeight + Math.Max(0, (cellHeight - Math.Min(rowHeight - 2, 26)) / 2));
            Canvas.SetLeft(button, 1);
            view.Gutter.Children.Add(button);
        }
    }

    private void LocateBlockFromExternal(VtSession vt, Guid id)
    {
        bool located = vt.LocateCommandBlock(id);
        CloseCommandPanels(false, clearHighlight: false);
        if (located)
        {
            vt.SetCommandHighlight(id);
            Refresh(true);
        }
        FocusTerminal();
    }

    private MenuFlyout BuildCommandContextFlyout(TerminalPane? pane)
    {
        var menu = new MenuFlyout();
        var copyItem = new MenuFlyoutItem { Text = "复制选区（经脱敏）" };
        AutomationProperties.SetAutomationId(copyItem, "CommandMenuCopy");
        copyItem.Click += (_, _) => { if (pane != null && pane != currentPane) ActivatePane(pane); Copy(menu, new RoutedEventArgs()); };
        var pasteItem = new MenuFlyoutItem { Text = "粘贴" };
        AutomationProperties.SetAutomationId(pasteItem, "CommandMenuPaste");
        pasteItem.Click += (_, _) => { if (pane != null && pane != currentPane) ActivatePane(pane); Paste(menu, new RoutedEventArgs()); };

        var blocksItem = new MenuFlyoutItem { Text = "命令块浏览与搜索…" };
        AutomationProperties.SetAutomationId(blocksItem, "CommandMenuBlocks");
        blocksItem.Click += (_, _) => { if (pane != null && pane != currentPane) ActivatePane(pane); OpenCommandPanel(TerminalCommandPanelMode.Blocks); };

        var historyItem = new MenuFlyoutItem { Text = "历史搜索与回填… (Ctrl+R)" };
        AutomationProperties.SetAutomationId(historyItem, "CommandMenuHistory");
        historyItem.Click += (_, _) => { if (pane != null && pane != currentPane) ActivatePane(pane); OpenCommandPanel(TerminalCommandPanelMode.History); };

        var toggleBlockItem = new MenuFlyoutItem { Text = "折叠此命令输出", Visibility = Visibility.Collapsed };
        AutomationProperties.SetAutomationId(toggleBlockItem, "CommandMenuToggleBlock");
        var foldAllItem = new MenuFlyoutItem { Text = "折叠全部已完成输出" };
        AutomationProperties.SetAutomationId(foldAllItem, "CommandMenuFoldAll");
        foldAllItem.Click += (_, _) =>
        {
            if (pane != null && pane != currentPane) ActivatePane(pane);
            if (terminal?.FoldAllCompleted() == true) { Refresh(true); ReportCommandNotice("已折叠全部可折叠的已完成命令输出。"); }
            else ReportCommandNotice("当前没有可折叠的已完成命令输出。");
        };
        var expandAllItem = new MenuFlyoutItem { Text = "展开全部输出折叠" };
        AutomationProperties.SetAutomationId(expandAllItem, "CommandMenuExpandAll");
        expandAllItem.Click += (_, _) =>
        {
            if (pane != null && pane != currentPane) ActivatePane(pane);
            terminal?.ExpandAllFolds();
            Refresh(true);
            ReportCommandNotice("已展开全部折叠输出。");
        };

        Guid contextBlockId = Guid.Empty;
        toggleBlockItem.Click += (_, _) =>
        {
            if (contextBlockId == Guid.Empty) return;
            if (pane != null && pane != currentPane) ActivatePane(pane);
            var vt = pane?.Session.Vt ?? terminal;
            if (vt != null) ToggleBlockFoldById(vt, contextBlockId);
        };

        menu.Items.Add(copyItem);
        menu.Items.Add(pasteItem);
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(blocksItem);
        menu.Items.Add(historyItem);
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(toggleBlockItem);
        menu.Items.Add(foldAllItem);
        menu.Items.Add(expandAllItem);

        menu.Opening += (_, _) =>
        {
            var vt = pane?.Session.Vt ?? terminal;
            bool canFold = false;
            contextBlockId = Guid.Empty;
            if (vt != null && !frameIsAlternate(pane))
            {
                // Resolve the block whose header/first span owns the right-clicked cell.
                var layout = vt.ScrollbackLayout();
                Point pos = mousePosition;
                int localY = (int)(pos.Y / Math.Max(1, cellHeight));
                var activeRows = pane?.View.Frame?.RawRows;
                int rawY = activeRows != null && localY >= 0 && localY < activeRows.Length ? activeRows[localY] : layout.RawRowFor(layout.Top + localY);
                foreach (var span in layout.Spans)
                    if (rawY >= span.FirstRow && rawY <= span.LastRow) { contextBlockId = span.Id; break; }
            }
            toggleBlockItem.Visibility = contextBlockId != Guid.Empty ? Visibility.Visible : Visibility.Collapsed;
            if (contextBlockId != Guid.Empty)
            {
                bool isFolded = false;
                var frame = pane?.View.Frame ?? this.frame;
                if (frame?.FoldStates != null && frame.FoldStates.TryGetValue(contextBlockId, out var st)) isFolded = st.IsFolded;
                canFold = isFolded || (vt != null && vt.CommandBlocks.FirstOrDefault(b => b.Id == contextBlockId)?.CanFold == true);
                toggleBlockItem.Text = isFolded ? "展开此命令输出" : "原位折叠此命令输出";
                toggleBlockItem.IsEnabled = canFold;
            }
            bool historyReady = vt != null && CanOpenHistoryPanel(vt);
            historyItem.IsEnabled = historyReady;
            foldAllItem.IsEnabled = vt != null && !frameIsAlternate(pane);
            expandAllItem.IsEnabled = vt != null && !frameIsAlternate(pane);
            copyItem.IsEnabled = vt != null && selection != null;
            pasteItem.IsEnabled = vt != null && (remote == null || remote.Writable);
        };
        return menu;
    }

    private bool frameIsAlternate(TerminalPane? pane) =>
        (pane?.View.Frame ?? frame)?.Alternate ?? false;
}
