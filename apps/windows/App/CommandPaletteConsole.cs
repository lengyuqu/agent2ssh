using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace Agent2SSHNative;

/// <summary>
/// PW25 / F72, F47. The global command palette (Ctrl+Shift+P). It is an in-window overlay so it
/// works in standard, compact and focus layouts and even when every rail and toolbar is
/// collapsed. Every action is navigation, pre-fill, a copied tool name or a snippet insertion
/// without Enter — it never approves, deletes or runs a command.
/// </summary>
public sealed partial class MainWindow
{
    private bool paletteOpen, paletteComposing;
    private FrameworkElement? paletteReturnFocus;
    private PaletteEntry[] paletteVisible = [];

    private const string PaletteComposingHint = "输入法组合中：Enter 只提交候选项，不执行动作。";

    private void BindPalette()
    {
        PaletteInput.TextCompositionStarted += (_, _) =>
        {
            paletteComposing = true;
            if (paletteOpen) ShowPaletteMessage(PaletteComposingHint);
        };
        PaletteInput.TextCompositionEnded += (_, _) =>
        {
            paletteComposing = false;
            if (paletteOpen) RefreshPaletteEntries(resetSelection: true);
        };
        PaletteInput.LostFocus += (_, _) => paletteComposing = false;
    }

    private void OpenPaletteMenu(object sender, RoutedEventArgs e) => OpenPalette();

    internal void OpenPalette()
    {
        if (closed || closeDialog) return;
        if (settingsOpen) CloseSettings();
        if (!paletteOpen)
        {
            paletteReturnFocus = FocusManager.GetFocusedElement(Root.XamlRoot) as FrameworkElement;
            paletteOpen = true;
            CommandPaletteOverlay.Visibility = Visibility.Visible;
        }
        PaletteInput.Text = "";
        RefreshPaletteEntries(resetSelection: true);
        PaletteInput.Focus(FocusState.Programmatic);
        if (paletteVisible.Length > 0) PaletteResults.SelectedIndex = 0;
        if (client is { } source) _ = LoadPaletteAsync(source);
        else if (finding == null) _ = DiscoverHosts();
    }

    private async Task LoadPaletteAsync(DaemonClient source)
    {
        try
        {
            using var cancel = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            await LoadSnippets(source, cancel.Token);
            // A background load must not reset the user's current selection.
            if (!closed && paletteOpen && client == source) RefreshPaletteEntries(resetSelection: false);
        }
        catch (Exception) { }
    }

    internal void ClosePalette()
    {
        if (!paletteOpen) return;
        paletteOpen = false;
        paletteComposing = false;
        CommandPaletteOverlay.Visibility = Visibility.Collapsed;
        var previous = paletteReturnFocus;
        paletteReturnFocus = null;
        if (previous != null && !ReferenceEquals(previous, Input) && previous.IsLoaded &&
            previous.Visibility == Visibility.Visible && previous.Focus(FocusState.Programmatic)) return;
        FocusTerminal();
    }

    /// <summary>
    /// Runs before the terminal sees a key. While the palette's input is composing with an IME,
    /// no key is intercepted — Enter belongs to the IME, not to the selected action.
    /// </summary>
    private bool PaletteKey(VirtualKey key, bool ctrl, bool shift, bool alt)
    {
        if (paletteComposing || composing) return false;
        if (ctrl && shift && !alt && key == VirtualKey.P)
        {
            if (closeDialog) return false;
            if (paletteOpen) ClosePalette(); else OpenPalette();
            return true;
        }
        if (!paletteOpen) return false;
        switch (key)
        {
            case VirtualKey.Escape:
                ClosePalette();
                return true;
            case VirtualKey.Down:
                MovePaletteSelection(1);
                return true;
            case VirtualKey.Up:
                MovePaletteSelection(-1);
                return true;
            case VirtualKey.Enter:
                ExecutePaletteSelection();
                return true;
            default:
                return false;
        }
    }

    private void PaletteTextChanged(object sender, TextChangedEventArgs e)
    {
        if (paletteOpen) RefreshPaletteEntries(resetSelection: true);
    }

