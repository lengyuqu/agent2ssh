using System;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private IndependentFilesWindow? independentFiles;
    private Func<ManagedFileBatchSource, ManagedFileEndpoint, string, Func<bool>, Action, Task<string>>? independentTransfer;

    internal Func<ManagedFileBatchSource, ManagedFileEndpoint, string, Func<bool>, Action, Task<string>>? IndependentTransfer
    {
        get => independentTransfer;
        set
        {
            independentTransfer = value;
            independentFiles?.UpdateCopyButtons();
        }
    }

    internal DaemonClient? IndependentFilesDaemon => closed || exiting ? null : client;
    internal bool HasIndependentFilesWork => independentFiles?.HasWork == true;
    internal bool HasIndependentFilesUnknown => independentFiles?.HasUnknown == true;
    internal static string IndependentFilesBatchInstance(DaemonClient source) => DaemonInstanceLabel(source);
    internal static TerminalFilePreview IndependentFilesLocalPreview(string path, CancellationToken ct) =>
        ReadLocalPreview(path, ct);

    internal void OpenIndependentFiles()
    {
        if (closed || exiting) return;
        (independentFiles ?? CreateIndependentFiles()).Activate();
    }

    private IndependentFilesWindow CreateIndependentFiles(DaemonClient? source = null, SharedHostRoute? host = null,
        SharedHostRoute[]? routes = null)
    {
        var window = new IndependentFilesWindow(this, source, host, routes);
        independentFiles = window;
        window.Closed += (_, _) =>
        {
            if (ReferenceEquals(independentFiles, window)) independentFiles = null;
        };
        return window;
    }

    internal void CloseIndependentFiles() => independentFiles?.ForceClose();
}

