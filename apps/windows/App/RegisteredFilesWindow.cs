using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;
using Windows.System;

namespace Agent2SSHNative;

internal sealed partial class RegisteredFilesWindow : Window
{
    private static readonly ConditionalWeakTable<MainWindow, RegisteredFilesQueue> Queues = new();
    internal static bool HasBusyQueue(MainWindow owner) => Queues.TryGetValue(owner, out var queue) && queue.Busy;
    internal static bool HasUnknownQueue(MainWindow owner) => Queues.TryGetValue(owner, out var queue) && queue.HasUnknown;
    internal static void StopQueue(MainWindow owner)
    {
        if (Queues.TryGetValue(owner, out var queue)) queue.Stop();
    }

    private readonly MainWindow owner;
    private readonly RegisteredFilesQueue queue;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Grid root = Id(new Grid { Padding = new Thickness(10), RowSpacing = 6 }, "Root");
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", PlaceholderText = "选择登记服务", MinWidth = 165 }, "Service");
    private readonly ComboBox hosts = Id(new ComboBox { Header = "SSH 主机", PlaceholderText = "选择 SSH 主机", MinWidth = 200 }, "Host");
    private readonly Button refresh = Button("刷新登记", "Refresh");
    private readonly Button connect = Button("连接文件", "Connect");
    private readonly Button close = Button("关闭", "Close");
    private readonly TextBlock status = Status("Status");
    private readonly TextBlock destination = Status("Target");
    private readonly FilePane local = new(false);
    private readonly FilePane remote = new(true);
    private readonly Button upload = Button("上传…", "Upload");
    private readonly Button download = Button("下载…", "Download");
    private readonly Button batch = Button("预填批处理…", "Batch");
    private readonly Button sshHome = Button("SSH 主目录", "RemoteHome");
    private readonly Button clearTransferTarget = Button("解除传输定位", "ClearTransferTarget");
    private readonly CheckBox parallel = Id(new CheckBox { Content = "最多三个文件并行" }, "Parallel");
    private DaemonClient? source;
    private RegisteredFilesInventory? inventory;
    private RegisteredFilesTarget? target;
    private RegisteredFilesLink? link;
    private ContentDialog? prompt;
    private RegisteredFilesPrefill? pendingOpen;
    private RegisteredFilesPrefill? transferTarget;
    private bool loaded, loading, bindingControls, closed;

    internal bool Busy => loading || prompt != null || queue.Busy;
    internal bool HasUnknown => queue.HasUnknown;

