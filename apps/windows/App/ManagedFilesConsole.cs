using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

/// <summary>Planner binding for the window's current daemon instance. Planning is read-only and
/// refuses as soon as the daemon instance or host configuration revision moves.</summary>
internal sealed class WindowManagedFilePlannerApi(MainWindow window, DaemonClient client, Guid revision)
    : IManagedFilePlannerApi
{
    private void Require()
    {
        if (window.ClosedWindow || !ReferenceEquals(window.HostClient, client) || window.HostRevision() != revision)
            throw new DaemonInstanceChangedException();
    }

    public bool Supports(string capability) => client.Supports(capability);

    public async Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid expected, CancellationToken ct)
    {
        if (expected != revision) throw new DaemonInstanceChangedException();
        Require();
        await client.VerifySharedHostRoutes(routes, ct);
        Require();
    }

    public async Task<TerminalFileListing> ListRemoteDirectoryAsync(string host, string path, Guid expected,
        CancellationToken ct)
    {
        if (expected != revision) throw new DaemonInstanceChangedException();
        Require();
        var listing = await client.ListRemoteTerminalFiles(host, path, ct);
        Require();
        return listing;
    }

    public async Task<TerminalFileListing> ListRemoteDirectoryAsync(SharedHostRoute route, string path, Guid expected,
        CancellationToken ct)
    {
        if (expected != revision) throw new DaemonInstanceChangedException();
        Require();
        var listing = await client.ListRemoteTerminalFiles(route.Host.Name, path, ct,
            client.Supports(ManagedFilePlanner.PreviewCapability) || client.Supports(ManagedFilePlanner.SameHostCapability)
                ? route.Expectation : null);
        Require();
        return listing;
    }

    public async Task<string> FingerprintAsync(SharedHostRoute route, string path, Guid expected, CancellationToken ct)
    {
        if (expected != revision) throw new DaemonInstanceChangedException();
        Require();
        var digest = await client.ManagedRemoteFingerprint(route, path, ct);
        Require();
        return digest;
    }
}

/// <summary>The window's implementation of the batch host contract: every start/resume/pause is
/// one explicit request to the frozen daemon instance, and a lost reply surfaces as unknown
/// instead of a second submission.</summary>
internal sealed class WindowManagedBatchHost : IManagedFileBatchHost
{
    private readonly MainWindow window;
    private readonly DaemonClient client;
    private readonly Guid revision;
    private readonly Action? refresh;
    private readonly Microsoft.UI.Dispatching.DispatcherQueue dispatcher;

    internal WindowManagedBatchHost(MainWindow window, DaemonClient client, Guid revision, FileTransferBinding? origin,
        Action? refresh = null)
    {
        this.window = window;
        this.client = client;
        this.revision = revision;
        Origin = origin;
        this.refresh = refresh;
        dispatcher = window.DispatcherQueue;
    }

    internal FileTransferBinding? Origin { get; }
    internal ShellFilePeer? ShellOrigin { get; init; }

    public bool Available => !window.ClosedWindow && ReferenceEquals(window.HostClient, client);

    public bool IsRevisionCurrent(Guid expected) => expected == revision && Available;

    private void Require(Guid expected)
    {
        if (expected != revision || !Available) throw new DaemonInstanceChangedException();
    }

    public async Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid expected, CancellationToken ct)
    {
        Require(expected);
        if (ShellOrigin != null) await client.VerifyTerminalWorkspace(ct);
        await client.VerifySharedHostRoutes(routes, ct);
        Require(expected);
    }

    public async Task<ManagedTransfer> StartTransferAsync(ManagedTransferRequest request, Guid expected, CancellationToken ct)
    {
        Require(expected);
        var transfer = await client.StartManagedTransfer(request, ct);
        Require(expected);
        return transfer;
    }

    public async Task<ManagedTransfer> ResumeTransferAsync(Guid id, Guid expected, CancellationToken ct)
    {
        Require(expected);
        var transfer = await client.ResumeTransfer(id, ct);
        Require(expected);
        return transfer;
    }

    public async Task<ManagedTransfer> PauseTransferAsync(Guid id, Guid expected, CancellationToken ct)
    {
        Require(expected);
        return await client.PauseTransfer(id, ct);
    }

    public async Task<ManagedTransfer> GetTransferAsync(Guid id, Guid expected, CancellationToken ct)
    {
        Require(expected);
        return await client.TransferStatus(id, ct);
    }

    public async Task CreateDirectoryAsync(ManagedFileEndpoint endpoint, string path, Guid expected, CancellationToken ct)
    {
        Require(expected);
        if (endpoint.IsRemote)
        {
            var route = endpoint.Route ?? throw new IOException("缺少目标主机路由。");
            var binding = client.Supports(ManagedFilePlanner.PreviewCapability) ||
                client.Supports(ManagedFilePlanner.SameHostCapability) ? route.Expectation : null;
            string parent = WindowsTerminalFiles.Parent(true, path);
            if (await client.ResolveRemotePath(route.Host.Name, parent, ct, binding) != parent)
                throw new IOException($"目标目录位置已变化：{parent}");
            Require(expected);
            await client.MkdirExclusive(route.Host.Name, path, ct, binding);
        }
        else
        {
            await Task.Run(() =>
            {
                ManagedFilePlanner.CheckedLocalDirectory(WindowsTerminalFiles.Parent(false, path));
                WindowsTerminalFiles.Change(new TerminalFileRequest("mkdir", path));
            }, ct);
        }
        Require(expected);
    }

    public void RefreshBatchDestination(ManagedFileBatchPlan plan)
    {
        void Refresh()
        {
            if (window.ClosedWindow) return;
            window.RefreshBatchDestination(plan);
            refresh?.Invoke();
        }
        if (dispatcher.HasThreadAccess) Refresh();
        else dispatcher.TryEnqueue(Refresh);
    }

    public void OnBatchChanged()
    {
        if (dispatcher.HasThreadAccess) window.PublishManagedBatchUi();
        else dispatcher.TryEnqueue(() => { if (!window.ClosedWindow) window.PublishManagedBatchUi(); });
    }
}

public sealed partial class MainWindow
{
    private readonly ManagedFileBatches managedBatches = new();
    private Guid managedHostRevision = Guid.NewGuid();
    private DaemonClient? managedRevisionClient;
    private long managedExitVersion;
    private ManagedBatchExitSnapshot managedExitSnapshot = new(0, []);
    private bool managedPlanBusy;
    private readonly List<ManagedBatchCardView> managedBatchCards = [];

    internal bool ClosedWindow => closed;
    internal DaemonClient? HostClient => client;

    /// <summary>The current configuration revision used to tie a previewed plan to the hosts,
    /// jumps and proxies it was built against. A new daemon client (rediscovery) rotates it.</summary>
    internal Guid HostRevision()
    {
        if (!ReferenceEquals(managedRevisionClient, client))
        {
            managedRevisionClient = client;
            managedHostRevision = Guid.NewGuid();
        }
        return managedHostRevision;
    }

    private static string DaemonInstanceLabel(DaemonClient source) =>
        $"{source.Endpoint.AbsoluteUri.TrimEnd('/')}#pid={source.Pid}";

