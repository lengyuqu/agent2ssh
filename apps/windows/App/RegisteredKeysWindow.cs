using System;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed partial class RegisteredKeysWindow : Window
{
    private const string Changed = "登记服务、daemon 实例、密钥或引用已变化。请刷新并重新选择。";

    private readonly MainWindow owner;
    private readonly Func<DaemonClient, string, string, Guid, Guid, HostEntry, Func<bool>, Task<string?>> locate;
    private readonly CancellationTokenSource lifetime = new();
    private readonly ComboBox services = Id(new ComboBox
    {
        Header = "登记服务", PlaceholderText = "选择登记服务", MinWidth = 230
    }, "Service");
    private readonly Button refreshServices = Button("刷新服务", "RefreshServices");
    private readonly Button refresh = Button("刷新密钥", "Refresh");
    private readonly Button toggle = Button("展开引用主机", "ReferenceToggle");
    private readonly ListView keys = Id(new ListView { SelectionMode = ListViewSelectionMode.Single }, "List");
    private readonly TextBlock sourceLabel = Text("Source");
    private readonly TextBlock status = Text("Status");
    private readonly TextBlock metadata = Text("Metadata");
    private readonly TextBlock compatibility = Text("Compatibility");
    private readonly TextBlock referenceStatus = Text("ReferenceStatus");
    private readonly TextBlock result = Text("Result");
    private readonly StackPanel rows = new() { Spacing = 6 };
    private readonly ScrollViewer scroll;
    private RegisteredKeyInventory? inventory;
    private DaemonClient? inventorySource;
    private CancellationTokenSource? viewRead;
    private CancellationTokenSource? locateRead;
    private bool listing, changingServices, expanded, closed;

    internal RegisteredKeysWindow(MainWindow owner,
        Func<DaemonClient, string, string, Guid, Guid, HostEntry, Func<bool>, Task<string?>> locate)
    {
        this.owner = owner;
        this.locate = locate;
        Title = "登记服务密钥 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(area.Width, 870), Math.Min(area.Height, 600)));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 640;
            presenter.PreferredMinimumHeight = 440;
        }
        AutomationProperties.SetName(keys, "受管密钥列表");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(result, AutomationLiveSetting.Polite);

        var root = new Grid { Padding = new Thickness(16), RowSpacing = 10 };
        var bar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foreach (var item in new FrameworkElement[] { services, refreshServices, refresh })
        {
            item.VerticalAlignment = VerticalAlignment.Bottom;
            bar.Children.Add(item);
        }
        var details = new Grid { RowSpacing = 8 };
        scroll = new ScrollViewer { Content = rows, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Row(details, metadata, GridLength.Auto);
        Row(details, referenceStatus, GridLength.Auto);
        Row(details, compatibility, GridLength.Auto);
        Row(details, toggle, GridLength.Auto);
        Row(details, scroll, new GridLength(1, GridUnitType.Star));
        var body = new Grid { ColumnSpacing = 16 };
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(2, GridUnitType.Star) });
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(3, GridUnitType.Star) });
        body.Children.Add(keys);
        Grid.SetColumn(details, 1);
        body.Children.Add(details);
        var close = Button("关闭", "Close");
        close.HorizontalAlignment = HorizontalAlignment.Right;
        Row(root, bar, GridLength.Auto);
        Row(root, sourceLabel, GridLength.Auto);
        Row(root, status, GridLength.Auto);
        Row(root, body, new GridLength(1, GridUnitType.Star));
        Row(root, result, GridLength.Auto);
        Row(root, close, GridLength.Auto);
        Content = root;
        UiTheme.ApplyWindowChrome(this);

        services.SelectionChanged += async (_, _) => { if (!changingServices) await ReadView(); };
        refreshServices.Click += async (_, _) => await ListServices();
        refresh.Click += async (_, _) => await ReadView();
        keys.SelectionChanged += (_, _) =>
        {
            if (InvalidateChangedSource()) return;
            CancelLocation();
            expanded = false;
            SetText(result, "");
            PaintKey();
        };
        toggle.Click += (_, _) =>
        {
            if (InvalidateChangedSource()) return;
            expanded = !expanded;
            if (!expanded) CancelLocation();
            SetText(result, "");
            PaintKey();
        };
        close.Click += (_, _) => ForceClose();
        root.Loaded += async (_, _) => { if (services.ItemsSource == null) await ListServices(); };
        Activated += (_, args) =>
        {
            if (args.WindowActivationState != WindowActivationState.Deactivated) InvalidateChangedSource();
        };
        Closed += (_, _) =>
        {
            closed = true;
            lifetime.Cancel();
            lifetime.Dispose();
        };
        ClearView("请选择登记服务。");
    }

    internal void ForceClose()
    {
        if (!closed) Close();
    }

    private bool InvalidateChangedSource()
    {
        if (closed) return true;
        if (inventorySource == null || inventorySource == owner.RegisteredBroker) return false;
        ClearView(Changed);
        return true;
    }

    private async Task ListServices()
    {
        if (listing || closed) return;
        listing = true;
        string? previous = services.SelectedItem as string;
        SetText(sourceLabel, "");
        ClearView("正在读取本机登记服务…");
        SetText(result, "");
        try
        {
            var registry = await DaemonClient.ReadMonitorRegistry(lifetime.Token);
            if (closed) return;
            var aliases = Array.ConvertAll(registry.Entries, entry => entry.Alias);
            Array.Sort(aliases, StringComparer.Ordinal);
            SetServices(aliases, previous);
            if (services.SelectedItem != null) await ReadView();
            else SetText(status, aliases.Length == 0 ? "本机暂无已登记的服务。" : "请选择登记服务。");
        }
        catch (Exception error)
        {
            if (closed) return;
            SetServices([], null);
            SetText(status, Failure(error));
        }
        finally
        {
            listing = false;
            if (!closed) PaintActions();
        }
    }

    private void SetServices(string[] aliases, string? previous)
    {
        changingServices = true;
        try
        {
            services.ItemsSource = aliases;
            services.SelectedItem = previous == null || Array.IndexOf(aliases, previous) < 0 ? null : previous;
        }
        finally { changingServices = false; }
    }

    private async Task ReadView()
    {
        if (closed) return;
        var alias = services.SelectedItem as string;
        SetText(sourceLabel, alias == null ? "" : $"登记服务「{alias}」 · 只读");
        ClearView(alias == null ? "请选择登记服务。" : "正在读取登记服务密钥…");
        SetText(result, "");
        if (alias == null) return;
        if (owner.RegisteredSettingsSource is not { } source)
        {
            SetText(status, "本机 daemon 未连接。请连接后刷新密钥。");
            return;
        }

        using var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        request.CancelAfter(TimeSpan.FromSeconds(115));
        viewRead = request;
        PaintActions();
        bool OwnsView() => !closed && viewRead == request && Equals(services.SelectedItem, alias);
        try
        {
            var received = await source.ReadRegisteredKeyInventory(alias, null, request.Token);
            if (!OwnsView()) return;
            if (source != owner.RegisteredBroker) throw new DaemonInstanceChangedException();
            inventorySource = source;
            inventory = received;
            keys.ItemsSource = received.Keys;
            SetText(status, received.Keys.Length == 0 ? "没有受管密钥。" : $"受管密钥 · {received.Keys.Length} 把");
            PaintKey();
        }
        catch (Exception error)
        {
            if (OwnsView()) SetText(status, Failure(error));
        }
        finally
        {
            if (viewRead == request) viewRead = null;
            if (!closed) PaintActions();
        }
    }

    private void ClearView(string message)
    {
        var pending = viewRead;
        viewRead = null;
        pending?.Cancel();
        CancelLocation();
        expanded = false;
        inventorySource = null;
        inventory = null;
        keys.ItemsSource = null;
        SetText(status, message);
        PaintKey();
        PaintActions();
    }

    private void CancelLocation()
    {
        var pending = locateRead;
        locateRead = null;
        pending?.Cancel();
    }

    private static HostReferenceSnapshot Snapshot(RegisteredKeyInventory current) =>
        new(current.Binding.Peer.InstanceId!.Value, current.Hosts, [], current.Keys, RegisteredService: true);

    private void PaintActions()
    {
        services.IsEnabled = !listing && services.Items.Count > 0;
        refreshServices.IsEnabled = !listing;
        refresh.IsEnabled = !listing && services.SelectedItem != null && viewRead == null;
    }

    private void PaintKey()
    {
        rows.Children.Clear();
        toggle.Visibility = scroll.Visibility = Visibility.Collapsed;
        SetText(metadata, "");
        SetText(compatibility, "");
        SetText(referenceStatus, "");
        if (inventory is not { } current) return;
        if (keys.SelectedItem is not ManagedKey key)
        {
            if (current.Keys.Length > 0) SetText(referenceStatus, "请选择受管密钥。");
            return;
        }

        var created = key.CreatedAt?.ToString("yyyy-MM-dd HH:mm:ss zzz") ?? "未知";
        SetText(metadata, $"{key.Name} · {key.KeyType}\n创建时间 · {created}\n服务路径 · {key.PrivatePath}");
        if (key.HostReferences == null)
            SetText(compatibility, "此服务版本仅显示路径完全一致的引用。其他路径写法可能无法识别。");

        var references = Snapshot(current).References(key);
        SetText(referenceStatus, references.Length == 0 ? "暂无主机引用" : $"引用主机 · {references.Length} 台");
        if (references.Length == 0) return;
        toggle.Content = expanded ? "收起引用主机" : "展开引用主机";
        toggle.Visibility = Visibility.Visible;
        if (!expanded) return;
        foreach (var target in references)
        {
            var button = Button(target.Host.Name, $"ReferenceHost-{target.Host.Name}");
            button.HorizontalAlignment = HorizontalAlignment.Stretch;
            button.HorizontalContentAlignment = HorizontalAlignment.Left;
            button.IsEnabled = locateRead == null;
            string label = $"定位主机 · {target.Host.Name}";
            AutomationProperties.SetName(button, label);
            ToolTipService.SetToolTip(button, label);
            button.Click += async (_, _) => await Locate(current, key, target);
            rows.Children.Add(button);
        }
        scroll.Visibility = Visibility.Visible;
    }

    private async Task Locate(RegisteredKeyInventory shown, ManagedKey key, HostReferenceTarget target)
    {
        if (InvalidateChangedSource() || locateRead != null || !expanded ||
            !ReferenceEquals(inventory, shown) || !ReferenceEquals(keys.SelectedItem, key) ||
            inventorySource is not { } source) return;
        var binding = shown.Binding;
        using var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        request.CancelAfter(TimeSpan.FromSeconds(115));
        locateRead = request;
        bool returned = false;
        bool OwnsLocation() => !closed && (returned || locateRead == request) && expanded &&
            Equals(services.SelectedItem, binding.Alias) && ReferenceEquals(inventory, shown) &&
            ReferenceEquals(keys.SelectedItem, key);
        bool Current() => OwnsLocation() && !request.IsCancellationRequested && source == owner.RegisteredSettingsSource;
        SetText(result, "正在核对服务、密钥与引用…");
        foreach (var item in rows.Children) if (item is Button button) button.IsEnabled = false;
        try
        {
            var latest = await source.ReadRegisteredKeyInventory(binding.Alias, binding, request.Token);
            if (!OwnsLocation()) return;
            request.Token.ThrowIfCancellationRequested();
            if (!Current() || target.Resolve(Snapshot(latest)) is not { } host)
                throw new MonitorReadException(MonitorIssue.Changed);

            string? problem = await locate(source, binding.Alias, binding.Revision,
                binding.Local.InstanceId!.Value, binding.Peer.InstanceId!.Value, host, Current);
            if (!OwnsLocation()) return;
            if (source != owner.RegisteredBroker) throw new DaemonInstanceChangedException();
            if (problem == null) request.Token.ThrowIfCancellationRequested();
            if (problem != null)
            {
                ClearView("请刷新密钥并重新选择引用。");
                SetText(result, problem);
                return;
            }
            returned = true;
            SetText(result, $"已在登记服务「{binding.Alias}」定位主机「{host.Name}」。");
        }
        catch (Exception error)
        {
            if (!OwnsLocation()) return;
            ClearView("请刷新密钥并重新选择引用。");
            SetText(result, Failure(error));
        }
        finally
        {
            if (locateRead == request)
            {
                locateRead = null;
                PaintKey();
            }
        }
    }

    private static string Failure(Exception error) => DaemonClient.MonitorFailure(error) switch
    {
        MonitorIssue.Changed => Changed,
        MonitorIssue.Refused => "登记服务密钥需要两端完整的管理员权限，并通过 HTTPS 或回环地址登记。",
        MonitorIssue.Unsupported => "当前版本不支持登记服务密钥。请更新本机和登记服务的 daemon。",
        MonitorIssue.InvalidResponse => "登记服务返回的数据无法读取。",
        _ => "登记服务离线或未响应。请检查连接后刷新。"
    };

    private static T Id<T>(T element, string name) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, "RegisteredKeys" + name);
        return element;
    }

    private static TextBlock Text(string name) => Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, name);
    private static Button Button(string label, string name) => Id(new Button { Content = label }, name);
    private static void SetText(TextBlock element, string value)
    {
        element.Text = value;
        AutomationProperties.SetHelpText(element, value);
    }

    private static void Row(Grid grid, FrameworkElement element, GridLength height)
    {
        Grid.SetRow(element, grid.RowDefinitions.Count);
        grid.RowDefinitions.Add(new RowDefinition { Height = height });
        grid.Children.Add(element);
    }
}
