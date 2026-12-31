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
    private bool paletteOpen, paletteComposing, paletteEnterHeld;
    private FrameworkElement? paletteReturnFocus;
    private PaletteEntry[] paletteVisible = [];
    private string paletteQuery = "";
    private DaemonClient? paletteSource, paletteSnippetSource;
    private HostEntry[] paletteHosts = [];
    private Snippet[] paletteSnippets = [];
    private int paletteLoad;
    private PaletteCopyRequest? paletteCopy;

    private sealed record PaletteCopyRequest(string EntryId, string Query, DaemonClient? Source);

    private const string PaletteComposingHint = "输入法组合中：Enter 只提交候选项，不执行动作。";
    private void BindPalette()
    {
        PaletteInput.TextCompositionStarted += (_, _) =>
        {
            paletteComposing = true;
            paletteCopy = null;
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

    private TerminalPane? paletteInputPane;

    internal void OpenPalette()
    {
        if (closed || closeDialog) return;
        if (paletteOpen) { PaletteInput.Focus(FocusState.Programmatic); return; }
        paletteReturnFocus = FocusManager.GetFocusedElement(Root.XamlRoot) as FrameworkElement;
        paletteInputPane = currentPane;
        paletteOpen = true;
        CommandPaletteOverlay.Visibility = Visibility.Visible;
        PaletteInput.Text = "";
        RefreshPaletteEntries(resetSelection: true);
        PaletteInput.Focus(FocusState.Programmatic);
        if (client == null && finding == null) _ = DiscoverHosts();
    }

    private async Task LoadPaletteAsync(DaemonClient source)
    {
        int generation = ++paletteLoad;
        try
        {
            using var cancel = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            var rows = await source.Snippets(cancel.Token);
            if (closed || !paletteOpen || client != source || paletteLoad != generation) return;
            paletteSnippets = rows;
            RefreshPaletteEntries();
        }
        catch (Exception) { }
    }

    internal void ClosePalette()
    {
        if (!paletteOpen) return;
        paletteOpen = false;
        paletteComposing = false;
        paletteCopy = null;
        paletteLoad++;
        paletteSource = paletteSnippetSource = null;
        paletteHosts = [];
        paletteSnippets = [];
        CommandPaletteOverlay.Visibility = Visibility.Collapsed;
        var previous = paletteReturnFocus;
        paletteReturnFocus = null;
        if (previous != null && previous.IsLoaded &&
            previous.Visibility == Visibility.Visible && previous.Focus(FocusState.Programmatic)) return;
        if (!remotePage && AcceptInput) FocusTerminal();
        else HostsTab.Focus(FocusState.Programmatic);
    }

    /// <summary>
    /// Runs before the terminal sees a key. While the palette's input is composing with an IME,
    /// no key is intercepted — Enter belongs to the IME, not to the selected action.
    /// </summary>
    private bool PaletteKey(VirtualKey key, bool ctrl, bool shift, bool alt, bool repeated)
    {
        if (key == VirtualKey.Enter)
        {
            // Key repeat can continue after the palette has opened another view.
            if (paletteEnterHeld && repeated) return true;
            if (!repeated) paletteEnterHeld = false;
        }
        if (paletteComposing || composing) return false;
        if (ctrl && shift && !alt && key == VirtualKey.P)
        {
            if (closeDialog) return false;
            if (!repeated)
            {
                if (paletteOpen) ClosePalette(); else OpenPalette();
            }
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
                if (!repeated)
                {
                    paletteEnterHeld = true;
                    ExecutePaletteSelection();
                }
                return true;
            default:
                return false;
        }
    }

    internal void PaletteTextChanged(object sender, TextChangedEventArgs e)
    {
        if (!paletteOpen || paletteQuery == PaletteInput.Text) return;
        paletteCopy = null;
        RefreshPaletteEntries(resetSelection: true);
    }

    /// <summary>Gives every result row a human-readable accessible name (Title · Detail)
    /// instead of the record's internal dump.</summary>
    internal void PaletteContainerChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue || args.Item is not PaletteEntry entry) return;
        AutomationProperties.SetName(args.ItemContainer, entry.AccessibleName);
        AutomationProperties.SetAutomationId(args.ItemContainer, "PaletteEntry-" + entry.Id);
    }

    internal void PaletteSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        var selected = PaletteResults.SelectedItem as PaletteEntry;
        if (selected != null && paletteCopy is { } request && request.EntryId != selected.Id)
            paletteCopy = null;
        AutomationProperties.SetHelpText(PaletteResults, selected?.AccessibleName ?? "");
    }

    internal void PaletteItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not PaletteEntry entry ||
            !paletteVisible.Any(row => ReferenceEquals(row, entry))) return;
        if (paletteQuery != PaletteInput.Text)
        {
            RefreshPaletteEntries(resetSelection: true);
            return;
        }
        PaletteResults.SelectedItem = entry;
        DispatchPalette(entry);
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
        if (paletteQuery != PaletteInput.Text) RefreshPaletteEntries(resetSelection: true);
        if (PaletteResults.SelectedItem is PaletteEntry entry) DispatchPalette(entry);
    }

    private void RefreshPaletteEntries(bool resetSelection = false)
    {
        if (!paletteOpen) return;
        string? selectedId = (PaletteResults.SelectedItem as PaletteEntry)?.Id;
        bool instanceChanged = paletteSource != client;
        string query = PaletteInput.Text;
        bool queryChanged = paletteQuery != query;
        if (instanceChanged || queryChanged) paletteCopy = null;
        if (queryChanged) resetSelection = true;
        paletteQuery = query;
        bool preserveHost = true;
        if (selectedId != null && CommandPaletteModel.HostTarget(selectedId) is { } target)
        {
            var oldHost = paletteHosts.FirstOrDefault(host => host.Name == target.Name);
            preserveHost = oldHost != null &&
                inventory?.Hosts.Any(host => !host.ChangesConnection(oldHost)) == true;
        }
        if (paletteSnippetSource != client)
        {
            paletteSnippetSource = client;
            paletteSnippets = [];
            if (client is { } source) _ = LoadPaletteAsync(source);
        }
        paletteSource = client;
        paletteHosts = inventory?.Hosts ?? [];
        var all = PaletteCatalog();
        var matches = CommandPaletteModel.Filter(all, query).ToArray();
        if (!instanceChanged && preserveHost && !resetSelection && paletteVisible.SequenceEqual(matches)) return;
        paletteVisible = matches;
        PaletteResults.ItemsSource = paletteVisible;
        if (paletteVisible.Length == 0)
        {
            PaletteResults.SelectedIndex = -1;
        }
        else if (resetSelection)
        {
            PaletteResults.SelectedIndex = 0;
        }
        else if (!instanceChanged && preserveHost && selectedId != null)
        {
            int index = Array.FindIndex(paletteVisible, entry => entry.Id == selectedId);
            PaletteResults.SelectedIndex = index;
            if (index >= 0) PaletteResults.ScrollIntoView(paletteVisible[index]);
        }
        else PaletteResults.SelectedIndex = -1;
        PaletteStatus.Text = paletteVisible.Length == 0
            ? (PaletteInput.Text.TrimStart().StartsWith('>') ? "没有匹配的 MCP 工具" : "没有匹配的命令或项目")
            : $"{paletteVisible.Length} 项 · ↑↓ 选择 · Enter 打开或复制 · Esc 关闭 · > 搜索 MCP 工具";
        if (paletteComposing) PaletteStatus.Text = PaletteComposingHint;
        AutomationProperties.SetHelpText(PaletteStatus, PaletteStatus.Text);
    }

    /// <summary>Static commands plus the live hosts, tabs/panes, snippets and pending approvals.</summary>
    private List<PaletteEntry> PaletteCatalog()
    {
        var list = new List<PaletteEntry>();
        foreach (var entry in CommandPaletteModel.BuiltIn)
        {
            if (!entry.Id.StartsWith(CommandPaletteModel.ToolPrefix, StringComparison.Ordinal))
                list.Add(entry);
            else
            {
                var route = CommandPaletteModel.RouteForTool(entry.Title);
                string? reason = PaletteToolUnavailable(entry.Title, route);
                list.Add(reason == null || reason == route.Note ? entry : entry with { Detail = $"{entry.Detail} · {reason}" });
            }
        }
        if (currentPane is not { IsLocal: false })
        {
            list.Add(new PaletteEntry("local-shell", "本机 · 新建 Shell 进程", LocalShellHint(), "终端", "本机 shell local terminal"));
            list.Add(new PaletteEntry("local-environment", "本机 · 选择交互环境…", EnvironmentHint(), "终端", "本机 命名环境 PowerShell cmd WSL Git Bash Visual Studio local environment terminal"));
        }
        foreach (var host in paletteHosts.OrderBy(item => item.Name, StringComparer.OrdinalIgnoreCase))
            list.AddRange(CommandPaletteModel.HostEntries(host));
        foreach (var group in tabs)
        {
            foreach (var pane in group.Layout.Panes.Where(pane => pane.IsLocal && client == pane.Source))
            {
                string tabTitle = group.Item.Header as string ?? pane.Label;
                list.Add(new PaletteEntry("pane:" + pane.ViewId, $"切换窗格：{pane.Label}",
                    $"标签「{tabTitle}」 · {(ReferenceEquals(pane, currentPane) ? "当前活动窗格" : "切换到此窗格")}",
                    "终端窗格", $"{pane.Label} {tabTitle} {pane.Address} 终端 窗格 标签 切换 terminal pane tab"));
            }
        }
        foreach (var snippet in paletteSnippets.OrderBy(item => item.Name, StringComparer.OrdinalIgnoreCase))
        {
            list.Add(new PaletteEntry("snippet:" + snippet.Name, $"插入片段：{snippet.Name}",
                $"{snippet.SingleLine}（插入当前窗格，不回车）",
                "命令片段", $"{snippet.Name} {snippet.Description} {snippet.Command} 片段 snippet 插入"));
            if (Supports("snippets.params") && Supports("exec.bound_routes"))
                list.Add(new PaletteEntry("multi-snippet:" + snippet.Name, $"预览多主机片段：{snippet.Name}",
                    "打开目标选择，确认前不执行", "命令片段", $"{snippet.Name} {snippet.Description} 多主机 预览 multi snippet"));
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
        if (!paletteOpen || !paletteVisible.Any(row => ReferenceEquals(row, entry))) return;
        if (!ReferenceEquals(paletteSource, client))
        {
            RefreshPaletteEntries();
            ShowPaletteMessage("daemon 实例已变化，请重新选择目标。");
            return;
        }
        string id = entry.Id;
        if (id == "local-environment") { ClosePalette(); _ = ChooseEnvironment(client); return; }
        if (id == "local-shell") { ClosePalette(); OpenLocalShell(alwaysNew: true); return; }
        if (id.StartsWith(CommandPaletteModel.ToolPrefix, StringComparison.Ordinal))
        {
            if (paletteCopy?.EntryId == id) return;
            var request = new PaletteCopyRequest(id, paletteQuery, paletteSource);
            paletteCopy = request;
            _ = CopyPaletteTool(request);
            return;
        }
        paletteCopy = null;
        if (id.StartsWith("multi-snippet:", StringComparison.Ordinal))
        {
            var snippet = paletteSnippets.FirstOrDefault(item => item.Name == id["multi-snippet:".Length..]);
            if (snippet == null || client == null)
            {
                ShowPaletteMessage("片段或服务已变化，请重新选择。");
                return;
            }
            ClosePalette();
            _ = OpenPaletteMultiSnippet(client, snippet);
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
        if (CommandPaletteModel.HostTarget(id) is { } target)
        {
            string name = target.Name;
            var prior = paletteHosts.FirstOrDefault(item => item.Name == name);
            var host = inventory?.Hosts.FirstOrDefault(item => item.Name == name);
            if (prior == null || host == null || prior.ChangesConnection(host))
            {
                ShowPaletteMessage($"主机「{name}」或连接配置已变化，请刷新后重新选择。");
                return;
            }
            if (batchMode)
            {
                ShowPaletteMessage("请先退出主机多选，再打开单台主机。");
                return;
            }
            if (target.Action == "connect" && FindTerminalTab(host) == null && !CanOpenNewTerminal())
            {
                ShowPaletteMessage("执行已暂停，请恢复执行后打开 SSH 终端。");
                return;
            }
            ClosePalette();
            switch (target.Action)
            {
                case "connect": OpenTerminal(host, alwaysNew: false); break;
                case "host": LocatePaletteHost(host); break;
                case "host-ping": ShowHostPing(prior); break;
                case "host-files": OpenFilesForHost(prior); break;
                case "host-tunnels": OpenTunnelsForHost(prior); break;
            }
            return;
        }
        if (id.StartsWith("pane:", StringComparison.Ordinal))
        {
            if (!int.TryParse(id["pane:".Length..], out int viewId)) return;
            var pane = Panes.FirstOrDefault(item => item.IsLocal && item.ViewId == viewId && item.Source == client);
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
        if (RunPaletteCommand(id) is { } failure) SetStatusMessage(failure);
    }

    private bool IsCurrentPaletteCopy(PaletteCopyRequest request) =>
        ReferenceEquals(paletteCopy, request) && !closed && !closeDialog && !exiting && active &&
        paletteOpen && ReferenceEquals(client, request.Source) && PaletteInput.Text == request.Query &&
        (PaletteResults.SelectedItem as PaletteEntry)?.Id == request.EntryId;

    private async Task CopyPaletteTool(PaletteCopyRequest request)
    {
        string tool = request.EntryId[CommandPaletteModel.ToolPrefix.Length..];
        try
        {
            var published = await PublishClipboardText(tool, () => IsCurrentPaletteCopy(request));
            if (!IsCurrentPaletteCopy(request)) return;
            if (published is not { } sequence)
            {
                ShowPaletteMessage("剪贴板正忙或内容已变化，请重试复制 MCP 工具名。");
                return;
            }
            bool confirmed = await ConfirmPaletteClipboard(request, tool, sequence);
            if (!IsCurrentPaletteCopy(request)) return;
            if (!confirmed || GetClipboardSequenceNumber() != sequence)
            {
                ShowPaletteMessage("无法确认剪贴板中的 MCP 工具名，请重新选择复制。");
                return;
            }
            var route = CommandPaletteModel.RouteForTool(tool);
            string? reason = PaletteToolUnavailable(tool, route);
            if (reason != null)
            {
                ShowPaletteMessage($"已复制 {tool} · {reason}");
                return;
            }
            ClosePalette();
            string? result = RunPaletteCommand(route.Id, route.Capability);
            SetStatusMessage($"已复制 MCP 工具名：{tool} · {result ?? $"已定位至{route.Label}"}");
        }
        catch (Exception error)
        {
            if (IsCurrentPaletteCopy(request)) ShowPaletteMessage($"无法完成 MCP 工具名复制 · {error.Message}");
        }
        finally
        {
            if (ReferenceEquals(paletteCopy, request)) paletteCopy = null;
        }
    }

    private async Task<bool> ConfirmPaletteClipboard(PaletteCopyRequest request, string tool, uint sequence)
    {
        for (int attempt = 0; attempt < ClipboardAttempts; attempt++)
        {
            if (!IsCurrentPaletteCopy(request) || GetClipboardSequenceNumber() != sequence) return false;
            try
            {
                var content = Clipboard.GetContent();
                if (content.Contains(StandardDataFormats.Text))
                {
                    string copied = await content.GetTextAsync().AsTask().WaitAsync(ClipboardRetryDelay);
                    return string.Equals(copied, tool, StringComparison.Ordinal);
                }
            }
            catch (Exception error) when (error.HResult == ClipboardCannotOpen || error is TimeoutException) { }
            if (attempt + 1 < ClipboardAttempts) await Task.Delay(ClipboardRetryDelay);
        }
        return false;
    }

    private string? PaletteToolUnavailable(string name, PaletteToolRoute route)
    {
        if (route.Id == "nav-host-context" && client?.HasHostContext(route.Capability) != true)
            return HostContextCopy.L("当前本机服务不支持此功能。", "The local service does not support this feature.");
        bool paneReady = !route.NeedsFilePane || currentPane is { } pane && FileApi(pane) != null;
        Func<string, bool>? supports = client is { } source ? source.Supports : null;
        var reason = route.UnavailableReason(supports, inventory?.Hosts.Length ?? 0, paneReady);
        if (reason != null) return reason;
        if (name is "ssh_task_start" or "ssh_task_start_multi" && !Supports("exec.tasks.bound_routes"))
            return "当前 daemon 未声明 exec.tasks.bound_routes 能力。";
        if (route.Id.StartsWith("open-", StringComparison.Ordinal) && (client == null || inventory == null))
            return "正在核对本地 daemon 与主机目录，请稍后重新选择。";
        return null;
    }

    private void LocatePaletteHost(HostEntry host, bool transient = false)
    {
        if (!transient) SetHostSidebar(true);
        else if (!sidebarOpen || overlay.IsPeek)
            SetWorkspaceSidebar(LayoutRegion.Side, true, transient: true);
        // Reveal the exact alias alongside the current results without rewriting the
        // search field or the folding preference.
        locatedHost = host.Name;
        RebuildList();
        var row = HostList.Items.OfType<Item>().FirstOrDefault(item => item.Host.Name == host.Name);
        if (row == null) return;
        if (!batchMode) HostList.SelectedItem = row;
        HostList.ScrollIntoView(row);
        HostList.Focus(FocusState.Programmatic);
    }

    /// <summary>Navigation-only dispatch shared by static commands and tool-module jumps.</summary>
    private string? RunPaletteCommand(string id, string? capability = null)
    {
        if (id.StartsWith(CommandPaletteModel.SettingsPrefix, StringComparison.Ordinal))
        {
            OpenSettings(id[CommandPaletteModel.SettingsPrefix.Length..]);
            return null;
        }
        switch (id)
        {
            case "nav-terminal": Page(TerminalPage); break;
            case "nav-activity": ShowActivity(this, new RoutedEventArgs()); break;
            case "nav-overview": ShowOverview(); break;
            case "nav-monitor": OpenServiceMonitor(); break;
            case "nav-trend": OpenServiceMonitor("trend"); break;
            case "nav-health-snapshot": OpenServiceMonitor("snapshot"); break;
            case "nav-doctor": OpenServiceMonitor("diagnostics"); break;
            case "nav-environments": OpenLocalEnvironmentEditor(); break;
            case "nav-policies": OpenApprovalPolicies(false); break;
            case "nav-policy-preview": OpenApprovalPolicies(true); break;
            case "nav-topology": OpenTopology(); break;
            case "nav-approvals": ShowApprovals(this, new RoutedEventArgs()); break;
            case "nav-approval-review": OpenApprovalKeyboardReview(); break;
            case "nav-management": OpenSettings("lifecycle"); break;
            case "nav-key-references": OpenSettings("keys"); break;
            case "nav-proxy-references": OpenSettings("proxies"); break;
            case "nav-audit": OpenActivityPage(AuditPaneIndex); break;
            case "nav-tunnels": ShowTunnels(this, new RoutedEventArgs()); break;
            case "nav-tunnel-batch": OpenTunnelBatchEditor(); break;
            case "nav-sessions": ShowSessions(SessionModeMain); break;
            case "nav-occupancy": ShowSessions(SessionModeOccupancy); break;
            case "nav-host-memory":
                capability = DaemonClient.HostMemoryCapability;
                goto case "nav-host-context";
            case "nav-host-context":
                if (client?.HasHostContext(capability) != true) return new HostContextError("unsupported", null).Text;
                if (HostList.SelectedItem is not Item hostContextItem) return HostContextCopy.L("请先在主机目录中选择一台本机服务的 SSH 主机。", "Select an SSH host in the local host directory first.");
                _ = OpenHostContext(hostContextItem.Host, capability == DaemonClient.HostMemoryCapability
                    ? HostContextTab.Memory : HostContextTab.Profile);
                break;
            case "nav-connections": ShowSessions(SessionModeConnections); break;
            case "nav-jobs": OpenPaletteJobs(0); break;
            case "nav-transfers": OpenPaletteJobs(1); break;
            case "nav-playbook-runs": OpenPaletteJobs(2); break;
            case "nav-independent-files": OpenIndependentFiles(); break;
            case "nav-files":
            case "nav-file-batch":
                if (currentPane is not { } pane || FileApi(pane) == null)
                    return "请先打开当前 daemon 下已连接的 SSH 文件窗格。";
                ModePreferences[LayoutRegion.Files] = RegionState.On;
                Page(TerminalPage);
                ApplyLayout();
                SaveLayout();
                SyncLayoutSwitches();
                if (id == "nav-file-batch") SetStatusMessage("选择远端文件后，在「共享…」菜单打开远程文件批处理。");
                break;
            case "nav-containers": ShowContainers(); break;
            case "nav-snippets": ShowSnippets(); break;
            case "nav-recording": OpenSettings("recordings"); break;
            case "nav-registered-palette": OpenRegisteredPalette(); break;
            case "nav-registered-files": OpenRegisteredFiles(); break;
            case "open-registered-webdav":
                if (MayOpenServiceTools)
                {
                    var management = ManagementWorkspace();
                    management.Activate();
                    management.PrepareWebDav();
                }
                break;
            case "nav-registered-management": OpenRegisteredManagement(); break;
            case "nav-registered-team": OpenRegisteredTeam(); break;
            case "nav-registered-sync": OpenRegisteredSync(); break;
            case "nav-registered-credentials": OpenRegisteredCredentials(); break;
            case "nav-registered-notifications": OpenRegisteredNotifications(); break;
            case "nav-registered-activity": OpenRegisteredActivity(); break;
            case "nav-registered-connections": OpenRegisteredConnections(); break;
            case "nav-registered-keys": OpenRegisteredKeys(); break;
            case "open-webdav-sync": OpenWebDavQuickSync(); break;
            case "nav-registered-settings": OpenRegisteredSettings(); break;
            case "nav-diagnostics": OpenSettings("diagnostics"); break;
            case "nav-help": OpenSettings("about"); break;
            case "nav-agent": OpenSettings("integrations"); break;
            case "open-execution-input":
                if (client is not { } inputClient || inventory is not { } inputInventory)
                    return "请等待本机服务与主机目录就绪。";
                if (ExecutionWindow.Open is { } editor)
                {
                    // Do not preselect the sidebar host over an existing command or input file.
                    editor.Activate();
                    return editor.OpenInputFromPalette(inputClient);
                }
                return OpenPaletteInput(inputClient, inputInventory.Hosts);
            case "open-execution-ping":
                return ShowHostPing(null);
            case "open-execution":
            case "open-execution-single":
            case "open-execution-batch":
            case "open-execution-local":
                return OpenPaletteExecution(id);
            case "open-playbooks":
                if (client is not { } source) return "本地 daemon 尚未就绪。";
                try { PlaybooksWindow.Show(source, inventory?.Hosts.Select(host => host.Name).ToArray() ?? []); }
                catch (Exception error) { return $"无法打开 Playbook 窗口 · {error.Message}"; }
                break;
            case "layout-standard": SelectMode(LayoutMode.Standard); break;
            case "layout-compact": SelectMode(LayoutMode.Compact); break;
            case "layout-focus": SelectMode(LayoutMode.Focus); break;
            default: return $"未知命令：{id}";
        }
        return null;
    }

    private void OpenPaletteJobs(int section)
    {
        JobsSectionPicker.SelectedIndex = section;
        OpenSharedJobs();
    }

    private string? OpenPaletteInput(DaemonClient source, HostEntry[] hosts)
    {
        var window = ExecutionWindow.Show(source, hosts);
        return window.OpenInputFromPalette(source);
    }

    private string? OpenPaletteExecution(string id)
    {
        if (client is not { } source || inventory is not { } snapshot)
            return "正在核对本地 daemon 与主机目录，请稍后重新选择。";
        var window = ExecutionWindow.Show(source, snapshot.Hosts);
        if (window.ApprovalPrefillRefusal(source, allowPreview: true) is { } refusal) return refusal;
        _ = window.NavigateFromPalette(id);
        return null;
    }

    private void ShowSessions(RadioButton section)
    {
        Page(ActivityPage);
        section.IsChecked = true;
        ReviewTabs.SelectedIndex = SessionPaneIndex;
        UpdateActivity();
        if (review is { } connection) RenderEvents(connection);
        OpenReview();
        if (client is { } source) _ = LoadSessions(source);
    }

    private async Task OpenPaletteMultiSnippet(DaemonClient source, Snippet snippet)
    {
        try
        {
            var message = await OpenMultiSnippetAsync(snippet);
            if (message != null && !closed && source == client) SetStatusMessage(message);
        }
        catch (Exception error)
        {
            if (!closed && source == client) SetStatusMessage($"无法打开多主机片段 · {SharedCoreModel.ErrorText(error)}");
        }
    }

    private void InsertPaletteSnippet(string name)
    {
        var snippet = paletteSnippets.FirstOrDefault(item => item.Name == name);
        if (snippet == null)
        {
            ShowPaletteMessage($"片段「{name}」已不存在，请刷新后重试。");
            return;
        }
        if (remotePage || currentPane is not { IsLocal: true, Session.Writable: true })
        {
            ShowPaletteMessage("先打开一个本机或 SSH 终端窗格，再插入片段。");
            return;
        }
        if (paletteInputPane != currentPane) { ShowPaletteMessage("输入目标已变化，请重新选择窗格。"); return; }
        ClosePalette();
        InsertSnippet(snippet, paletteInputPane);
    }

    /// <summary>Opens the pending approval sidebar, selects the exact card by request id
    /// (never just a host filter that matches several requests) and never decides it.</summary>
    private void LocateApproval(Guid id)
    {
        ClosePalette();
        RequestApprovalLocation(id);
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