    /// <summary>Read-only, thread-safe view of outstanding managed queue items for the window
    /// exit protection (Agent C). Returns an immutable snapshot published atomically after every
    /// state change; readers on any thread get one coherent version, never a half-applied one.
    /// Rules: TaskId is the frozen transfer_id for files (stable across pause/resume/reconcile,
    /// never re-minted) and "&lt;batchId&gt;:dir:&lt;index&gt;" for pending exclusive directory steps;
    /// DaemonInstance is the frozen endpoint#pid; states are mutually exclusive and terminal /
    /// completed items (succeeded, cancelled, locally rejected failures) are excluded; duplicate
    /// TaskIds are dropped keeping the first occurrence.</summary>
    internal ManagedBatchExitSnapshot GetManagedBatchExitState() => Volatile.Read(ref managedExitSnapshot);

    private void PublishManagedBatchExitState()
    {
        var items = managedBatches.ExitItems();
        long version = ++managedExitVersion;
        Volatile.Write(ref managedExitSnapshot, new ManagedBatchExitSnapshot(version, items));
    }

    /// <summary>Called by the batch host after every observed state change. Re-publishes the
    /// exit snapshot, updates the owning file panel strip and the transfer detail list.</summary>
    internal void PublishManagedBatchUi()
    {
        if (closed) return;
        PublishManagedBatchExitState();
        if (currentPane is { } tab && FilesVisible(tab)) UpdateFileActions(tab);
        PaintManagedBatches();
        PaintWorkspaceTransfers();
    }

    private ManagedFileBatchRun? BatchById(Guid id) =>
        managedBatches.Runs.FirstOrDefault(run => run.Plan.Id == id);

    // ── Starting parallel transfer / cross-host copy ─────────────────────────────

    /// <summary>Previews and starts a managed batch for the selection captured when the button
    /// was pressed. Direction, endpoints, both directories and the entries are frozen here and
    /// never re-derived from the focused pane, selection or path boxes after an await.</summary>
    private async Task StartParallelTransfer(TerminalPane tab, bool upload, TerminalFileEntry[] entries,
        FileDragSnapshot? drag)
    {
        if (closed || managedPlanBusy || tab.Files.Working || FileApi(tab) == null ||
            client is not { } source || !ReferenceEquals(tab.Source, source)) return;
        if (!source.Supports("sftp.managed_transfers"))
        {
            ReportFileStatus(tab, "当前 daemon 未声明 sftp.managed_transfers，无法使用并行传输");
            return;
        }
        if (entries.Length == 0 || entries.Any(entry => !entry.Transferable))
        {
            ReportFileStatus(tab, "请选择普通文件或目录。符号链接与特殊文件不参与传输。");
            return;
        }
        if (!SharedFileHostCurrent(tab)) return;
        managedPlanBusy = true;
        try
        {
            string sourceDirectory = upload ? tab.Files.Local.Path : tab.Files.Remote.Path;
            string destinationDirectory = upload ? tab.Files.Remote.Path : tab.Files.Local.Path;
            Guid revision = HostRevision();
            string daemonInstance = DaemonInstanceLabel(source);
            HostProxy[] proxies;
            try { proxies = await source.Proxies(CancellationToken.None); }
            catch (Exception error)
            {
                if (!closed) ReportFileStatus(tab, $"读取主机连接配置失败 · {SharedCoreModel.ErrorText(error)}");
                return;
            }
            if (closed || !ReferenceEquals(client, source)) return;
            RequireFileDrag(tab, drag);
            var route = SharedHostRoute.Create(tab.Session.Alias, inventory?.Hosts ?? [], proxies);
            if (route == null)
            {
                ReportFileStatus(tab, "主机或跳板/代理配置无法解析，请刷新后再试");
                return;
            }
            var remote = ManagedFileEndpoint.Remote(route);
            var local = ManagedFileEndpoint.Local;
            var sourceEndpoint = upload ? local : remote;
            var destination = upload ? remote : local;
            var batchSource = new ManagedFileBatchSource(sourceEndpoint, sourceDirectory, entries, revision,
                daemonInstance);
            ReportFileStatus(tab, $"正在准备{(upload ? "上传" : "下载")}计划…");
            ManagedFileBatchPlan plan;
            try
            {
                plan = await ManagedFilePlanner.BuildAsync(new WindowManagedFilePlannerApi(this, source, revision),
                    batchSource, destination, destinationDirectory, CancellationToken.None);
            }
            catch (Exception error)
            {
                if (!closed) ReportFileStatus(tab, $"无法准备传输计划 · {error.Message}");
                return;
            }
            if (closed || !ReferenceEquals(client, source)) return;
            RequireFileDrag(tab, drag);
            await PreviewManagedBatch(plan, source, tab, drag);
        }
        finally { managedPlanBusy = false; }
    }

