using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed class RegisteredConnectionsWindow : Window
{
    private readonly MainWindow owner;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Grid root = Id(new Grid { Padding = new Thickness(16), RowSpacing = 10 }, "Root");
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", PlaceholderText = "选择登记服务", MinWidth = 218 }, "Service");
    private readonly Button refreshServices = Button("刷新服务", "RefreshServices");
    private readonly TextBox search = Id(new TextBox { Header = "搜索", PlaceholderText = "主机别名或地址", MinWidth = 218 }, "Search");
    private readonly ComboBox sort = Id(new ComboBox { Header = "排序", MinWidth = 110 }, "Sort");
    private readonly Button refresh = Button("刷新连接状态", "Refresh");
    private readonly ListView hosts = Id(new ListView { SelectionMode = ListViewSelectionMode.Single }, "HostList");
    private readonly TextBlock status = Text("Status");
    private readonly TextBlock detail = Text("Detail");
    private readonly TextBlock result = Text("Result");
    private readonly Button connect = Button("保持连接…", "Connect");
    private readonly Button disconnect = Button("断开保持连接…", "Disconnect");
    private readonly Button reconnect = Button("重连保持连接…", "Reconnect");
    private readonly Button review = Button("已核对结果…", "Review");
    private readonly Button close = Button("关闭", "Close");

    private RegisteredConnectionSnapshot? snapshot;
    private DaemonClient? snapshotSource;
    private RegisteredConnectionOperation? inDoubt;
    private ContentDialog? prompt;
    private string? alias;
    private bool changingServices, loaded, loading, writing, reviewed, closed, forced;

    internal bool Busy => writing || prompt != null;
    internal bool HasUnknown => inDoubt != null;

    internal RegisteredConnectionsWindow(MainWindow owner)
    {
        this.owner = owner;
        Title = "登记服务连接 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(area.Width, 880), Math.Min(area.Height, 650)));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 645;
            presenter.PreferredMinimumHeight = 420;
        }

        AutomationProperties.SetName(hosts, "登记服务主机列表");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(result, AutomationLiveSetting.Polite);
        sort.ItemsSource = new[] { "按别名", "按保持状态" };
        sort.SelectedIndex = 0;

        AddRow(Bar(services, refreshServices));
        AddRow(Bar(search, sort, refresh));
        AddRow(status);
        AddRow(result);
        AddRow(hosts, fill: true);
        AddRow(detail);
        AddRow(Bar(connect, disconnect, reconnect, review, close));
        Content = root;

        services.SelectionChanged += async (_, _) =>
        {
            var selected = services.SelectedItem as string;
            if (changingServices || loading || Busy || HasUnknown || alias == selected) return;
            alias = selected;
            SetText(result, "");
            await RefreshView(preserveSelection: false);
        };
        refreshServices.Click += async (_, _) => await ListServices();
        refresh.Click += async (_, _) => await RefreshView();
        search.TextChanged += (_, _) => ShowRows((hosts.SelectedItem as RegisteredConnectionRow)?.Host.Name);
        sort.SelectionChanged += (_, _) => ShowRows((hosts.SelectedItem as RegisteredConnectionRow)?.Host.Name);
        hosts.SelectionChanged += (_, _) => Paint();
        connect.Click += async (_, _) => await Change(RegisteredConnectionAction.Connect);
        disconnect.Click += async (_, _) => await Change(RegisteredConnectionAction.Disconnect);
        reconnect.Click += async (_, _) => await Change(RegisteredConnectionAction.Reconnect);
        review.Click += async (_, _) => await ReviewUnknown();
        close.Click += async (_, _) => await CloseWindow();
        root.Loaded += async (_, _) =>
        {
            if (loaded) return;
            loaded = true;
            if (hosts.SelectedItem is { } row) hosts.ScrollIntoView(row);
            if (services.ItemsSource == null && !loading) await ListServices();
        };
        Activated += (_, _) => RefreshOwnerState();
        AppWindow.Closing += async (_, args) =>
        {
            if (forced || (!Busy && !HasUnknown)) return;
            args.Cancel = true;
            await CloseWindow();
        };
        Closed += (_, _) =>
        {
            closed = true;
            lifetime.Cancel();
            lifetime.Dispose();
        };

        SetText(status, "请选择登记服务。");
        Paint();
    }

    internal void RefreshOwnerState()
    {
        if (closed) return;
        if (!Busy && !loading && snapshot != null && owner.RegisteredBroker != snapshotSource)
            ClearSnapshot("本机 daemon 已变化。请重新读取登记服务。");
        Paint();
    }

    internal void ForceClose()
    {
        if (closed) return;
        forced = true;
        prompt?.Hide();
        Close();
    }

    internal async Task<string?> LocateAsync(DaemonClient source, string alias, string revision, Guid localId,
        Guid peerId, HostEntry host, Func<bool> current)
    {
        if (closed || loading || Busy || HasUnknown)
            return "登记服务连接窗口正在处理其他操作。";
        bool Current() => !closed && owner.RegisteredSettingsSource == source && current();
        if (!Current()) return "登记服务或所选引用已变化。请重新选择。";

        loading = true;
        Paint();
        try
        {
            using var deadline = Deadline(75);
            var contents = await source.ReadRegisteredConnections(alias, deadline.Token, revision, localId, peerId);
            if (!Current() || contents.Find(host.Name) is not { } row || row.Host.ChangesConnection(host))
                return "登记服务或所选主机已变化。请刷新引用后重试。";

            ApplySnapshot(source, contents, host.Name, clearSearch: true);
            if (loaded && hosts.SelectedItem is { } selected) hosts.ScrollIntoView(selected);
            SetText(result, $"已定位主机「{host.Name}」。");
            return null;
        }
        catch (Exception error)
        {
            return Current() ? Failure(error) : "登记服务或所选引用已变化。请重新选择。";
        }
        finally
        {
            loading = false;
            Paint();
        }
    }

    private async Task ListServices()
    {
        if (closed || loading || Busy || HasUnknown) return;
        if (owner.RegisteredSettingsSource is not { } source)
        {
            ClearSnapshot("本机 daemon 未连接。连接后请刷新服务列表。");
            Paint();
            return;
        }

        loading = true;
        ClearSnapshot("正在读取本机登记服务…");
        Paint();
        try
        {
            using var deadline = Deadline(15);
            var registry = await DaemonClient.ReadMonitorRegistry(deadline.Token);
            if (closed || owner.RegisteredBroker != source) throw new DaemonInstanceChangedException();
            if (!registry.Entries.Any(entry => entry.Alias == alias)) alias = null;
            SetServices(registry);
            if (alias == null)
                SetText(status, registry.Entries.Length == 0 ? "本机没有登记服务。" : "请选择登记服务。");
        }
        catch (Exception error)
        {
            if (!closed) SetText(status, Failure(error));
            return;
        }
        finally
        {
            loading = false;
            Paint();
        }

        if (alias != null) await RefreshView(preserveSelection: false);
    }

    private async Task RefreshView(bool preserveSelection = true, string? selectHost = null,
        RegisteredConnectionBinding? expected = null)
    {
        if (closed || Busy || loading || alias is not { } selectedAlias) return;
        var pending = inDoubt;
        expected ??= pending?.Binding;
        var preferred = selectHost ?? pending?.Host.Name ??
            (preserveSelection ? (hosts.SelectedItem as RegisteredConnectionRow)?.Host.Name : null);
        loading = true;
        reviewed = false;
        ClearSnapshot("正在读取登记服务与连接状态…");
        Paint();
        try
        {
            var source = owner.RegisteredSettingsSource ?? throw new DaemonInstanceChangedException();
            using var deadline = Deadline(75);
            var contents = await source.ReadRegisteredConnections(selectedAlias, deadline.Token,
                expected?.Registry.Revision, expected?.Local.InstanceId, expected?.Peer.InstanceId);
            if (closed || owner.RegisteredBroker != source) throw new DaemonInstanceChangedException();
            if (expected != null && !expected.SameTarget(contents.Binding))
                throw new DaemonInstanceChangedException();

            ApplySnapshot(source, contents, preferred);
            if (pending != null)
            {
                var observed = pending.Observe(contents);
                reviewed = observed is { State: not (RegisteredConnectionState.Unknown or RegisteredConnectionState.Unavailable) };
                var observation = reviewed ? $"当前观察：{observed!.Title}。"
                    : "原主机的连接或路由无法核对，请在原服务上确认。";
                SetText(result, $"{pending.Binding.Alias} · {pending.Host.Name} · {pending.Caption}结果待确认。{observation}请求未自动重发。");
            }
        }
        catch (Exception error)
        {
            if (!closed) ClearSnapshot(Failure(error));
        }
        finally
        {
            loading = false;
            Paint();
        }
    }

    private async Task Change(RegisteredConnectionAction action)
    {
        if (!Ready || Busy || loading || HasUnknown ||
            hosts.SelectedItem is not RegisteredConnectionRow { Route: { } route } selected ||
            !selected.Allows(action) || snapshot is not { Binding.CanControl: true } before ||
            snapshotSource is not { } source) return;

        var operation = new RegisteredConnectionOperation(before.Binding, route, action);
        int sent = 0;
        bool readAfter = false;
        writing = true;
        Paint();
        try
        {
            if (!await Confirm(operation.Caption + "？", operation.Confirmation, operation.Caption))
            {
                if (!closed) SetText(result, "操作已取消。");
                return;
            }

            RequireSelection();
            SetText(status, "正在核对登记服务、主机路由和连接状态…");
            using var verification = Deadline(75);
            var fresh = await source.ReadRegisteredConnections(operation.Binding.Alias, verification.Token,
                operation.Binding.Registry.Revision, operation.Binding.Local.InstanceId, operation.Binding.Peer.InstanceId);
            RequireSelection();
            if (!operation.CanSubmit(fresh)) throw new MonitorReadException(MonitorIssue.Changed);

            SetText(status, "正在等待登记服务回执。如需审批，请在该服务的审阅中处理。");
            using var submit = Deadline(615);
            await source.ChangeRegisteredConnection(operation, submit.Token, () =>
            {
                // Manage invokes this callback after verification, possibly off the dispatcher.
                // The selection is locked until the receipt or an uncertain outcome.
                if (owner.RegisteredSettingsSource != source || submit.IsCancellationRequested)
                    throw new DaemonInstanceChangedException();
                Interlocked.Exchange(ref sent, 1);
            });
            if (closed) return;
            SetText(result, $"{operation.Binding.Alias} · {operation.Host.Name} · 服务已确认：{operation.Caption}。");
            readAfter = true;
        }
        catch (Exception error)
        {
            if (closed) return;
            if (RegisteredConnectionOperation.IsUnknown(error, Volatile.Read(ref sent) != 0))
            {
                inDoubt = operation;
                SetText(result, $"{operation.Binding.Alias} · {operation.Host.Name} · {operation.Caption}结果待确认。正在只读核对。");
                readAfter = true;
            }
            else
            {
                SetText(result, $"{operation.Caption}未完成 · {Failure(error)}");
                ClearSnapshot("请刷新连接状态并重新确认。");
            }
        }
        finally
        {
            writing = false;
            if (!closed)
            {
                if (readAfter) await RefreshView(selectHost: operation.Host.Name, expected: operation.Binding);
                else Paint();
            }
        }

        void RequireSelection()
        {
            RequireSource(source);
            if (alias != operation.Binding.Alias || snapshot != before || !ReferenceEquals(hosts.SelectedItem, selected))
                throw new MonitorReadException(MonitorIssue.Changed);
        }
    }

    private async Task ReviewUnknown()
    {
        if (Busy || loading || !Ready || !reviewed || inDoubt is not { } pending) return;
        if (!await Confirm("已核对原服务连接状态？", $"{pending.Target}\n\n{result.Text}", "确认已核对") ||
            !Ready || inDoubt != pending) return;
        inDoubt = null;
        reviewed = false;
        SetText(result, "已核对当前连接状态。");
        Paint();
    }

    private async Task CloseWindow()
    {
        if (closed || Busy) return;
        if (inDoubt is { } pending && !await Confirm("关闭登记服务连接？",
            $"{pending.Target}\n\n此操作结果待确认。关闭后请在原服务上核对连接状态。", "关闭窗口")) return;
        ForceClose();
    }

    private bool Ready => !closed && snapshot != null && snapshotSource != null &&
        owner.RegisteredSettingsSource == snapshotSource;

    private void RequireSource(DaemonClient source)
    {
        if (closed || owner.RegisteredSettingsSource != source)
            throw new DaemonInstanceChangedException();
    }

    private void ApplySnapshot(DaemonClient source, RegisteredConnectionSnapshot contents, string? selectHost, bool clearSearch = false)
    {
        alias = contents.Binding.Alias;
        SetServices(contents.Binding.Registry);
        if (clearSearch) search.Text = "";
        snapshotSource = source;
        snapshot = contents;
        var notice = contents.Notice == null ? "" : $" · {contents.Notice}";
        SetText(status, $"{contents.Binding.Label} · {contents.Rows.Length} 台可读主机{notice}");
        ShowRows(selectHost);
    }

    private void SetServices(MonitorRegistry registry)
    {
        changingServices = true;
        services.ItemsSource = registry.Entries.Select(entry => entry.Alias).Order(StringComparer.OrdinalIgnoreCase).ToArray();
        services.SelectedItem = alias;
        changingServices = false;
    }

    private void ClearSnapshot(string message)
    {
        snapshotSource = null;
        snapshot = null;
        hosts.ItemsSource = null;
        SetText(status, message);
    }

    private void ShowRows(string? selectHost)
    {
        var rows = snapshot?.Filter(search.Text, sort.SelectedIndex == 1).ToArray();
        hosts.ItemsSource = rows;
        hosts.SelectedItem = rows?.FirstOrDefault(row => row.Host.Name == selectHost);
        Paint();
    }

    private void Paint()
    {
        if (closed) return;
        bool idle = !Busy && !loading;
        bool canWrite = idle && !HasUnknown && Ready && snapshot!.Binding.CanControl;
        var row = hosts.SelectedItem as RegisteredConnectionRow;
        services.IsEnabled = idle && !HasUnknown && services.Items.Count > 0;
        refreshServices.IsEnabled = idle && !HasUnknown;
        refresh.IsEnabled = idle && alias != null;
        hosts.IsEnabled = search.IsEnabled = sort.IsEnabled = idle;
        connect.IsEnabled = canWrite && row?.Allows(RegisteredConnectionAction.Connect) == true;
        disconnect.IsEnabled = canWrite && row?.Allows(RegisteredConnectionAction.Disconnect) == true;
        reconnect.IsEnabled = canWrite && row?.Allows(RegisteredConnectionAction.Reconnect) == true;
        review.Visibility = HasUnknown ? Visibility.Visible : Visibility.Collapsed;
        review.IsEnabled = idle && Ready && reviewed;
        close.IsEnabled = !Busy;
        SetText(detail, Ready ? row?.Detail ?? "" : "");
    }

    private async Task<bool> Confirm(string title, string message, string primary)
    {
        if (closed || prompt != null || root.XamlRoot == null) return false;
        var dialog = Id(new ContentDialog { XamlRoot = root.XamlRoot, Title = title,
            Content = Id(new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, MaxWidth = 560 }, "ConfirmTarget"),
            PrimaryButtonText = primary, CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close }, "Confirm");
        prompt = dialog;
        Paint();
        try { return await dialog.ShowAsync() == ContentDialogResult.Primary; }
        finally { prompt = null; Paint(); }
    }

    private CancellationTokenSource Deadline(int seconds)
    {
        var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        deadline.CancelAfter(TimeSpan.FromSeconds(seconds));
        return deadline;
    }

    private static string Failure(Exception error) => DaemonClient.MonitorFailure(error) switch
    {
        MonitorIssue.Changed => "登记服务、daemon 实例、路由或连接状态已变化。请刷新并重新选择。",
        MonitorIssue.Unsupported => "两端 daemon 需要支持登记服务连接管理。",
        _ when error is DaemonApiException { StatusCode: { } status } api && (int)status is >= 400 and < 500 => api.Message,
        MonitorIssue.Refused => "操作被拒绝。请检查登记范围、管理员权限和执行 Gate。",
        MonitorIssue.InvalidResponse => "登记服务返回的数据无法读取。",
        _ => "登记服务离线或未响应。请检查连接后刷新。"
    };

    private static T Id<T>(T element, string name) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, "RegisteredConnections" + name);
        return element;
    }

    private static TextBlock Text(string id) => Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, id);
    private static Button Button(string label, string id) => Id(new Button { Content = label }, id);

    private static void SetText(TextBlock block, string message)
    {
        block.Text = message;
        AutomationProperties.SetHelpText(block, message);
    }

    private static StackPanel Bar(params UIElement[] elements)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foreach (var element in elements) row.Children.Add(element);
        return row;
    }

    private void AddRow(FrameworkElement element, bool fill = false)
    {
        Grid.SetRow(element, root.RowDefinitions.Count);
        root.RowDefinitions.Add(new RowDefinition { Height = fill ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        root.Children.Add(element);
    }
}