    internal RegisteredFilesWindow(MainWindow owner)
    {
        this.owner = owner;
        queue = Queues.GetValue(owner, main => new(() => main.RegisteredBroker));
        Title = "登记服务文件 · Agent2SSH";
        var workArea = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(workArea.Width, 1140), Math.Min(workArea.Height, 820)));
        Content = UiTheme.ToolViewport(root, width => width < 580 ? 780 : width < 730 ? 625 : 520);
        UiTheme.CompactInfo(destination);
        UiTheme.CompactInfo(status, 2);
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [connect], quiet: [refresh, close, clearTransferTarget], danger: [cancel, remove]);
        UiTheme.ToolStatus(status);
        var toolbar = UiTheme.SourceBar(services, hosts, refresh, connect);
        var header = new StackPanel { Spacing = 4 };
        header.Children.Add(toolbar);
        header.Children.Add(destination);
        Add(header);
        var panes = new Grid { ColumnSpacing = 12 };
        panes.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        panes.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        panes.Children.Add(local.Root);
        Grid.SetColumn(remote.Root, 1);
        panes.Children.Add(remote.Root);
        Add(panes, new GridLength(2, GridUnitType.Star));
        Add(Bar(upload, download, batch, parallel, sshHome, clearTransferTarget));
        Add(BuildQueue(), new GridLength(1.25, GridUnitType.Star));
        var footer = new Grid { ColumnSpacing = 8 };
        footer.ColumnDefinitions.Add(new());
        footer.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        footer.Children.Add(status);
        Grid.SetColumn(close, 1);
        footer.Children.Add(close);
        Add(footer);

        services.SelectionChanged += async (_, _) =>
        {
            if (bindingControls || loading || services.SelectedItem is not string alias) return;
            await Perform(ct => Bind(alias, null, ct));
        };
        hosts.SelectionChanged += (_, _) =>
        {
            if (bindingControls || loading) return;
            pendingOpen = null;
            ClearLink();
            SetStatus(hosts.SelectedItem is HostChoice ? "连接后可浏览所选 SSH 主机。" : "请选择 SSH 主机。");
            Paint();
        };
        refresh.Click += async (_, _) => await Perform(ListServices);
        connect.Click += async (_, _) =>
        {
            var prefill = pendingOpen;
            if (await Perform(ct => Connect(prefill?.Directory ?? ".", ct)) != null) return;
            pendingOpen = null;
            if (prefill is { TransferNavigation: true } destination)
            {
                transferTarget = destination with { Directory = destination.Directory == "." ? remote.Listing?.Path : destination.Directory };
                if (destination.Paths is [var path])
                {
                    var name = path[(path.LastIndexOf('/') + 1)..];
                    bool found = remote.SelectName(name);
                    SetStatus(destination.Upload ? $"上传目标为 {path}。请选择一个同名的本机文件。"
                        : found ? $"已选中下载来源 {path}。请核对复制预览。" : $"此目录中没有 {path}。请核对文件名或解除定位。");
                }
                else SetStatus($"已定位 SSH 目录 {remote.Listing?.Path}。请选择传输项目并核对复制预览。");
                Paint();
            }
            else if (prefill?.Paths is { Length: > 0 } paths) await OpenBatch(paths);
        };
        close.Click += (_, _) => Close();
        upload.Click += async (_, _) => await PrepareCopy(true);
        download.Click += async (_, _) => await PrepareCopy(false);
        batch.Click += async (_, _) => await OpenBatch(SelectedBatchPaths());
        sshHome.Click += async (_, _) => await Perform(ct => ReadPane(remote, ".", ct));
        clearTransferTarget.Click += (_, _) =>
        {
            transferTarget = null;
            SetStatus("已解除传输定位。请重新选择文件和目标目录。");
            Paint();
        };
        WirePane(local);
        WirePane(remote);
        root.Loaded += async (_, _) =>
        {
            if (loaded) return;
            loaded = true;
            if (!loading && services.ItemsSource == null) await Perform(ListServices);
            if (local.Listing == null) await LoadInitialLocal();
        };
        AppWindow.Closing += (_, args) =>
        {
            if (prompt != null && !closed) args.Cancel = true;
        };
        Closed += (_, _) =>
        {
            closed = true;
            queue.Changed -= QueueChanged;
            lifetime.Cancel();
            ClearLink();
            lifetime.Dispose();
        };
        Activated += (_, _) => Paint();
        queue.Changed += QueueChanged;
        SetStatus("请选择登记服务。");
        QueueChanged();
    }

    private void Add(FrameworkElement element, GridLength? height = null)
    {
        Grid.SetRow(element, root.RowDefinitions.Count);
        root.RowDefinitions.Add(new() { Height = height ?? GridLength.Auto });
        root.Children.Add(element);
    }

    internal void ForceClose()
    {
        queue.Stop();
        if (closed) return;
        var dialog = prompt;
        prompt = null;
        dialog?.Hide();
        Close();
    }

    internal async Task<string?> OpenAsync(RegisteredConnectionBinding binding, string tool, string arguments,
        ExpectedExecRoute? expectedRoute = null, Func<bool>? currentSelection = null)
    {
        if (closed || loading || prompt != null) return "登记文件窗口正在处理其他操作。";
        RegisteredFilesPrefill prefill;
        try { prefill = RegisteredFilesPrefill.Parse(tool, arguments); }
        catch (Exception error) { return RegisteredFilesError.Describe(error); }
        var failure = await Perform(async ct =>
        {
            await Bind(binding.Alias, binding, ct);
            if (inventory?.Issue is { } issue) throw new IOException(issue);
            if (currentSelection?.Invoke() == false) throw new DaemonInstanceChangedException();
            if (prefill.Host == null) return;
            if (expectedRoute != null && (inventory?.Snapshot.Find(prefill.Host)?.Route is not { } actual ||
                !RegisteredConnectionOperation.SameRoute(expectedRoute, actual)))
                throw new IOException("文件目标路由已变化，请重新选择。");
            SelectHost(prefill.Host);
            pendingOpen = prefill;
            remote.Path.Text = prefill.Directory ?? ".";
            SetStatus("已定位所选登记服务和 SSH 主机。点击「连接文件」可浏览远端目录。");
        });
        if (failure != null) return failure;
        Activate();
        if (local.Listing == null) await LoadInitialLocal();
        return null;
    }

    private async Task<string?> Perform(Func<CancellationToken, Task> operation, int timeoutSeconds = 60)
    {
        if (closed || loading) return "登记文件窗口正在处理其他操作。";
        loading = true;
        Paint();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        deadline.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));
        try { await operation(deadline.Token); return null; }
        catch (Exception error)
        {
            var message = RegisteredFilesError.Describe(error);
            if (!closed) SetStatus(message);
            return message;
        }
        finally { loading = false; Paint(); }
    }

    private async Task ListServices(CancellationToken ct)
    {
        pendingOpen = null;
        ClearLink();
        inventory = null;
        source = owner.RegisteredSettingsSource ?? throw new IOException("请先连接本机 daemon。");
        var current = source;
        var registry = await DaemonClient.ReadMonitorRegistry(ct);
        CheckOwner(current, ct);
        SetServices(registry, null);
        hosts.ItemsSource = null;
        SetStatus(registry.Entries.Length == 0 ? "本机没有登记服务。" : "请选择登记服务。");
    }

    private async Task Bind(string alias, RegisteredConnectionBinding? frozen, CancellationToken ct)
    {
        pendingOpen = null;
        ClearLink();
        inventory = null;
        hosts.ItemsSource = null;
        var current = owner.RegisteredSettingsSource ?? throw new IOException("请先连接本机 daemon。");
        source = current;
        SetStatus("正在读取所选登记服务…");
        var result = await current.BindRegisteredFiles(alias, ct, frozen);
        CheckOwner(current, ct);
        inventory = result;
        SetServices(result.Binding.Registry, alias);
        hosts.ItemsSource = result.Snapshot.Rows.Where(row => row.Route != null)
            .OrderBy(row => row.Host.Name, StringComparer.CurrentCultureIgnoreCase).Select(row => new HostChoice(row.Host)).ToArray();
        SetStatus(result.Issue ?? (hosts.Items.Count == 0 ? "该登记服务没有可用的 SSH 主机路由。" : "请选择 SSH 主机。"));
    }

    private void SetServices(MonitorRegistry registry, string? selected)
    {
        bindingControls = true;
        try
        {
            services.ItemsSource = registry.Entries.Select(entry => entry.Alias).OrderBy(alias => alias, StringComparer.Ordinal).ToArray();
            services.SelectedItem = selected;
        }
        finally { bindingControls = false; }
    }

    private void SelectHost(string name)
    {
        var choice = hosts.Items.OfType<HostChoice>().SingleOrDefault(item => item.Host.Name == name)
            ?? throw new IOException("所选 SSH 主机不在当前登记服务内，或路由已变化。");
        hosts.SelectedItem = choice;
    }

    private async Task Connect(string path, CancellationToken ct)
    {
        if (source is not { } current || inventory == null || hosts.SelectedItem is not HostChoice choice)
            throw new IOException("请先选择登记服务和 SSH 主机。");
        CheckOwner(current, ct);
        ClearLink();
        var selected = inventory.Select(choice.Host.Name);
        await selected.Check(current, ct);
        CheckOwner(current, ct);
        var opened = new RegisteredFilesLink(current, selected);
        try
        {
            SetStatus("正在连接所选 SSH 文件主机…");
            await opened.Open(ct);
            var listing = await opened.List(path, ct);
            CheckOwner(current, ct);
            link = opened;
            target = selected;
            remote.Show(listing);
            SetStatus(selected.Inventory.CanStream ? "已连接文件主机。" : "目录可读。分块传输和续传需要更新登记服务。" );
        }
        catch { opened.Dispose(); throw; }
    }

    private async Task LoadInitialLocal()
    {
        if (closed || local.Listing != null) return;
        // Initial local I/O should not replace the selected service, host or
        // refusal notice. Report explicit folder navigation as before.
        await Perform(ct => ReadPane(local, WindowsTerminalFiles.Home(), ct, initial: true));
    }

    private void WirePane(FilePane pane)
    {
        pane.Go.Click += async (_, _) => await Perform(ct => ReadPane(pane, pane.Path.Text, ct));
        pane.Parent.Click += async (_, _) =>
        {
            if (pane.Listing != null)
                await Perform(ct => ReadPane(pane, WindowsTerminalFiles.Parent(pane.Remote, pane.Listing.Path), ct));
        };
        pane.Path.KeyDown += async (_, args) =>
        {
            if (args.Key != VirtualKey.Enter) return;
            args.Handled = true;
            await Perform(ct => ReadPane(pane, pane.Path.Text, ct));
        };
        pane.Entries.SelectionChanged += (_, _) => Paint();
        pane.Entries.KeyDown += async (_, args) =>
        {
            if (args.Key != VirtualKey.F5 || pane.Listing == null) return;
            args.Handled = true;
            await Perform(ct => ReadPane(pane, pane.Listing.Path, ct));
        };
        pane.Entries.DoubleTapped += async (_, _) =>
        {
            if (pane.Listing != null && pane.Selected is [{ Directory: true } entry])
                await Perform(ct => ReadPane(pane, WindowsTerminalFiles.Join(pane.Remote, pane.Listing.Path, entry.Name), ct));
        };
    }

    private async Task ReadPane(FilePane pane, string path, CancellationToken ct, bool initial = false)
    {
        if (pane.Remote && !RegisteredFilesPath.IsNavigation(path))
            throw new IOException("请输入绝对远端目录或主目录（.）。");
        var attached = link;
        var listing = pane.Remote
            ? await (attached ?? throw new IOException("请先连接 SSH 文件主机。")).List(path, ct)
            : await Task.Run(() => WindowsTerminalFiles.List(ManagedFilePlanner.CheckedLocalDirectory(path)), ct);
        ct.ThrowIfCancellationRequested();
        if (pane.Remote && (attached != link || source != owner.RegisteredSettingsSource)) throw new DaemonInstanceChangedException();
        pane.Show(listing);
        if (!initial) SetStatus($"已读取 {listing.Entries.Length} 项。");
    }

    private void CheckOwner(DaemonClient current, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if (closed || current != owner.RegisteredSettingsSource) throw new DaemonInstanceChangedException();
    }

    private void ClearLink()
    {
        link?.Dispose();
        link = null;
        target = null;
        transferTarget = null;
        remote.Show(null);
    }

    private void Paint()
    {
        if (closed) return;
        bool configurable = !loading && prompt == null && owner.RegisteredSettingsSource != null;
        bool connected = configurable && link != null && source == owner.RegisteredSettingsSource;
        bool canWrite = connected && !queue.Busy && !queue.HasUnknown && !queue.Stopping;
        services.IsEnabled = configurable;
        hosts.IsEnabled = configurable && inventory?.Issue == null && inventory != null;
        refresh.IsEnabled = configurable;
        connect.IsEnabled = configurable && source == owner.RegisteredSettingsSource &&
            inventory is { Issue: null } && hosts.SelectedItem is HostChoice;
        local.Enable(!loading && prompt == null);
        remote.Enable(connected);
        bool canStream = canWrite && target?.Inventory.CanStream == true && local.Listing != null && remote.Listing != null;
        upload.IsEnabled = canStream && local.Selected.Length > 0 && AllowsTransfer(true, remote.Listing!.Path, local.Selected);
        download.IsEnabled = canStream && remote.Selected.Length > 0 && AllowsTransfer(false, remote.Listing!.Path, remote.Selected);
        sshHome.IsEnabled = connected;
        clearTransferTarget.Visibility = transferTarget == null ? Visibility.Collapsed : Visibility.Visible;
        clearTransferTarget.IsEnabled = configurable;
        parallel.IsEnabled = configurable && !queue.Busy;
        batch.IsEnabled = canWrite && target?.Inventory.CanBatch == true && remote.Selected.Length is > 0 and <= 32;
        destination.Text = target?.Label ?? inventory?.Binding.Label ?? "";
        PaintQueueButtons();
    }

    private void SetStatus(string text) => status.Text = text;

    private bool AllowsTransfer(bool isUpload, string directory, TerminalFileEntry[] entries) =>
        transferTarget == null || transferTarget.AllowsTransfer(isUpload, directory, entries);

    private sealed record HostChoice(HostEntry Host)
    {
        public override string ToString() => $"{Host.Name} · {Host.Address}";
    }

    private sealed class FilePane
    {
        internal bool Remote { get; }
        internal Grid Root { get; } = new() { RowSpacing = 6 };
        internal TextBox Path { get; }
        internal Button Go { get; }
        internal Button Parent { get; }
        internal ListView Entries { get; }
        internal TerminalFileListing? Listing { get; private set; }
        internal TerminalFileEntry[] Selected => Entries.SelectedItems.OfType<EntryItem>().Select(item => item.Entry).ToArray();

        internal FilePane(bool remote)
        {
            Remote = remote;
            string side = remote ? "Remote" : "Local";
            Path = Id(new TextBox { Header = remote ? "SSH 端目录" : "本机目录" }, side + "Path");
            Go = Button("打开 / 刷新", side + "Go");
            Parent = Button("上级", side + "Parent");
            Entries = Id(new ListView { SelectionMode = ListViewSelectionMode.Extended }, side + "Entries");
            AutomationProperties.SetName(Entries, remote ? "SSH 端文件" : "本机文件");
            Root.RowDefinitions.Add(new() { Height = GridLength.Auto });
            Root.RowDefinitions.Add(new() { Height = GridLength.Auto });
            Root.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
            UiTheme.ToolLists(Entries);
            UiTheme.ToolActions(quiet: [Parent]);
            Path.FontSize = 13;
            Entries.ItemContainerStyle = (Style)Application.Current.Resources["FileListItemStyle"];
            Entries.ItemTemplate = (DataTemplate)Application.Current.Resources["RegisteredFileTemplate"];
            var actions = Bar(Go, Parent);
            Grid.SetRow(actions, 1);
            Grid.SetRow(Entries, 2);
            Root.Children.Add(Path);
            Root.Children.Add(actions);
            Root.Children.Add(Entries);
        }

        internal void Show(TerminalFileListing? listing)
        {
            Listing = listing;
            Path.Text = listing?.Path ?? "";
            Entries.ItemsSource = listing?.Entries.OrderByDescending(item => item.Directory)
                .ThenBy(item => item.Name, StringComparer.CurrentCultureIgnoreCase).Select(item => new EntryItem(item)).ToArray();
        }

        internal void Enable(bool enabled)
        {
            Path.IsEnabled = Go.IsEnabled = Entries.IsEnabled = enabled;
            Parent.IsEnabled = enabled && Listing != null;
        }

        internal bool SelectName(string name)
        {
            if (Entries.Items.OfType<EntryItem>().FirstOrDefault(item => item.Entry.Name == name) is not { } selected) return false;
            Entries.SelectedItem = selected;
            Entries.ScrollIntoView(selected);
            return selected.Entry.Regular;
        }

        private sealed record EntryItem(TerminalFileEntry Entry)
        {
            public string Name => Entry.Name;
            public string FileGlyph => Entry.FileGlyph;
            public string Detail => Entry.Detail;
            public string Modified => Entry.ModifiedDisplay;
            public override string ToString() => $"{Entry.Name}    {Entry.Detail}    {Entry.ModifiedDisplay}";
        }
    }

    private static ActionRow Bar(params UIElement[] controls) => ActionRow.Create(controls);

    private static T Id<T>(T control, string id) where T : DependencyObject
    {
        AutomationProperties.SetAutomationId(control, "RegisteredFiles" + id);
        return control;
    }

    private static Button Button(string label, string id) => Id(new Button { Content = label }, id);

    private static TextBlock Status(string id)
    {
        var block = Id(new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }, id);
        AutomationProperties.SetLiveSetting(block, AutomationLiveSetting.Polite);
        return block;
    }
}