    /// <summary>Gives every result row a human-readable accessible name (Title · Detail)
    /// instead of the record's internal dump.</summary>
    private void PaletteContainerChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.Item is PaletteEntry entry)
            AutomationProperties.SetName(args.ItemContainer, entry.AccessibleName);
    }

    private void PaletteSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!paletteOpen || PaletteResults.SelectedItem is not PaletteEntry entry) return;
        AutomationProperties.SetHelpText(PaletteResults, $"{entry.Title} · {entry.Detail}");
    }

    private void PaletteItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is PaletteEntry entry) DispatchPalette(entry);
    }

    private void MovePaletteSelection(int delta)
    {
        if (paletteVisible.Length == 0) return;
        int next = Math.Clamp(PaletteResults.SelectedIndex + delta, 0, paletteVisible.Length - 1);
        PaletteResults.SelectedIndex = next;
        if (paletteVisible[next] is { } entry) PaletteResults.ScrollIntoView(entry);
    }

    private void ExecutePaletteSelection()
    {
        if (PaletteResults.SelectedItem is PaletteEntry entry) DispatchPalette(entry);
        else if (paletteVisible.Length > 0) DispatchPalette(paletteVisible[0]);
    }

    private void RefreshPaletteEntries(bool resetSelection = false)
    {
        if (!paletteOpen) return;
        string? selectedId = (PaletteResults.SelectedItem as PaletteEntry)?.Id;
        int oldIndex = PaletteResults.SelectedIndex;
        var all = PaletteCatalog();
        paletteVisible = CommandPaletteModel.Filter(all, PaletteInput.Text).ToArray();
        PaletteResults.ItemsSource = paletteVisible;
        if (paletteVisible.Length == 0)
        {
            PaletteResults.SelectedIndex = -1;
        }
        else if (resetSelection || string.IsNullOrEmpty(selectedId))
        {
            PaletteResults.SelectedIndex = 0;
        }
        else
        {
            int index = Array.FindIndex(paletteVisible, entry => entry.Id == selectedId);
            if (index < 0) index = Math.Clamp(oldIndex, 0, paletteVisible.Length - 1);
            PaletteResults.SelectedIndex = index;
            PaletteResults.ScrollIntoView(paletteVisible[index]);
        }
        PaletteStatus.Text = paletteVisible.Length == 0
            ? (PaletteInput.Text.TrimStart().StartsWith('>') ? "没有匹配的 MCP 工具" : "没有匹配的命令或项目")
            : $"{paletteVisible.Length} 项 · ↑↓ 选择 · Enter 执行 · Esc 关闭 · 输入 > 仅搜索 MCP 工具";
        if (paletteComposing) PaletteStatus.Text = PaletteComposingHint;
        AutomationProperties.SetHelpText(PaletteStatus, PaletteStatus.Text);
    }

    /// <summary>Static commands plus the live hosts, tabs/panes, snippets and pending approvals.</summary>
    private List<PaletteEntry> PaletteCatalog()
    {
        var list = new List<PaletteEntry>(CommandPaletteModel.BuiltIn);
        if (inventory is { } snapshot)
        {
            foreach (var host in snapshot.Hosts.OrderBy(item => item.Name, StringComparer.OrdinalIgnoreCase))
            {
                list.Add(new PaletteEntry("host:" + host.Name, host.Name,
                    $"打开主机终端 · {host.Address}{(string.IsNullOrEmpty(host.Group) ? "" : " · " + host.Group)}",
                    "主机", $"{host.Name} {host.Address} {host.Group} {host.Env} {host.Role} {host.Owner} 主机 ssh host"));
            }
        }
        foreach (var group in tabs)
        {
            foreach (var pane in group.Layout.Panes)
            {
                string tabTitle = group.Item.Header as string ?? pane.Label;
                list.Add(new PaletteEntry("pane:" + pane.ViewId, $"切换窗格：{pane.Label}",
                    $"标签「{tabTitle}」 · {(ReferenceEquals(pane, currentPane) ? "当前活动窗格" : "切换到此窗格")}",
                    "终端窗格", $"{pane.Label} {tabTitle} {pane.Host.Address} 终端 窗格 标签 切换 terminal pane tab"));
            }
        }
        foreach (var snippet in snippets.OrderBy(item => item.Name, StringComparer.OrdinalIgnoreCase))
        {
            list.Add(new PaletteEntry("snippet:" + snippet.Name, $"插入片段：{snippet.Name}",
                $"{snippet.SingleLine}（插入当前窗格，不回车）",
                "命令片段", $"{snippet.Name} {snippet.Description} {snippet.Command} 片段 snippet 插入"));
        }
        var approvals = review?.Snapshot?.Approvals ?? [];
        foreach (var approval in approvals.Where(item => item.Status == "pending" && item.ExpiresAt > DateTimeOffset.UtcNow)
                     .OrderBy(item => item.ExpiresAt))
        {
            string command = approval.Command.Length > 48 ? approval.Command[..48] + "…" : approval.Command;
            list.Add(new PaletteEntry("approval:" + approval.Id, $"定位待审批：{approval.Host}",
                $"{approval.RiskLevel} · {command}", "待审批", $"{approval.Host} {approval.Command} 审批 approval 待审批"));
        }
        return list;
    }

    private void DispatchPalette(PaletteEntry entry)
    {
        string id = entry.Id;
        if (id.StartsWith(CommandPaletteModel.ToolPrefix, StringComparison.Ordinal))
        {
            string tool = id[CommandPaletteModel.ToolPrefix.Length..];
            var route = CommandPaletteModel.RouteForTool(tool);
            ClosePalette();
            var package = new DataPackage();
            package.SetText(tool);
            Clipboard.SetContent(package);
            // F47: copy the name and jump to the owning module. Navigation only — never a tool call.
            RunPaletteCommand(route.Id);
            SetStatusMessage($"已复制 MCP 工具名：{tool} · 已打开对应模块「{route.Label}」（未执行任何工具）");
            return;
        }
        if (id.StartsWith("snippet:", StringComparison.Ordinal))
        {
            InsertPaletteSnippet(id["snippet:".Length..]);
            return;
        }
        if (id.StartsWith("approval:", StringComparison.Ordinal))
        {
            if (Guid.TryParse(id["approval:".Length..], out var approvalId)) LocateApproval(approvalId);
            return;
        }
        if (id.StartsWith("host:", StringComparison.Ordinal))
        {
            string name = id["host:".Length..];
            var host = inventory?.Hosts.FirstOrDefault(item => item.Name == name);
            if (host == null)
            {
                ShowPaletteMessage($"主机「{name}」已不在当前列表中，请刷新后重试。");
                return;
            }
            ClosePalette();
            OpenTerminal(host, alwaysNew: false);
            return;
        }
        if (id.StartsWith("pane:", StringComparison.Ordinal))
        {
            if (!int.TryParse(id["pane:".Length..], out int viewId)) return;
            var pane = Panes.FirstOrDefault(item => item.ViewId == viewId);
            if (pane == null)
            {
                ShowPaletteMessage("该终端窗格已关闭。");
                return;
            }
            ClosePalette();
            SelectTerminalTab(pane);
            return;
        }
        ClosePalette();
        RunPaletteCommand(id);
    }

    /// <summary>Navigation-only dispatch shared by static commands and tool-module jumps.</summary>
    private void RunPaletteCommand(string id)
    {
        if (id.StartsWith(CommandPaletteModel.SettingsPrefix, StringComparison.Ordinal))
        {
            OpenSettings(id[CommandPaletteModel.SettingsPrefix.Length..]);
            return;
        }
        switch (id)
        {
            case "nav-terminal": Page(TerminalPage); break;
            case "nav-activity": ShowActivity(this, new RoutedEventArgs()); break;
            case "nav-approvals": ShowApprovals(this, new RoutedEventArgs()); break;
            case "nav-management": ShowManagement(this, new RoutedEventArgs()); break;
            case "nav-audit":
                ShowActivity(this, new RoutedEventArgs());
                ReviewTabs.SelectedIndex = AuditPaneIndex;
                break;
            case "nav-tunnels": ShowTunnels(this, new RoutedEventArgs()); break;
            case "nav-sessions": ShowSessions(); break;
            case "nav-containers": ShowContainers(); break;
            case "nav-snippets": ShowSnippets(); break;
            case "nav-recording": OpenManagementSection(RecordingPaneIndex); break;
            case "nav-diagnostics": OpenManagementSection(DiagnosticsPaneIndex); break;
            case "nav-help": OpenManagementSection(HelpPaneIndex); break;
            case "nav-agent": OpenManagementSection(AgentPaneIndex); break;
            case "open-execution":
                ShowExecutionForHost((HostList.SelectedItem as Item)?.Host ?? currentPane?.Host);
                break;
            case "open-playbooks": OpenPlaybooks(this, new RoutedEventArgs()); break;
            case "layout-standard": SelectMode(LayoutMode.Standard); break;
            case "layout-compact": SelectMode(LayoutMode.Compact); break;
            case "layout-focus": SelectMode(LayoutMode.Focus); break;
            default: SetStatusMessage($"未知命令：{id}"); break;
        }
    }

    private void OpenManagementSection(int index)
    {
        Page(ManagementPage);
        ManagementTabs.SelectedIndex = index;
        if (client is { } source) _ = LoadManagement(source);
        else if (finding == null) _ = DiscoverHosts();
    }

    private void ShowSessions()
    {
        Page(ActivityPage);
        ReviewTabs.SelectedIndex = SessionPaneIndex;
        UpdateActivity();
        if (review is { } connection) RenderEvents(connection);
        OpenReview();
        if (client is { } source) _ = LoadSessions(source);
    }

    private void InsertPaletteSnippet(string name)
    {
        var snippet = snippets.FirstOrDefault(item => item.Name == name);
        if (snippet == null)
        {
            ShowPaletteMessage($"片段「{name}」已不存在，请刷新后重试。");
            return;
        }
        if (remotePage || currentPane is not { Session.Writable: true })
        {
            ShowPaletteMessage("先打开一个 SSH 终端窗格，再插入片段。");
            return;
        }
        ClosePalette();
        InsertSnippet(snippet);
    }

    /// <summary>Opens the pending approval sidebar, selects the exact card by request id
    /// (never just a host filter that matches several requests) and never decides it.</summary>
    private void LocateApproval(Guid id)
    {
        var approval = review?.Snapshot?.Approvals.FirstOrDefault(item => item.Id == id);
        ClosePalette();
        if (approval == null)
        {
            SetStatusMessage("该待审批已不在当前快照中（可能已处理或过期）；请刷新状态核对。");
            return;
        }
        bool pending = approval.Status == "pending" && approval.ExpiresAt > DateTimeOffset.UtcNow;
        ModePreferences[LayoutRegion.Review] = RegionState.On;
        ApplyLayout();
        SaveLayout();
        SyncLayoutSwitches();
        locatedApprovalId = pending ? id : null;
        ApprovalFilter.Text = "";
        OpenReview();
        if (review is { } connection)
        {
            _ = ReadReview(connection);
            if (connection.Snapshot is { } snapshot) RenderCards(snapshot.Approvals);
            else RenderReview();
        }
        SetStatusMessage(pending
            ? $"已定位待审批：{approval.Host} · {Shorten(approval.Command)}（请在审批侧栏核对后明确决定）"
            : $"该请求状态为 {approval.Status} 或已过期，不再作为待审批定位，也未作任何决定。");
    }

    private void ShowPaletteMessage(string message)
    {
        PaletteStatus.Text = message;
        AutomationProperties.SetHelpText(PaletteStatus, message);
    }

    private void SetStatusMessage(string message)
    {
        Status.Text = message;
        ToolTipService.SetToolTip(Status, message);
        AutomationProperties.SetHelpText(Status, message);
    }
}