    /// <summary>Opens the "copy to another host" chooser: pick a destination host, browse its
    /// directories read-only, then preview the exchange plan. The source host's route and the
    /// selected remote entries come from the frozen source passed in.</summary>
    private async Task StartCrossHostCopy(TerminalPane tab)
    {
        if (closed || managedPlanBusy || tab.Files.Working || client is not { } source ||
            !ReferenceEquals(tab.Source, source)) return;
        if (!source.Supports("sftp.managed_exchange"))
        {
            ReportFileStatus(tab, "当前 daemon 未声明 sftp.managed_exchange，无法复制到其他主机");
            return;
        }
        var files = tab.Files;
        var selected = SelectedFiles(FileRemoteList);
        if (!files.Remote.Settled || selected.Length == 0) return;
        if (selected.Any(entry => !entry.Transferable))
        {
            ReportFileStatus(tab, "请选择普通文件或目录。符号链接与特殊文件不参与传输。");
            return;
        }
        if (!SharedFileHostCurrent(tab)) return;
        managedPlanBusy = true;
        try
        {
            Guid revision = HostRevision();
            string daemonInstance = DaemonInstanceLabel(source);
            HostProxy[] proxies;
            try { proxies = await source.Proxies(CancellationToken.None); }
            catch (Exception error)
            {
                if (!closed) ReportFileStatus(tab, $"读取主机连接配置失败 · {SharedCoreModel.ErrorText(error)}");
                return;
            }
            if (closed || !ReferenceEquals(client, source)) return;
            var hosts = inventory?.Hosts ?? [];
            var sourceRoute = SharedHostRoute.Create(tab.Session.Alias, hosts, proxies);
            if (sourceRoute == null)
            {
                ReportFileStatus(tab, "主机或跳板/代理配置无法解析，请刷新后再试");
                return;
            }
            var batchSource = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(sourceRoute),
                files.Remote.Path, selected, revision, daemonInstance);
            var choice = await ShowCrossHostChooser(tab, batchSource, hosts, proxies, source, revision);
            if (closed || !ReferenceEquals(client, source)) return;
            if (choice == null)
            {
                // The user cancelled the chooser; when a preview had already been opened the
                // failure is reported again by PreviewManagedBatch, so do not overwrite it.
                return;
            }
            if (HostRevision() != revision)
            {
                ReportFileStatus(tab, "服务实例或配置已变化，请重新选择。");
                return;
            }
            HostProxy[] freshProxies;
            try { freshProxies = await source.Proxies(CancellationToken.None); }
            catch (Exception error)
            {
                if (!closed) ReportFileStatus(tab, $"读取主机连接配置失败 · {SharedCoreModel.ErrorText(error)}");
                return;
            }
            if (closed || !ReferenceEquals(client, source)) return;
            var destinationRoute = SharedHostRoute.Create(choice.Host, inventory?.Hosts ?? [], freshProxies);
            if (destinationRoute == null)
            {
                ReportFileStatus(tab, "目标主机配置无法解析，请刷新后再试");
                return;
            }
            ReportFileStatus(tab, "正在准备跨主机复制计划…");
            ManagedFileBatchPlan plan;
            try
            {
                plan = await ManagedFilePlanner.BuildAsync(new WindowManagedFilePlannerApi(this, source, revision),
                    batchSource, ManagedFileEndpoint.Remote(destinationRoute), choice.Path, CancellationToken.None);
            }
            catch (Exception error)
            {
                if (!closed) ReportFileStatus(tab, $"无法准备复制计划 · {error.Message}");
                return;
            }
            if (closed || !ReferenceEquals(client, source)) return;
            await PreviewManagedBatch(plan, source, tab);
        }
        finally { managedPlanBusy = false; }
    }

    private sealed record CrossHostChoice(string Host, string Path);

    private async Task<CrossHostChoice?> ShowCrossHostChooser(TerminalPane tab, ManagedFileBatchSource source,
        HostEntry[] hosts, HostProxy[] proxies, DaemonClient sourceClient, Guid revision)
    {
        if (closed || closeDialog || editDialogOpen) return null;
        string sourceHostName = source.Endpoint.Route?.Host.Name ?? "";
        var targets = hosts.Where(host => host.Name != sourceHostName || sourceClient.Supports(ManagedFilePlanner.SameHostCapability))
            .OrderBy(host => host.Name, StringComparer.Ordinal).ToArray();
        if (targets.Length == 0)
        {
            ReportFileStatus(tab, "没有其他可用的目标主机");
            return null;
        }
        var hostBox = new ComboBox
        {
            Header = "目标主机", ItemsSource = targets.Select(host => host.Name).ToArray(), MinWidth = 240,
            SelectedIndex = Math.Max(0, Array.FindIndex(targets, host => host.Name != sourceHostName)),
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        AutomationProperties.SetAutomationId(hostBox, "CrossHostHost");
        AutomationProperties.SetName(hostBox, "目标主机");
        var routeInfo = new TextBlock { TextWrapping = TextWrapping.Wrap, FontSize = 12, Foreground = Hint() };
        AutomationProperties.SetAutomationId(routeInfo, "CrossHostRoute");
        var summary = new TextBlock
        {
            FontSize = 12, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true,
            Text = $"源：{source.Endpoint.Title} · {source.Directory}\n已选 {source.Entries.Length} 项：" +
                string.Join("、", source.Entries.Take(20).Select(entry => entry.Name)) +
                (source.Entries.Length > 20 ? "…" : "") + "\n先选目标主机并浏览目录，再点「预览」生成复制计划。"
        };
        AutomationProperties.SetAutomationId(summary, "CrossHostSource");
        var pathBox = new TextBox { Header = "目标目录", Text = ".", Width = 300 };
        AutomationProperties.SetAutomationId(pathBox, "CrossHostPath");
        var go = new Button { Content = "前往" };
        AutomationProperties.SetAutomationId(go, "CrossHostGo");
        var up = new Button { Content = "上一级" };
        AutomationProperties.SetAutomationId(up, "CrossHostUp");
        var status = new TextBlock { FontSize = 12, TextWrapping = TextWrapping.Wrap, Foreground = Hint() };
        AutomationProperties.SetAutomationId(status, "CrossHostStatus");
        var dirs = new StackPanel { Spacing = 2 };
        AutomationProperties.SetAutomationId(dirs, "CrossHostDirs");
        var scroll = new ScrollViewer
        {
            Content = dirs, MaxHeight = 190, MinHeight = 96,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto
        };
        var nav = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        nav.Children.Add(pathBox);
        nav.Children.Add(go);
        nav.Children.Add(up);
        var stack = new StackPanel { Spacing = 8 };
        stack.Children.Add(summary);
        stack.Children.Add(hostBox);
        stack.Children.Add(routeInfo);
        stack.Children.Add(nav);
        stack.Children.Add(status);
        stack.Children.Add(scroll);

        ContentDialog? dialog = null;
        HostEntry? chosenHost = null;
        string chosenPath = "";
        string? listingPath = null;
        bool busy = false;
        // A "go" click while the initial "." listing is still in flight must not be dropped;
        // remember the newest request and run it once the current read settles.
        string? pendingRequest = null;
        void UpdateInfo()
        {
            string? alias = hostBox.SelectedItem as string;
            var route = alias == null ? null : SharedHostRoute.Create(alias, hosts, proxies);
            routeInfo.Text = route == null
                ? "主机、跳板或代理配置无法解析，请刷新后再试。"
                : $"{route.Address} · 链路：{route.ChainSummary()}\n按当前配置预览；预览与每次派发前都会重新核对配置未变。";
            AutomationProperties.SetHelpText(routeInfo, routeInfo.Text);
        }
        void UpdatePrimary()
        {
            if (dialog != null)
                dialog.IsPrimaryButtonEnabled = !busy && chosenHost != null && listingPath != null &&
                    listingPath == chosenPath;
        }
        async Task LoadAsync(string requested)
        {
            if (closed) return;
            if (busy)
            {
                pendingRequest = requested;
                return;
            }
            if (hostBox.SelectedItem is not string alias) return;
            var route = SharedHostRoute.Create(alias, hosts, proxies);
            listingPath = null;
            chosenHost = null;
            dirs.Children.Clear();
            UpdatePrimary();
            if (route == null)
            {
                status.Text = "主机、跳板或代理配置无法解析，请刷新后再试。";
                return;
            }
            busy = true;
            status.Text = "正在读取目标目录…";
            AutomationProperties.SetHelpText(status, status.Text);
            UpdatePrimary();
            try
            {
                await sourceClient.VerifySharedHostRoutes([route], CancellationToken.None);
                if (closed || !ReferenceEquals(client, sourceClient) || HostRevision() != revision) return;
                var listing = await sourceClient.ListRemoteTerminalFiles(alias, requested, CancellationToken.None);
                if (closed || !ReferenceEquals(client, sourceClient) || HostRevision() != revision ||
                    hostBox.SelectedItem as string != alias) return;
                // The user may have typed another directory while this read was in flight;
                // drop the stale result instead of overwriting the path box.
                string typed = pathBox.Text.Trim();
                if (typed.Length > 0 && typed != requested) return;
                chosenHost = targets.First(host => host.Name == alias);
                chosenPath = listing.Path;
                listingPath = listing.Path;
                pathBox.Text = listing.Path;
                status.Text = $"{listing.Path} · {listing.Entries.Length} 项 · " +
                    $"{listing.Entries.Count(entry => entry.Directory)} 个目录";
                AutomationProperties.SetHelpText(status, status.Text);
                foreach (var entry in listing.Entries.Where(entry => entry.Directory)
                    .OrderBy(entry => entry.Name, StringComparer.OrdinalIgnoreCase).Take(500))
                {
                    var open = new Button
                    {
                        Content = entry.Name + "/", HorizontalAlignment = HorizontalAlignment.Left,
                        Padding = new Thickness(8, 2, 8, 2)
                    };
                    AutomationProperties.SetAutomationId(open, "CrossHostDir");
                    AutomationProperties.SetName(open, entry.Name);
                    string child = WindowsTerminalFiles.Join(true, listing.Path, entry.Name);
                    open.Click += async (_, _) => { pathBox.Text = child; await LoadAsync(child); };
                    dirs.Children.Add(open);
                }
            }
            catch (Exception error)
            {
                listingPath = null;
                chosenHost = null;
                status.Text = $"读取目录失败 · {SharedCoreModel.ErrorText(error)}";
                AutomationProperties.SetHelpText(status, status.Text);
            }
            finally
            {
                busy = false;
                UpdatePrimary();
                if (pendingRequest is { } next)
                {
                    pendingRequest = null;
                    await LoadAsync(next);
                }
            }
        }
        hostBox.SelectionChanged += async (_, _) =>
        {
            UpdateInfo();
            pathBox.Text = ".";
            chosenPath = ".";
            await LoadAsync(".");
        };
        go.Click += async (_, _) => await LoadAsync(pathBox.Text.Trim().Length == 0 ? "." : pathBox.Text.Trim());
        up.Click += async (_, _) =>
        {
            string current = listingPath ?? chosenPath;
            string parent = current.StartsWith('/') ? WindowsTerminalFiles.Parent(true, current) : ".";
            pathBox.Text = parent;
            await LoadAsync(parent);
        };
        dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot,
            Title = sourceClient.Supports(ManagedFilePlanner.SameHostCapability) ? "复制到 SSH 目录" : "复制到其他主机",
            PrimaryButtonText = "预览",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close,
            IsPrimaryButtonEnabled = false,
            Content = new ScrollViewer { Content = stack, MaxHeight = 470 }
        };
        dialog.PrimaryButtonClick += (_, args) =>
        {
            if (busy || chosenHost == null || listingPath == null || listingPath != chosenPath || closed ||
                !ReferenceEquals(client, sourceClient) || HostRevision() != revision ||
                hostBox.SelectedItem as string != chosenHost.Name)
            {
                args.Cancel = true;
                status.Text = "请先选择主机并读取目标目录，再预览。";
                return;
            }
        };
        UpdateInfo();
        closeDialog = true;
        try
        {
            _ = LoadAsync(".");
            var result = await dialog.ShowThemedAsync();
            if (result != ContentDialogResult.Primary || chosenHost == null || listingPath == null)
            {
                if (result != ContentDialogResult.Primary) ReportFileStatus(tab, "已取消跨主机复制");
                return null;
            }
            return new CrossHostChoice(chosenHost.Name, listingPath);
        }
        finally { closeDialog = false; }
    }

    // Build only the visible page. Selections are keyed by the original transfer id,
    // so changing pages cannot reset decisions or change which file they refer to.
    private static void AddFileReplacementChoices<T>(StackPanel fields, (T Id, string Name)[] conflicts,
        HashSet<T> approved, string prefix) where T : notnull
    {
        const int pageSize = 10;
        int page = 0, pages = (conflicts.Length + pageSize - 1) / pageSize;
        var label = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(label, $"{prefix}BatchReplacements");
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var list = new StackPanel();
        fields.Children.Add(label);
        fields.Children.Add(actions);
        fields.Children.Add(list);
        Button ActionButton(string title, string id)
        {
            var button = new Button { Content = title, Padding = new Thickness(8, 4, 8, 4) };
            AutomationProperties.SetAutomationId(button, id);
            actions.Children.Add(button);
            return button;
        }
        void UpdateCount()
        {
            label.Text = $"同名文件 {conflicts.Length} 个，勾选覆盖 {approved.Count} 个，跳过 {conflicts.Length - approved.Count} 个" +
                (pages > 1 ? $"（第 {page + 1}/{pages} 页）" : "");
        }
        var all = ActionButton("全部覆盖", $"{prefix}ReplaceAll");
        var none = ActionButton("全部跳过", $"{prefix}SkipAll");
        var previous = ActionButton("上一页", $"{prefix}ReplacePrevious");
        var next = ActionButton("下一页", $"{prefix}ReplaceNext");
        all.Click += (_, _) =>
        {
            approved.UnionWith(conflicts.Select(file => file.Id));
            RenderPage();
        };
        none.Click += (_, _) => { approved.Clear(); RenderPage(); };
        previous.Click += (_, _) => { page--; RenderPage(); };
        next.Click += (_, _) => { page++; RenderPage(); };
        if (pages == 1) previous.Visibility = next.Visibility = Visibility.Collapsed;
        void RenderPage()
        {
            previous.IsEnabled = page > 0;
            next.IsEnabled = page < pages - 1;
            list.Children.Clear();
            for (int i = page * pageSize; i < Math.Min(conflicts.Length, (page + 1) * pageSize); i++)
            {
                var file = conflicts[i];
                var box = new CheckBox
                {
                    Content = new TextBlock { Text = file.Name, TextWrapping = TextWrapping.Wrap },
                    IsChecked = approved.Contains(file.Id), HorizontalAlignment = HorizontalAlignment.Stretch
                };
                AutomationProperties.SetName(box, file.Name);
                AutomationProperties.SetAutomationId(box, $"{prefix}Replace_{i}");
                box.Checked += (_, _) => { approved.Add(file.Id); UpdateCount(); };
                box.Unchecked += (_, _) => { approved.Remove(file.Id); UpdateCount(); };
                list.Children.Add(box);
            }
            UpdateCount();
        }
        RenderPage();
    }

    private static void AddManagedConflictChoices(StackPanel fields, ManagedCopyConflict[] conflicts,
        Dictionary<int, ManagedConflictChoice> choices)
    {
        const int pageSize = 8;
        int page = 0;
        int pages = (conflicts.Length + pageSize - 1) / pageSize;
        var status = new TextBlock { TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetAutomationId(status, "ManagedConflictSummary");
        var previous = new Button { Content = "上一页" };
        var next = new Button { Content = "下一页" };
        AutomationProperties.SetAutomationId(previous, "ManagedConflictPrevious");
        AutomationProperties.SetAutomationId(next, "ManagedConflictNext");
        var navigation = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        navigation.Children.Add(previous);
        navigation.Children.Add(next);
        var list = new StackPanel { Spacing = 6 };
        fields.Children.Add(status);
        if (pages > 1) fields.Children.Add(navigation);
        fields.Children.Add(list);

        void RenderPage()
        {
            status.Text = $"{conflicts.Length} 个同名项目，默认跳过（第 {page + 1}/{pages} 页）。";
            if (conflicts.Any(conflict => !conflict.CanReplace))
                status.Text += "\n仅在服务可绑定普通文件的源版本、目标版本和内容摘要时提供覆盖。";
            AutomationProperties.SetHelpText(status, status.Text);
            previous.IsEnabled = page > 0;
            next.IsEnabled = page + 1 < pages;
            list.Children.Clear();
            for (int i = page * pageSize; i < Math.Min(conflicts.Length, (page + 1) * pageSize); i++)
            {
                int index = i;
                var conflict = conflicts[index];
                var box = new ComboBox
                {
                    Header = new TextBlock { Text = conflict.RelativePath, TextWrapping = TextWrapping.Wrap },
                    ItemsSource = conflict.CanReplace ? new[] { "跳过", "保留两份", "覆盖" } : new[] { "跳过", "保留两份" },
                    SelectedIndex = (int)choices.GetValueOrDefault(index),
                    MinWidth = 180
                };
                AutomationProperties.SetName(box, conflict.RelativePath);
                AutomationProperties.SetAutomationId(box, $"ManagedConflict_{index}");
                AutomationProperties.SetHelpText(box, $"保留两份的目标：{conflict.Alternate}");
                var alternate = new TextBlock
                {
                    Text = $"保留两份 → {conflict.Alternate}", TextWrapping = TextWrapping.Wrap, FontSize = 12,
                    Visibility = box.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed
                };
                box.SelectionChanged += (_, _) =>
                {
                    if (box.SelectedIndex < 0) return;
                    choices[index] = (ManagedConflictChoice)box.SelectedIndex;
                    alternate.Visibility = box.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
                };
                list.Children.Add(box);
                list.Children.Add(alternate);
            }
        }
        previous.Click += (_, _) => { page--; RenderPage(); };
        next.Click += (_, _) => { page++; RenderPage(); };
        RenderPage();
    }

    private async Task<string> ShowManagedCopyPreview(ManagedFileBatchPlan plan, DaemonClient source,
        Func<bool> isCurrent, FileTransferBinding? origin, Action? refresh = null, ShellFilePeer? shellOrigin = null)
    {
        if (!source.Supports("sftp.managed_transfers"))
            return "当前 daemon 未声明 sftp.managed_transfers，无法使用托管传输。";
        if (!isCurrent()) return "源、目标或服务已变化，请重新预览。";

        var preview = plan.Preview ?? throw new IOException("缺少传输预览。");
        string title = plan.IsExchange ? plan.Title : $"{plan.Title} · {(plan.Destination.IsRemote ? "上传" : "下载")}";
        string sourceDescription = plan.PickedGroups is { Length: > 1 } groups
            ? $"{groups.Length} 个目录"
            : plan.SourceDirectory;
        var summary = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, FontSize = 13,
            Text = $"{title}\n源：{plan.Source.Title} · {sourceDescription}\n" +
                $"目标：{plan.Destination.Title} · {plan.DestinationDirectory}\n" +
                $"{preview.Steps.Count(step => step.Entry.Regular)} 个文件，" +
                $"{preview.Steps.Count(step => step.Entry.Directory)} 个目录" +
                $"（沿用 {preview.Steps.Count(step => step.ReusedDirectory)} 个已有目录）"
        };
        AutomationProperties.SetAutomationId(summary, "ManagedBatchSummary");
        AutomationProperties.SetHelpText(summary, summary.Text);
        var concurrency = new ComboBox
        {
            Header = "并发数", ItemsSource = new[] { "1", "2", "3" },
            SelectedIndex = Math.Clamp(FileParallelism.SelectedIndex, 0, 2), MinWidth = 110
        };
        AutomationProperties.SetAutomationId(concurrency, "ManagedBatchConcurrency");
        AutomationProperties.SetName(concurrency, "并发数");
        var fields = new StackPanel { Spacing = 8 };
        fields.Children.Add(summary);
        if (plan.PickedGroups is { } picked)
        {
            var paths = new TextBlock
            {
                IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap,
                Text = string.Join("\n\n", picked.Select(group =>
                    group.Directory + "\n" + string.Join("\n", group.Entries.Select(entry => "    " + entry.Name))))
            };
            AutomationProperties.SetAutomationId(paths, "ManagedBatchPickedSources");
            fields.Children.Add(new ScrollViewer { MaxHeight = 150, Content = paths });
        }
        fields.Children.Add(concurrency);
        var choices = new Dictionary<int, ManagedConflictChoice>();
        if (preview.Conflicts.Length > 0) AddManagedConflictChoices(fields, preview.Conflicts, choices);

        void RequireCurrent()
        {
            if (closed || !ReferenceEquals(client, source) || HostRevision() != plan.Revision || !isCurrent())
                throw new IOException("源、目标或服务已变化，请重新预览。");
        }

        ManagedFileBatchPlan? selected = null;
        bool accepted = await EditDialog(plan.Title, "开始批次", fields, async () =>
        {
            RequireCurrent();
            selected = await ManagedFilePlanner.ConfirmAsync(new WindowManagedFilePlannerApi(this, source, plan.Revision),
                plan, choices, DaemonClient.DialogCancellation.Value);
            RequireCurrent();
        }, CancellationToken.None);
        if (!accepted || selected == null) return "已取消，未派发任何文件。";
        RequireCurrent();
        if (selected.ItemCount == 0) return "没有需要复制的项目。";
        var host = new WindowManagedBatchHost(this, source, plan.Revision, origin, refresh) { ShellOrigin = shellOrigin };
        int workers = Math.Clamp(concurrency.SelectedIndex + 1, 1, 3);
        var run = managedBatches.CreateAndStart(selected, workers, host);
        PublishManagedBatchUi();
        if (refresh != null) ShowWorkspaceTransfers();
        return $"已开始{plan.Title} · {run.Plan.Files.Length} 个文件 · {run.Plan.Directories.Length} 个目录 · 并发 {run.Concurrency}";
    }

    private async Task PreviewManagedBatch(ManagedFileBatchPlan plan, DaemonClient source, TerminalPane tab,
        FileDragSnapshot? drag = null)
    {
        bool Current()
        {
            RequireFileDrag(tab, drag);
            return !closed && !tab.Files.Closed && ReferenceEquals(client, source) && HostRevision() == plan.Revision;
        }
        try
        {
            string status = await ShowManagedCopyPreview(plan, source, Current, CurrentFileBinding(tab));
            if (!closed) ReportFileStatus(tab, status);
        }
        catch (Exception error)
        {
            if (!closed) ReportFileStatus(tab, $"{plan.Title}未开始 · {error.Message}");
        }
    }

    internal Task<string> PreviewIndependentTransferAsync(ManagedFileBatchSource source,
        ManagedFileEndpoint destination, string destinationDirectory, Func<bool> isCurrent, Action refresh) =>
        PreviewIndependentTransferAsync(source, destination, destinationDirectory, isCurrent, refresh, null);

    private async Task<string> PreviewIndependentTransferAsync(ManagedFileBatchSource source,
        ManagedFileEndpoint destination, string destinationDirectory, Func<bool> isCurrent, Action refresh,
        ShellFilePeer? shellOrigin)
    {
        if (managedPlanBusy || editDialogOpen || closeDialog || exiting || gateDialog != null)
            return "已有传输预览或确认窗口，请关闭后重试。";
        if (closed || client is not { } daemon || !isCurrent() || source.Revision != HostRevision() ||
            source.DaemonInstance != DaemonInstanceLabel(daemon))
            return "源、目标或服务已变化，请重新选择。";
        if (!daemon.Supports("sftp.managed_transfers")) return "当前服务不支持托管传输。";
        managedPlanBusy = true;
        try
        {
            var plan = await ManagedFilePlanner.BuildAsync(new WindowManagedFilePlannerApi(this, daemon, source.Revision),
                source, destination, destinationDirectory, CancellationToken.None);
            if (closed || !ReferenceEquals(client, daemon) || !isCurrent()) return "源、目标或服务已变化，请重新选择。";
            Activate();
            return await ShowManagedCopyPreview(plan, daemon, isCurrent, origin: null, refresh: refresh, shellOrigin: shellOrigin);
        }
        catch (Exception error)
        {
            return $"未开始复制 · {error.Message}";
        }
        finally { managedPlanBusy = false; }
    }

    // ── Destination refresh and queue actions ────────────────────────────────────

    /// <summary>After a batch stops scheduling, refreshes only panes whose browser still points
    /// at the frozen destination directory and has no uncommitted path draft. It never writes a
    /// path box, never changes selection, focus or navigation.</summary>
    internal void RefreshBatchDestination(ManagedFileBatchPlan plan)
    {
        if (closed) return;
        foreach (var tab in Panes.ToArray())
        {
            if (tab.Files.Closed) continue;
            var files = tab.Files;
            if (plan.Destination.IsRemote)
            {
                if (tab.Session.Alias != plan.Destination.Route!.Host.Name || FileApi(tab) == null) continue;
                var browser = files.Remote;
                if (browser.Settled && StringComparer.Ordinal.Equals(browser.Path, plan.DestinationDirectory) &&
                    browser.Draft == browser.Path && !files.Working)
                    _ = ReadFiles(tab, browser, browser.Path);
            }
            else
            {
                var browser = files.Local;
                if (browser.Settled &&
                    StringComparer.OrdinalIgnoreCase.Equals(browser.Path, plan.DestinationDirectory) &&
                    browser.Draft == browser.Path && !files.Working)
                    _ = ReadFiles(tab, browser, browser.Path);
            }
        }
    }

    internal void FileParallelModeChanged(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || !FilesVisible(tab)) return;
        UpdateFileActions(tab);
    }

    internal void OpenBatchDetailClick(object sender, RoutedEventArgs e)
    {
        if (closed) return;
        JobsSectionPicker.SelectedIndex = 1;
        OpenSharedJobs();
    }

    internal async void CopyRemoteToOtherHostClick(object sender, RoutedEventArgs e)
    {
        if (currentPane is { } tab) await StartCrossHostCopy(tab);
    }

    internal void FileRowMenuOpening(object sender, object e)
    {
        if (CopyToOtherHostItem == null) return;
        bool capable = client != null && client.Supports("sftp.managed_exchange");
        var selected = SelectedFiles(FileRemoteList);
        bool ready = currentPane is { } tab && !tab.Files.Working && tab.Files.Remote.Settled &&
            selected.Length > 0 && selected.All(entry => entry.Transferable) && capable;
        CopyToOtherHostItem.IsEnabled = ready;
        CopyToOtherHostItem.Text = capable ? "复制到其他主机…"
            : "复制到其他主机…（当前 daemon 未声明 sftp.managed_exchange）";
    }

    private void BatchPauseClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: Guid id } || BatchById(id) is not { } run) return;
        run.Pause();
        PublishManagedBatchUi();
    }

    private void BatchCancelRemainingClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: Guid id } || BatchById(id) is not { } run) return;
        run.CancelRemaining();
        PublishManagedBatchUi();
    }

    private void BatchContinueClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: Guid id } || BatchById(id) is not { } run ||
            run.Host is not { } host) return;
        run.Start(host);
        PublishManagedBatchUi();
    }

    private async void BatchReconcileClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: Guid id } || BatchById(id) is not { } run ||
            run.Host is not { } host || run.Reconciling) return;
        var planner = client == null ? null : new WindowManagedFilePlannerApi(this, client, run.Plan.Revision);
        await run.ReconcileAsync(host, planner);
        PublishManagedBatchUi();
    }

    private void BatchRemoveClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: Guid id } || BatchById(id) is not { } run) return;
        managedBatches.Remove(run);
        PublishManagedBatchUi();
    }

    private void BatchRowPauseClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: BatchRowRef reference } || BatchById(reference.RunId) is not { } run) return;
        run.PauseFile(reference.RowId);
        PublishManagedBatchUi();
    }

    private void BatchRowResumeClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: BatchRowRef reference } || BatchById(reference.RunId) is not { } run ||
            run.Host is not { } host) return;
        run.ResumeFile(reference.RowId, host);
        PublishManagedBatchUi();
    }

    private sealed record BatchRowRef(Guid RunId, Guid RowId);

    // ── File-panel batch strip ──────────────────────────────────────────────────

    /// <summary>The batch strip shows the latest run started from this pane and PTY.</summary>
    private static string ManagedRunState(ManagedFileBatchRun run) =>
        run.UnconfirmedDirectory != null ? run.Error + " " + run.DirectoryCheck
        : run.HasUnknown ? "结果未知，仅可按原记录查询"
        : run.Running ? (run.PauseRequested ? "正在请求暂停" : "运行中")
        : run.Host is { } host && (!host.Available || !host.IsRevisionCurrent(run.Plan.Revision))
            ? "原 daemon 实例已变化"
        : run.Error != null ? $"已停止 · {run.Error}"
        : run.CancelRequested ? "已取消未开始项"
        : run.CanContinue ? "等待继续"
        : run.Completed >= run.Plan.ItemCount ? "已完成" : "已结束";

    private void PaintFileBatchStrip(TerminalPane tab)
    {
        if (FileBatchStrip == null || FileBatchProgress == null || FileBatchDetail == null) return;
        bool visible = FilesVisible(tab);
        var run = visible
            ? managedBatches.Runs.FirstOrDefault(candidate =>
                candidate.Host is WindowManagedBatchHost host && (host.ShellOrigin is { } peer
                    ? ShellPeerCurrent(tab, peer)
                    : host.Origin is { } origin && WorkspaceTransferModel.Owns(origin, CurrentFileBinding(tab))))
            : null;
        if (run == null)
        {
            FileBatchStrip.Visibility = Visibility.Collapsed;
            return;
        }
        FileBatchStrip.Visibility = Visibility.Visible;
        string state = ManagedRunState(run);
        FileBatchProgress.Text = $"{run.Plan.Title} · 完成 {run.Completed}/{run.Plan.ItemCount} · " +
            $"并发 {run.ActiveCount}/{run.Concurrency} · {state}";
        AutomationProperties.SetHelpText(FileBatchProgress,
            $"kind=managed_batch_strip|batch_id={run.Plan.Id:D}|daemon={run.Plan.DaemonInstance}|" +
            $"running={run.Running}|pause_requested={run.PauseRequested}|cancel_requested={run.CancelRequested}|" +
            $"abandoned={run.Abandoned}|has_unknown={run.HasUnknown}|can_continue={run.CanContinue}|" +
            $"concurrency={run.Concurrency}|completed={run.Completed}/{run.Plan.ItemCount}|error={run.Error ?? "-"}");
        FileBatchDetail.Content = $"查看传输详情 ({run.Plan.Title})";
    }

    // ── Unified transfer detail (Activity → 任务 → 文件传输) ──────────────────────

    private sealed class ManagedBatchCardView
    {
        internal Guid RunId;
        internal Border Root = null!;
        internal TextBlock Title = null!;
        internal TextBlock Summary = null!;
        internal Button PauseAll = null!, CancelRemaining = null!, ContinueAll = null!, Reconcile = null!, Remove = null!;
        internal StackPanel RowHost = null!;
        internal readonly Dictionary<Guid, ManagedBatchRowView> RowViews = [];
    }

    private sealed class ManagedBatchRowView
    {
        internal Guid RowId;
        internal StackPanel Container = null!;
        internal TextBlock Label = null!;
        internal TextBlock Detail = null!;
        internal Button Pause = null!, Resume = null!;
    }

    /// <summary>Paints the workspace's managed batches above the daemon transfer list. Cards
    /// are created once per run and updated in place, so clicking a row button is never racing
    /// a full rebuild during progress polling.</summary>
    private void PaintManagedBatches()
    {
        if (ManagedBatchList == null || ManagedBatchScroll == null) return;
        foreach (var stale in managedBatchCards
            .Where(view => !managedBatches.Runs.Any(run => run.Plan.Id == view.RunId)).ToArray())
        {
            ManagedBatchList.Children.Remove(stale.Root);
            managedBatchCards.Remove(stale);
        }
        for (int index = 0; index < managedBatches.Runs.Count; index++)
        {
            var run = managedBatches.Runs[index];
            var view = managedBatchCards.FirstOrDefault(candidate => candidate.RunId == run.Plan.Id);
            if (view == null)
            {
                view = CreateManagedBatchCard(run.Plan.Id);
                managedBatchCards.Add(view);
            }
            UpdateManagedBatchCard(view, run);
            int current = ManagedBatchList.Children.IndexOf(view.Root);
            if (current != index)
            {
                if (current >= 0) ManagedBatchList.Children.Remove(view.Root);
                ManagedBatchList.Children.Insert(Math.Min(index, ManagedBatchList.Children.Count), view.Root);
            }
        }
        ManagedBatchScroll.Visibility = managedBatches.Runs.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private ManagedBatchCardView CreateManagedBatchCard(Guid runId)
    {
        var view = new ManagedBatchCardView { RunId = runId };
        var stack = new StackPanel { Spacing = 4 };
        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var title = new TextBlock
        {
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis, MaxWidth = 360
        };
        AutomationProperties.SetAutomationId(title, $"BatchTitle_{runId:D}");
        view.Title = title;
        view.PauseAll = BatchButton("暂停批次", $"BatchPause_{runId:D}", runId, BatchPauseClick);
        view.CancelRemaining = BatchButton("取消未开始项", $"BatchCancelRemaining_{runId:D}", runId, BatchCancelRemainingClick);
        view.ContinueAll = BatchButton("继续未完成", $"BatchContinue_{runId:D}", runId, BatchContinueClick);
        view.Reconcile = BatchButton("查询状态", $"BatchReconcile_{runId:D}", runId, BatchReconcileClick);
        view.Remove = BatchButton("移除记录", $"BatchRemove_{runId:D}", runId, BatchRemoveClick);
        header.Children.Add(title);
        header.Children.Add(view.PauseAll);
        header.Children.Add(view.CancelRemaining);
        header.Children.Add(view.ContinueAll);
        header.Children.Add(view.Reconcile);
        header.Children.Add(view.Remove);
        view.Summary = new TextBlock { FontSize = 11, TextWrapping = TextWrapping.Wrap, Foreground = Hint() };
        AutomationProperties.SetAutomationId(view.Summary, $"BatchSummary_{runId:D}");
        view.RowHost = new StackPanel { Spacing = 2 };
        AutomationProperties.SetAutomationId(view.RowHost, $"BatchRows_{runId:D}");
        stack.Children.Add(header);
        stack.Children.Add(view.Summary);
        stack.Children.Add(view.RowHost);
        view.Root = UiTheme.Card(stack, new Thickness(12, 10, 12, 10));
        AutomationProperties.SetAutomationId(view.Root, $"BatchCard_{runId:D}");
        AutomationProperties.SetName(view.Root, "托管批量传输");
        return view;
    }

    private static Button BatchButton(string text, string id, Guid runId, RoutedEventHandler click)
    {
        var button = new Button { Content = text, Tag = runId, Padding = new Thickness(8, 3, 8, 3), FontSize = 11 };
        AutomationProperties.SetAutomationId(button, id);
        AutomationProperties.SetName(button, text);
        button.Click += click;
        return button;
    }

    private static string RequestSource(ManagedTransferRequest request) => request.Operation switch
    {
        "upload" => request.LocalPath ?? "",
        "download" => request.Path,
        _ => $"{request.Host}:{request.Path}"
    };

    private static string RequestDestination(ManagedTransferRequest request) => request.Operation switch
    {
        "upload" => request.Path,
        "download" => request.LocalPath ?? "",
        _ => $"{request.DestinationHost}:{request.DestinationPath}"
    };

    private void UpdateManagedBatchCard(ManagedBatchCardView view, ManagedFileBatchRun run)
    {
        var plan = run.Plan;
        var host = run.Host as WindowManagedBatchHost;
        bool hostCurrent = host == null || (host.Available && host.IsRevisionCurrent(plan.Revision));
        string runState = run.Running ? (run.PauseRequested ? "正在请求暂停" : "运行中")
            : run.Reconciling ? "正在查询状态"
            : run.UnconfirmedDirectory != null ? run.Error + " " + run.DirectoryCheck
            : run.HasUnknown ? "结果未知，只查询原传输 ID，不自动重发"
            : !hostCurrent ? "原 daemon 实例已变化，未派发项已停止"
            : run.Error != null ? $"已停止 · {run.Error}"
            : run.CanContinue ? "等待继续"
            : run.Completed >= plan.ItemCount ? "已完成" : "已结束";
        string direction = run.Plan.IsExchange ? ""
            : run.Plan.Source.IsRemote ? "下载" : "上传";
        view.Title.Text = direction.Length == 0 ? run.Plan.Title : $"{run.Plan.Title} · {direction}";
        AutomationProperties.SetHelpText(view.Title, view.Title.Text);
        string sourceDirectory = plan.PickedGroups is { Length: > 1 } groups
            ? $"{groups.Length} 个目录" : plan.SourceDirectory;
        view.Summary.Text = $"{plan.Source.Title} · {sourceDirectory} → {plan.Destination.Title} · {plan.DestinationDirectory}\n" +
            $"完成 {run.Completed}/{plan.ItemCount}（{plan.Files.Length} 个文件，{plan.Directories.Length} 个目录）· " +
            $"并发 {run.ActiveCount}/{run.Concurrency} · {runState}";
        AutomationProperties.SetHelpText(view.Summary,
            $"kind=managed_batch|batch_id={plan.Id:D}|daemon={plan.DaemonInstance}|running={run.Running}|" +
            $"pause_requested={run.PauseRequested}|cancel_requested={run.CancelRequested}|abandoned={run.Abandoned}|" +
            $"has_unknown={run.HasUnknown}|reconciling={run.Reconciling}|can_continue={run.CanContinue}|" +
            $"concurrency={run.Concurrency}|active={run.ActiveCount}|completed={run.Completed}/{plan.ItemCount}|" +
            $"directories_created={run.CreatedDirectories}/{plan.Directories.Length}|error={run.Error ?? "-"}");
        view.PauseAll.Visibility = run.Running ? Visibility.Visible : Visibility.Collapsed;
        view.CancelRemaining.Visibility = run.Running ? Visibility.Visible : Visibility.Collapsed;
        view.PauseAll.IsEnabled = run.Running && !run.PauseRequested;
        view.CancelRemaining.IsEnabled = run.Running && !run.CancelRequested;
        view.ContinueAll.Visibility = run.CanContinue ? Visibility.Visible : Visibility.Collapsed;
        view.ContinueAll.IsEnabled = run.CanContinue && hostCurrent;
        view.Reconcile.Content = run.UnconfirmedDirectory != null ? "只读核对目录" : "核对结果";
        view.Reconcile.Visibility = run.HasUnknown ? Visibility.Visible : Visibility.Collapsed;
        view.Reconcile.IsEnabled = run.HasUnknown && !run.Running && !run.Reconciling && hostCurrent;
        view.Remove.Visibility = !run.Running ? Visibility.Visible : Visibility.Collapsed;
        view.Remove.IsEnabled = !run.Running && !run.Reconciling;

        foreach (var row in run.Rows)
        {
            if (!view.RowViews.TryGetValue(row.Id, out var rowView))
            {
                rowView = CreateManagedBatchRow(plan.Id, row.Id);
                view.RowViews[row.Id] = rowView;
                view.RowHost.Children.Add(rowView.Container);
            }
            UpdateManagedBatchRow(rowView, run, row, hostCurrent);
        }
    }

    private ManagedBatchRowView CreateManagedBatchRow(Guid runId, Guid rowId)
    {
        var label = new TextBlock
        {
            FontSize = 12, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis,
            MaxWidth = 430
        };
        AutomationProperties.SetAutomationId(label, $"BatchRow_{rowId:D}");
        var pause = BatchButton("暂停", $"BatchRowPause_{rowId:D}", runId, BatchRowPauseClick);
        pause.Tag = new BatchRowRef(runId, rowId);
        var resume = BatchButton("继续", $"BatchRowResume_{rowId:D}", runId, BatchRowResumeClick);
        resume.Tag = new BatchRowRef(runId, rowId);
        var line = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        line.Children.Add(label);
        line.Children.Add(pause);
        line.Children.Add(resume);
        var detail = new TextBlock
        {
            FontSize = 11, TextWrapping = TextWrapping.Wrap, Foreground = Hint(), Margin = new Thickness(10, 0, 0, 2)
        };
        AutomationProperties.SetAutomationId(detail, $"BatchRowDetail_{rowId:D}");
        var container = new StackPanel { Spacing = 1 };
        container.Children.Add(line);
        container.Children.Add(detail);
        return new ManagedBatchRowView
        {
            RowId = rowId, Container = container, Label = label, Detail = detail, Pause = pause, Resume = resume
        };
    }

    private void UpdateManagedBatchRow(ManagedBatchRowView view, ManagedFileBatchRun run, ManagedFileRow row,
        bool hostCurrent)
    {
        var request = row.Unit.Request;
        var transfer = row.Transfer;
        string label = run.Abandoned && row.State == ManagedFileState.Waiting ? "未派发，需重新预览"
            : run.PausingFiles.Contains(row.Id) ? "正在请求暂停"
            : row.StateLabel(run.PauseRequested, run.Running);
        view.Label.Text = $"{row.Unit.RelativePath} · {label}";
        AutomationProperties.SetHelpText(view.Label,
            $"kind=managed_file|transfer_id={row.Id:D}|batch_id={run.Plan.Id:D}|daemon={run.Plan.DaemonInstance}|" +
            $"state={row.State}|operation={request.Operation}|host={request.Host}|" +
            $"source={RequestSource(request)}|destination={RequestDestination(request)}|" +
            $"replace={(request.Replace ? "true" : "false")}|status={transfer?.Status ?? "-"}|" +
            $"phase={transfer?.Phase ?? "-"}|bytes={transfer?.Bytes.ToString() ?? "-"}|" +
            $"total={transfer?.Total?.ToString() ?? "-"}|resumed_from={transfer?.ResumedFrom.ToString() ?? "-"}|" +
            $"sha256={transfer?.Sha256 ?? "-"}|error={row.Error ?? "-"}");
        string detail;
        if (transfer is { } snapshot)
        {
            detail = snapshot.StatusTitle + (snapshot.PhaseTitle.Length > 0 ? $" · {snapshot.PhaseTitle}" : "") +
                $" · {SharedCoreModel.Bytes(snapshot.Bytes)} / " +
                $"{(snapshot.Total is { } total ? SharedCoreModel.Bytes(total) : "?")}" +
                $" · 续传偏移 {snapshot.ResumedFrom}" +
                (snapshot.BytesPerSecond > 0 && snapshot.Status == "running"
                    ? $" · {SharedCoreModel.Bytes(snapshot.BytesPerSecond)}/s" : "") +
                (string.IsNullOrEmpty(snapshot.Sha256) ? "" : $"\nSHA-256 {snapshot.Sha256}");
            if (!string.IsNullOrEmpty(row.Error)) detail += $"\n{row.Error}";
        }
        else detail = row.Error ?? "等待派发";
        detail += $"\n{WorkspaceTransferModel.Dispatch(row)} · 传输 ID {row.Id:D}";
        view.Detail.Text = detail;
        view.Detail.IsTextSelectionEnabled = true;
        AutomationProperties.SetHelpText(view.Detail, detail);
        view.Pause.Visibility = run.Running && !run.PauseRequested && !run.PausingFiles.Contains(row.Id) &&
            row.State is ManagedFileState.Submitting or ManagedFileState.Running
            ? Visibility.Visible : Visibility.Collapsed;
        view.Pause.IsEnabled = view.Pause.Visibility == Visibility.Visible && run.Running && hostCurrent;
        view.Resume.Visibility = row.State is ManagedFileState.Paused or ManagedFileState.Failed
            ? Visibility.Visible : Visibility.Collapsed;
        view.Resume.IsEnabled = view.Resume.Visibility == Visibility.Visible && hostCurrent && !run.Abandoned &&
            !run.HasUnknown && !run.Reconciling && !run.PauseRequested && !run.CancelRequested;
    }
}