internal sealed partial class IndependentFilesWindow : Window
{
    private readonly MainWindow owner;
    private readonly CancellationTokenSource stopping = new();
    private readonly CancellationToken lifetime;
    private readonly Grid root = Id(new Grid { Padding = new Thickness(16), RowSpacing = 10 }, "IndependentFiles");
    private readonly Button copyRight = Button("复制到右栏 →", "IndependentFilesCopyLeftToRight");
    private readonly Button copyLeft = Button("← 复制到左栏", "IndependentFilesCopyRightToLeft");
    private readonly Button hosts = Button("刷新主机", "IndependentFilesRefreshHosts");
    private readonly TextBlock status = Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, "IndependentFilesStatus");
    private readonly IndependentFilesPane left;
    private readonly IndependentFilesPane right;
    private ContentDialog? prompt;
    private bool reviewing, checkingHosts, started, closed, forceClose;
    private long hostSelectionVersion;

    internal DaemonClient? CurrentDaemon => owner.IndependentFilesDaemon;
    internal bool ClosedWindow => closed;
    internal bool HasWork => reviewing || prompt != null || left.ActiveChange || right.ActiveChange;
    internal bool HasUnknown => left.HasUnknown || right.HasUnknown;
    internal CancellationToken Lifetime => lifetime;
    internal (long Navigation, long Draft) RightNavigationVersion => right.NavigationVersion;

    internal IndependentFilesWindow(MainWindow owner, DaemonClient? source, SharedHostRoute? host,
        SharedHostRoute[]? routes)
    {
        this.owner = owner;
        lifetime = stopping.Token;
        Title = "独立文件管理 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(area.Width - 30, 1280), Math.Min(area.Height - 30, 780)));

        left = new IndependentFilesPane(this, "左栏", "IndependentFilesLeft");
        right = new IndependentFilesPane(this, "右栏", "IndependentFilesRight");
        var panes = new Grid { ColumnSpacing = 18 };
        panes.ColumnDefinitions.Add(new ColumnDefinition());
        panes.ColumnDefinitions.Add(new ColumnDefinition());
        panes.Children.Add(left.Root);
        Grid.SetColumn(right.Root, 1);
        panes.Children.Add(right.Root);

        AddRow(Bar(copyLeft, copyRight, hosts), GridLength.Auto);
        AddRow(status, GridLength.Auto);
        AddRow(panes, new GridLength(1, GridUnitType.Star));
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        BindFileDrag();
        if (source != null && host != null && routes != null)
        {
            left.SetHosts(routes, source);
            right.SetHosts(routes, source);
            right.UseHost(source, host);
            status.Text = $"查看文件 · 已打开右栏 · {host.Host.Name}";
        }
        root.Loaded += async (_, _) =>
        {
            if (started) return;
            started = true;
            if (host != null) right.FocusPath();
            await Task.WhenAll(left.Start(), right.Start(), routes == null ? RefreshHosts() : Task.CompletedTask);
            UpdateCopyButtons();
        };
        hosts.Click += async (_, _) => await RefreshHosts();
        copyRight.Click += async (_, _) => await Copy(left, right);
        copyLeft.Click += async (_, _) => await Copy(right, left);
        AppWindow.Closing += async (_, args) =>
        {
            if (forceClose) return;
            if (HasWork)
            {
                args.Cancel = true;
                status.Text = "请先完成或取消当前文件操作。";
                return;
            }
            if (editor is { } editing)
            {
                args.Cancel = true;
                if (!await editing.ConfirmClose() || closed || HasWork) return;
                if (!HasUnknown)
                {
                    ForceClose();
                    return;
                }
            }
            if (!HasUnknown) return;
            args.Cancel = true;
            if (await ShowPrompt(new ContentDialog
            {
                Title = "关闭独立文件管理？",
                Content = "仍有文件操作结果待核对。可以取消关闭并使用「查询回执」。",
                PrimaryButtonText = "确认关闭", CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Close
            }) == ContentDialogResult.Primary) ForceClose();
        };
        Closed += (_, _) =>
        {
            closed = true;
            stopping.Cancel();
            left.StopRead();
            right.StopRead();
            stopping.Dispose();
        };
        UpdateCopyButtons();
    }

    internal void ReportHostNavigation(string message)
    {
        if (closed) return;
        status.Text = message;
        if (!owner.IndependentHostTransferBusy) Activate();
    }

    internal string? RedirectHost(DaemonClient source, SharedHostRoute route, (long Navigation, long Draft) rightNavigation,
        HostEntry[] entries, HostProxy[] proxies)
    {
        var pane = left.HasHost(source, route) ? left : right.HasHost(source, route) ? right : null;
        if (pane != null)
        {
            status.Text = $"查看文件 · 已聚焦{(ReferenceEquals(pane, left) ? "左栏" : "右栏")} · {route.Host.Name}";
            Activate();
            pane.FocusPath();
            return null;
        }
        var block = IndependentFileHostTarget.RedirectIssue(EditorState, editor?.HasUnfinishedWork == true,
            reviewing || pickingFiles || pointerCopy is { Started: true } || owner.IndependentHostTransferBusy,
            HasUnknown, prompt != null || left.BusyForHostRedirect || right.BusyForHostRedirect);
        if (block != null) return block;
        if (right.NavigationVersion != rightNavigation) return "核对期间右栏已变化，请重新选择主机。";
        if (ReferenceEquals(editorPane, right)) editor?.ForceClose();
        hostSelectionVersion++;
        // The preceding refresh may have been superseded. Publish the verified
        // choices to both panes while keeping the left directory and selection.
        var routes = IndependentFileHostTarget.Routes(entries, proxies);
        left.SetHosts(routes, source);
        right.SetHosts(routes, source);
        right.UseHost(source, route);
        status.Text = $"查看文件 · 已切换右栏 · {route.Host.Name}";
        Activate();
        right.FocusPath();
        _ = right.Start();
        return null;
    }

    internal static async Task<(HostEntry[] Hosts, HostProxy[] Proxies)> ReadHostDirectory(DaemonClient source,
        CancellationToken ct)
    {
        await source.Verify(ct);
        var entries = await source.Hosts(ct);
        var proxies = entries.Any(host => !string.IsNullOrWhiteSpace(host.ProxyId))
            ? await source.Proxies(ct) : [];
        await source.Verify(ct);
        return (entries, proxies);
    }

    internal void ForceClose()
    {
        if (closed) return;
        forceClose = true;
        prompt?.Hide();
        editor?.ForceClose();
        Close();
    }

    internal async Task<ContentDialogResult> ShowPrompt(ContentDialog dialog)
    {
        if (closed || prompt != null || reviewing || root.XamlRoot == null) return ContentDialogResult.None;
        prompt = dialog;
        dialog.XamlRoot = root.XamlRoot;
        UpdateCopyButtons();
        try { return await dialog.ShowAsync(); }
        finally
        {
            prompt = null;
            UpdateCopyButtons();
        }
    }

    private async Task RefreshHosts()
    {
        if (checkingHosts || closed) return;
        status.Text = "";
        checkingHosts = true;
        hosts.IsEnabled = false;
        long selection = hostSelectionVersion;
        try
        {
            var client = CurrentDaemon ?? throw new IOException("本机 daemon 尚未连接。连接后可刷新主机。");
            var (entries, proxies) = await ReadHostDirectory(client, Lifetime);
            if (closed || selection != hostSelectionVersion) return;
            if (!ReferenceEquals(client, CurrentDaemon))
                throw new IOException("本机 daemon 实例已变化，请刷新主机。");
            var routes = IndependentFileHostTarget.Routes(entries, proxies);
            left.SetHosts(routes, client);
            right.SetHosts(routes, client);
        }
        catch (Exception ex)
        {
            if (!closed && selection == hostSelectionVersion)
                status.Text = $"读取主机失败 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            checkingHosts = false;
            if (!closed) hosts.IsEnabled = true;
        }
    }

    internal void UpdateCopyButtons()
    {
        if (closed) return;
        if (left == null || right == null) return;
        bool available = CanStartCopy;
        copyRight.IsEnabled = available && CaptureCopy(left, right, left.Selected) is { Rejection: null };
        copyLeft.IsEnabled = available && CaptureCopy(right, left, right.Selected) is { Rejection: null };
        left.UpdateFileChoiceButtons();
        right.UpdateFileChoiceButtons();
    }

    private Task Copy(IndependentFilesPane from, IndependentFilesPane to) =>
        CaptureCopy(from, to, from.Selected) is { } intent ? Copy(intent, from.SelectionVersion) : Task.CompletedTask;

    private async Task Copy(FileCopyIntent intent, long selectionVersion, ManagedFileSourceGroup[]? picked = null)
    {
        if (!CanStartCopy || owner.IndependentTransfer is not { } transfer) return;
        bool IsCurrent() => IsCopyCurrent(intent) && selectionVersion == intent.From.SelectionVersion;
        if (!IsCurrent())
        {
            status.Text = "源、目标、选择或服务已变化，请重新选择。";
            return;
        }

        if (intent.Rejection is { } rejection)
        {
            status.Text = rejection;
            return;
        }

        var target = intent.Target;
        var to = intent.To;
        var source = new ManagedFileBatchSource(intent.Origin.Endpoint, intent.Origin.Directory,
            picked == null ? intent.Entries : picked.SelectMany(group => group.Entries).ToArray(),
            intent.HostRevision, intent.DaemonInstance, picked);
        void RefreshDestination()
        {
            _ = root.DispatcherQueue.TryEnqueue(async () =>
            {
                if (!closed && target == to.CurrentLocation && !to.HasWork) await to.Refresh();
            });
        }

        reviewing = true;
        status.Text = "正在核对复制计划…";
        UpdateCopyButtons();
        try
        {
            string message = await transfer(source, target.Endpoint, target.Directory, IsCurrent, RefreshDestination);
            if (!closed)
            {
                status.Text = message;
                if (!message.StartsWith("已开始", StringComparison.Ordinal)) Activate();
            }
        }
        catch (Exception ex)
        {
            if (!closed) status.Text = SharedCoreModel.ErrorText(ex);
        }
        finally
        {
            reviewing = false;
            UpdateCopyButtons();
        }
    }

    private void AddRow(FrameworkElement child, GridLength height)
    {
        Grid.SetRow(child, root.RowDefinitions.Count);
        root.RowDefinitions.Add(new RowDefinition { Height = height });
        root.Children.Add(child);
    }

    internal static T Id<T>(T element, string id) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, id);
        return element;
    }

    internal static Button Button(string label, string id) => Id(new Button { Content = label }, id);

    internal static StackPanel Bar(params UIElement[] controls)
    {
        var bar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 7 };
        foreach (var control in controls) bar.Children.Add(control);
        return bar;
    }
}
