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
        if (independentFiles == null)
        {
            var window = new IndependentFilesWindow(this);
            independentFiles = window;
            window.Closed += (_, _) =>
            {
                if (ReferenceEquals(independentFiles, window)) independentFiles = null;
            };
        }
        independentFiles.Activate();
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
    private bool reviewing, checkingHosts, closed, forceClose;

    internal DaemonClient? CurrentDaemon => owner.IndependentFilesDaemon;
    internal bool ClosedWindow => closed;
    internal bool HasWork => reviewing || prompt != null || left.ActiveChange || right.ActiveChange;
    internal bool HasUnknown => left.HasUnknown || right.HasUnknown;
    internal CancellationToken Lifetime => lifetime;

    internal IndependentFilesWindow(MainWindow owner)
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
        root.Loaded += async (_, _) =>
        {
            await Task.WhenAll(left.Start(), right.Start(), RefreshHosts());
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
        try
        {
            var client = CurrentDaemon ?? throw new IOException("本机 daemon 尚未连接。连接后可刷新主机。");
            var inventory = await client.Hosts(Lifetime);
            var proxies = inventory.Any(host => !string.IsNullOrWhiteSpace(host.ProxyId))
                ? await client.Proxies(Lifetime) : [];
            if (closed) return;
            if (!ReferenceEquals(client, CurrentDaemon))
                throw new IOException("本机 daemon 实例已变化，请刷新主机。");
            var routes = inventory.GroupBy(host => host.Name, StringComparer.Ordinal)
                .Where(group => group.Count() == 1)
                .Select(group => SharedHostRoute.Create(group.Key, inventory, proxies))
                .Where(route => route != null).Select(route => route!)
                .OrderBy(route => route.Host.Name, StringComparer.CurrentCultureIgnoreCase).ToArray();
            left.SetHosts(routes, client);
            right.SetHosts(routes, client);
        }
        catch (Exception ex)
        {
            if (!closed) status.Text = $"读取主机失败 · {SharedCoreModel.ErrorText(ex)}";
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
        bool available = owner.IndependentTransfer != null && !reviewing && prompt == null;
        copyRight.IsEnabled = available && CanCopy(left, right);
        copyLeft.IsEnabled = available && CanCopy(right, left);
    }

    private bool CanCopy(IndependentFilesPane from, IndependentFilesPane to) =>
        from.CurrentLocation is { } source && to.CurrentLocation is { } destination &&
        CurrentDaemon is { } client && ReferenceEquals(source.Client, client) &&
        ReferenceEquals(destination.Client, client) && !from.HasWork && !to.HasWork &&
        (source.Endpoint.IsRemote || destination.Endpoint.IsRemote) &&
        from.Selected is { Length: > 0 } entries && entries.All(item => item.Transferable);

    private async Task Copy(IndependentFilesPane from, IndependentFilesPane to)
    {
        if (reviewing || prompt != null || !CanCopy(from, to) || owner.IndependentTransfer is not { } transfer ||
            from.CurrentLocation is not { Client: { } client } origin || to.CurrentLocation is not { } target) return;

        var source = new ManagedFileBatchSource(origin.Endpoint, origin.Directory, from.Selected,
            owner.HostRevision(), MainWindow.IndependentFilesBatchInstance(client));
        long selection = from.SelectionVersion;
        bool IsCurrent() => !closed && ReferenceEquals(CurrentDaemon, client) &&
            owner.HostRevision() == source.Revision && origin == from.CurrentLocation && target == to.CurrentLocation &&
            selection == from.SelectionVersion && source.Entries.SequenceEqual(from.Selected) &&
            !from.HasWork && !to.HasWork;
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
