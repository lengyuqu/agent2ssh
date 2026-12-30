using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;
using Windows.Foundation;

namespace Agent2SSHNative;

internal sealed partial class RegisteredConnectionsWindow : Window
{
    private readonly MainWindow owner;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Grid root = Id(new Grid { Padding = new Thickness(16), RowSpacing = 10 }, "Root");
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", PlaceholderText = "选择登记服务", MinWidth = 158 }, "Service");
    private readonly Button refreshServices = Button("刷新服务", "RefreshServices");
    private readonly TextBox search = Id(new TextBox { Header = "搜索", PlaceholderText = "主机、地址、分组或属性（空格分隔）", MinWidth = 120 }, "Search");
    private readonly ComboBox sort = Id(new ComboBox { Header = "排序", MinWidth = 110 }, "Sort");
    private readonly Button filter = Button("筛选", "Filter");
    private readonly Button display = Button("显示字段", "Display");
    private readonly Button clearFilters = Button("清除筛选", "ClearFilters");
    private readonly Button restoreDirectory = Button("恢复目录视图", "RestoreDirectory");
    private readonly Button returnOrigin = Button("返回来源", "ReturnOrigin");
    private readonly TextBlock matchCount = Text("MatchCount");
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

    private readonly RegisteredDirectoryPreferencesStore directoryStore = new();
    private readonly Dictionary<string, RegisteredDirectoryState> directories = new(StringComparer.Ordinal);
    private RegisteredDirectoryState? directory;
    private RegisteredConnectionSnapshot? snapshot;
    private DaemonClient? snapshotSource;
    private RegisteredConnectionOperation? inDoubt;
    private Func<bool>? returnToOrigin;
    private ContentDialog? prompt;
    private string? alias;
    private bool changingServices, changingDirectory, rebuildingHosts, preferencesUnsaved;
    private bool loaded, loading, writing, reviewed, closed, forced;

    private sealed class HostItem(RegisteredConnectionRow row) : ListViewItem
    {
        internal RegisteredConnectionRow Row { get; } = row;
    }

    private RegisteredConnectionRow? SelectedRow => (hosts.SelectedItem as HostItem)?.Row;

    internal bool Busy => openingHost || writing || prompt != null;
    internal bool HasUnknown => inDoubt != null;

    internal RegisteredConnectionsWindow(MainWindow owner)
    {
        this.owner = owner;
        Title = "登记服务连接 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(area.Width, 880), Math.Min(area.Height, 650)));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 555;
            presenter.PreferredMinimumHeight = 420;
        }

        AutomationProperties.SetName(hosts, "登记服务主机列表");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(result, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(matchCount, AutomationLiveSetting.Polite);
        sort.ItemsSource = Enum.GetValues<HostSortOrder>().Select(order => order.Title()).ToArray();
        sort.SelectedIndex = 0;

        var sourceBar = UiTheme.SourceBar(services, refreshServices);
        var header = new StackPanel { Spacing = 4 };
        header.Children.Add(sourceBar);
        AutomationProperties.SetName(services, "登记服务");
        AutomationProperties.SetName(search, "搜索主机");
        AutomationProperties.SetName(sort, "排序");
        var searchRow = new Grid { ColumnSpacing = 8, RowSpacing = 6 };
        searchRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        searchRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        searchRow.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        searchRow.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        searchRow.Children.Add(search);
        Grid.SetColumn(sort, 1);
        searchRow.Children.Add(sort);
        header.Children.Add(searchRow);
        header.Children.Add(Bar(filter, display, clearFilters, refresh, restoreDirectory, returnOrigin));
        var info = new Grid { ColumnSpacing = 8 };
        info.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        info.ColumnDefinitions.Add(new());
        info.Children.Add(matchCount);
        Grid.SetColumn(status, 1);
        info.Children.Add(status);
        header.Children.Add(info);
        header.Children.Add(result);
        AddRow(header);
        AddRow(hosts, fill: true);
        var footer = new StackPanel { Spacing = 4 };
        footer.Children.Add(detail);
        footer.Children.Add(terminalNotice);
        footer.Children.Add(Bar(terminal, files, connect, disconnect, reconnect, review, close));
        AddRow(footer);
        foreach (var text in new[] { status, detail, terminalNotice, result })
            UiTheme.CompactInfo(text, text == result ? 2 : 1);

        var viewport = new ScrollViewer { Content = root, HorizontalScrollMode = ScrollMode.Disabled,
            HorizontalContentAlignment = HorizontalAlignment.Stretch };
        void Fit()
        {
            // Bound the list in both layouts. Only scroll the form for wrapping toolbars
            // and outstanding write notices that no longer fit above/below a full row.
            root.Height = Math.Max(viewport.ActualHeight, header.ActualHeight + footer.ActualHeight +
                root.Padding.Top + root.Padding.Bottom + root.RowSpacing * 2 + 104);
        }
        header.SizeChanged += (_, _) => Fit();
        footer.SizeChanged += (_, _) => Fit();
        viewport.SizeChanged += (_, args) =>
        {
            bool tight = args.NewSize.Height < 550;
            root.Padding = new Thickness(tight ? 9 : 16);
            root.RowSpacing = tight ? 5 : 10;
            sourceBar.Padding = tight ? new Thickness(8, 4, 8, 4) : new Thickness(12, 9, 12, 11);
            services.Header = tight ? null : "登记服务";
            search.Header = tight ? null : "搜索";
            sort.Header = tight ? null : "排序";
            bool stackSearch = args.NewSize.Width < 350;
            Grid.SetColumn(sort, stackSearch ? 0 : 1);
            Grid.SetRow(sort, stackSearch ? 1 : 0);
            searchRow.ColumnSpacing = stackSearch ? 0 : 8;
            searchRow.RowSpacing = stackSearch ? 6 : 0;
            Fit();
        };
        Content = viewport;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [connect], quiet: [refreshServices, clearFilters, close], danger: [disconnect]);
        UiTheme.ToolStatus(status);
        UiTheme.ToolLists(hosts);
        UiTheme.ApplySurface(root);

        services.SelectionChanged += async (_, _) =>
        {
            var selected = services.SelectedItem as string;
            if (changingServices || loading || Busy || HasUnknown || alias == selected) return;
            SetAlias(selected);
            SetText(result, "");
            await RefreshView();
        };
        refreshServices.Click += async (_, _) => await ListServices();
        refresh.Click += async (_, _) => await RefreshView();
        search.TextChanged += (_, _) =>
        {
            if (changingDirectory || directory is not { } state || Busy || loading) return;
            if (state.Query == search.Text) return;
            state.Query = search.Text;
            DismissReveal();
            ShowRows();
        };
        sort.SelectionChanged += (_, _) =>
        {
            if (changingDirectory || directory is not { } state || Busy || loading) return;
            if (!Enum.IsDefined((HostSortOrder)sort.SelectedIndex)) return;
            state.Preferences.SortOrder = (HostSortOrder)sort.SelectedIndex;
            SaveDirectory();
            ShowRows();
        };
        filter.Click += (_, _) => ShowFilters();
        display.Click += (_, _) => ShowDisplayFields();
        clearFilters.Click += (_, _) => ClearDirectoryFilters();
        restoreDirectory.Click += (_, _) => RestoreDirectory();
        returnOrigin.Click += async (_, _) => await ReturnToOrigin();
        hosts.SelectionChanged += (_, _) => SelectionChanged();
        terminal.Click += async (_, _) => await VisitHost(true);
        files.Click += async (_, _) => await VisitHost(false);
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
        Guid peerId, HostEntry host, Func<bool> current, Func<bool>? returnToOrigin = null)
    {
        if (closed || loading || Busy || HasUnknown)
            return "登记服务连接窗口正在处理其他操作。";
        bool Current() => !closed && owner.RegisteredSettingsSource == source && current();
        if (!Current() || !CanLocate(host.Name)) return "登记服务或所选引用已变化。请重新选择。";

        loading = true;
        Paint();
        try
        {
            using var deadline = Deadline(75);
            var contents = await source.ReadRegisteredConnections(alias, deadline.Token, revision, localId, peerId, includeDirectory: true);
            if (!Current() || contents.Find(host.Name) is not { } row || row.Host.ChangesConnection(host))
                return "登记服务或所选主机已变化。请刷新引用后重试。";

            ApplySnapshot(source, contents, row, returnToOrigin);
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

    internal async Task<string?> BrowseService(string selectedAlias, string registryRevision)
    {
        if (closed || loading || Busy || HasUnknown)
            return "登记服务连接窗口有操作进行中或结果待核对。";
        await ListServices(selectedAlias, registryRevision);
        return null;
    }

    private async Task ListServices(string? requestedAlias = null, string? registryRevision = null)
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
        MonitorRegistry registry;
        try
        {
            using var deadline = Deadline(15);
            registry = await DaemonClient.ReadMonitorRegistry(deadline.Token);
            if (closed || owner.RegisteredBroker != source) throw new DaemonInstanceChangedException();
            if ((requestedAlias ?? alias) is { } selectedAlias &&
                !registry.Entries.Any(entry => entry.Alias == selectedAlias))
            {
                SetServices(registry);
                SetText(status, $"登记服务「{selectedAlias}」已移除。请刷新列表或重新选择来源。");
                return;
            }
            if (registryRevision != null && registry.Revision != registryRevision)
            {
                SetServices(registry);
                SetText(status, "登记配置已变化。请返回工作台刷新并重新选择来源。");
                return;
            }
            if (requestedAlias != null) SetAlias(requestedAlias);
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

        if (alias != null) await RefreshView(registryRevision: registry.Revision);
    }

    private async Task RefreshView(RegisteredConnectionBinding? expected = null, string? registryRevision = null)
    {
        if (closed || Busy || loading || alias is not { } selectedAlias) return;
        var pending = inDoubt;
        expected ??= pending?.Binding;
        loading = true;
        reviewed = false;
        ClearSnapshot("正在读取登记服务与连接状态…", keepReveal: true);
        Paint();
        try
        {
            var source = owner.RegisteredSettingsSource ?? throw new DaemonInstanceChangedException();
            using var deadline = Deadline(75);
            var contents = await source.ReadRegisteredConnections(selectedAlias, deadline.Token,
                expected?.Registry.Revision ?? registryRevision, expected?.Local.InstanceId, expected?.Peer.InstanceId, includeDirectory: true);
            if (closed || owner.RegisteredBroker != source) throw new DaemonInstanceChangedException();
            if (expected != null && !expected.SameTarget(contents.Binding))
                throw new DaemonInstanceChangedException();

            ApplySnapshot(source, contents);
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
            SelectedRow is not { Route: { } route } selected ||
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
                if (readAfter) await RefreshView(expected: operation.Binding);
                else Paint();
            }
        }

        void RequireSelection()
        {
            RequireSource(source);
            if (alias != operation.Binding.Alias || snapshot != before || !ReferenceEquals(SelectedRow, selected))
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

    private void SetAlias(string? value)
    {
        if (alias == value) return;
        // A temporary reveal belongs to its service's directory. ApplySnapshot
        // revalidates its binding and route before displaying it again. Only
        // the cross-window return action belongs to the current navigation.
        returnToOrigin = null;
        alias = value;
        AutomationProperties.SetName(hosts, value == null ? "登记服务主机列表" : $"登记服务「{value}」的主机列表");
        directory = null;
        if (value != null)
        {
            if (!directories.TryGetValue(value, out var state))
                directories.Add(value, state = new(directoryStore.ForService(value)));
            directory = state;
        }
        changingDirectory = true;
        try
        {
            search.Text = directory?.Query ?? "";
            sort.SelectedIndex = (int)(directory?.Preferences.SortOrder ?? HostSortOrder.Default);
        }
        finally { changingDirectory = false; }
    }

    private void ApplySnapshot(DaemonClient source, RegisteredConnectionSnapshot contents,
        RegisteredConnectionRow? locate = null, Func<bool>? returnToOrigin = null)
    {
        SetAlias(contents.Binding.Alias);
        SetServices(contents.Binding.Registry);
        snapshotSource = source;
        snapshot = contents;
        directory!.ValidateSelection(contents);
        if (locate != null)
        {
            directory.Select(contents, locate, reveal: true);
            this.returnToOrigin = returnToOrigin;
        }
        else if (directory.RevealedHost == null) this.returnToOrigin = null;
        var notices = new[] { contents.Notice, contents.GroupNotice }.Where(notice => notice != null);
        SetText(status, string.Join(" · ", new[] { $"{contents.Binding.Label} · {contents.Rows.Length} 台可读主机" }.Concat(notices)));
        ShowRows();
    }

    private void SetServices(MonitorRegistry registry)
    {
        changingServices = true;
        services.ItemsSource = registry.Entries.Select(entry => entry.Alias).Order(StringComparer.OrdinalIgnoreCase).ToArray();
        services.SelectedItem = alias;
        changingServices = false;
    }

    private void ClearSnapshot(string message, bool keepReveal = false)
    {
        if (!keepReveal) DismissReveal();
        snapshotSource = null;
        snapshot = null;
        SetText(status, message);
        ShowRows();
    }

    private static bool CanLocate(string name) => !string.IsNullOrWhiteSpace(name) && name != "local" &&
        !name.StartsWith("local:", StringComparison.Ordinal);

    private void DismissReveal()
    {
        directory?.EndReveal();
        returnToOrigin = null;
    }

    private void RestoreDirectory()
    {
        if (directory is not { RevealedHost: not null } state || !CanEditDirectory(state)) return;
        DismissReveal();
        SetText(result, "已恢复目录视图。");
        ShowRows();
        if (hosts.SelectedItem is HostItem selected)
        {
            hosts.ScrollIntoView(selected);
            selected.Focus(FocusState.Programmatic);
        }
        else search.Focus(FocusState.Programmatic);
    }

    private async Task ReturnToOrigin()
    {
        if (directory is not { RevealedHost: not null } state || !CanEditDirectory(state) || HasUnknown ||
            snapshot is not { } before || snapshotSource is not { } source || returnToOrigin is not { } activate ||
            SelectedRow is not { } row || state.RevealedHost != row.Host.Name) return;
        var binding = before.Binding;
        loading = true;
        Paint();
        try
        {
            using var deadline = Deadline(30);
            var fresh = await source.ReadRegisteredConnections(binding.Alias, deadline.Token,
                binding.Registry.Revision, binding.Local.InstanceId, binding.Peer.InstanceId, includeStatus: false);
            if (!Ready || snapshot != before || !binding.SameTarget(fresh.Binding) ||
                fresh.Find(row.Host.Name) is not { } current || !RegisteredDirectoryState.SameHost(row, current))
                throw new DaemonInstanceChangedException();
            DismissReveal();
            ShowRows();
            SetText(result, activate() ? "已返回来源。" : "来源已关闭或已变化。已恢复目录视图。");
        }
        catch (Exception error)
        {
            if (!closed) ClearSnapshot(Failure(error));
        }
        finally { loading = false; Paint(); }
    }

    private void ShowRows()
    {
        rebuildingHosts = true;
        try
        {
            hosts.Items.Clear();
            SetText(matchCount, "");
            if (snapshot is { } contents && directory is { } state)
            {
                var view = state.Build(contents);
                var fields = HostAttributes.All.Where(state.Preferences.DisplayFields.Contains).ToArray();
                foreach (var group in view.Groups)
                {
                    hosts.Items.Add(GroupHeader(state, group));
                    if (!group.Expanded) continue;
                    foreach (var row in group.Rows)
                    {
                        var item = HostRow(contents.Binding.Alias, row, fields);
                        hosts.Items.Add(item);
                        if (row.Host.Name == state.SelectedHost) hosts.SelectedItem = item;
                    }
                }
                var count = $"匹配 {view.MatchCount} / {contents.Rows.Length} 台";
                if (state.RevealedHost is { } revealed) count += $" · 已临时显示「{revealed}」";
                if (preferencesUnsaved) count += " · 目录偏好未能保存";
                SetText(matchCount, count);
            }
        }
        finally { rebuildingHosts = false; }
        Paint();
    }

    private void SelectionChanged()
    {
        if (rebuildingHosts) return;
        if (snapshot is { } contents && directory is { } state)
        {
            if (SelectedRow is { } row && Ready && !Busy && !loading && !HasUnknown)
            {
                if (state.SelectedHost != row.Host.Name)
                {
                    bool hadReveal = state.RevealedHost != null;
                    state.Select(contents, row);
                    if (hadReveal)
                    {
                        DismissReveal();
                        ShowRows();
                    }
                }
            }
            else
            {
                // A group heading is a control, not a connection target.
                rebuildingHosts = true;
                try
                {
                    hosts.SelectedItem = hosts.Items.OfType<HostItem>()
                        .FirstOrDefault(item => item.Row.Host.Name == state.SelectedHost);
                }
                finally { rebuildingHosts = false; }
            }
        }
        Paint();
    }

    private HostItem HostRow(string service, RegisteredConnectionRow row, HostAttribute[] fields)
    {
        var line = $"「{service}」 · {row}";
        var attributes = HostAttributes.Display(row.Host, fields);
        var item = Id(new HostItem(row)
        {
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Content = new TextBlock
            {
                Text = attributes.Length == 0 ? line : $"{line}\n{attributes}",
                TextWrapping = TextWrapping.Wrap
            }
        }, "Host-" + row.Host.Name);
        AutomationProperties.SetName(item, attributes.Length == 0 ? line : $"{line} · {attributes}");
        return item;
    }

    private ListViewItem GroupHeader(RegisteredDirectoryState state, RegisteredDirectoryGroup group)
    {
        var toggle = Button($"{(group.Expanded ? "▾" : "▸")}  {group.Title}（{group.Rows.Length}）", "Group-" + group.Id);
        toggle.Tag = group.Id;
        toggle.HorizontalAlignment = HorizontalAlignment.Stretch;
        toggle.HorizontalContentAlignment = HorizontalAlignment.Left;
        toggle.IsEnabled = !state.IsFiltering;
        var action = state.IsFiltering ? "筛选期间已展开" : group.Expanded ? "收起分组" : "展开分组";
        AutomationProperties.SetName(toggle, $"{action} · {group.Title} · {group.Rows.Length} 台");
        toggle.Click += (_, _) =>
        {
            if (!CanEditDirectory(state) || state.IsFiltering) return;
            bool changed = group.Expanded ? state.Preferences.FoldedGroups.Add(group.Id) :
                state.Preferences.FoldedGroups.Remove(group.Id);
            if (group.Rows.Any(row => row.Host.Name == state.RevealedHost)) DismissReveal();
            if (changed) SaveDirectory();
            ShowRows();
            hosts.Items.OfType<ListViewItem>().Select(item => item.Content).OfType<Button>()
                .FirstOrDefault(button => Equals(button.Tag, group.Id))?.Focus(FocusState.Programmatic);
        };
        return new ListViewItem
        {
            Content = toggle,
            IsTabStop = false,
            HorizontalContentAlignment = HorizontalAlignment.Stretch
        };
    }

    private bool CanEditDirectory(RegisteredDirectoryState state) =>
        Ready && !Busy && !loading && directory == state;

    private void ClearDirectoryFilters()
    {
        if (directory is not { } state || !CanEditDirectory(state)) return;
        state.ClearFilters();
        DismissReveal();
        changingDirectory = true;
        try { search.Text = state.Query; }
        finally { changingDirectory = false; }
        ShowRows();
        search.Focus(FocusState.Programmatic);
    }

    private void ShowFilters()
    {
        if (directory is not { } state || !CanEditDirectory(state) || snapshot is not { } contents) return;
        var fields = new StackPanel { Spacing = 4 };
        var visibleHosts = contents.Rows.Select(row => row.Host).ToArray();
        foreach (var field in HostAttributes.All)
        {
            string id = "Filter-" + FieldId(field);
            var choices = new StackPanel { Spacing = 1 };
            foreach (var value in state.Filter.Options(field, visibleHosts))
            {
                var choice = Id(new CheckBox { Content = value ?? "未设置", IsChecked = state.Filter.Contains(field, value) },
                    id + "-" + (value == null ? "unset" : "value-" + value));
                void ApplyChoice(object sender, RoutedEventArgs args)
                {
                    bool enabled = choice.IsChecked == true;
                    if (!CanEditDirectory(state) || state.Filter.Contains(field, value) == enabled) return;
                    state.Filter.Set(field, value, enabled);
                    DismissReveal();
                    ShowRows();
                }
                choice.Checked += ApplyChoice;
                choice.Unchecked += ApplyChoice;
                choices.Children.Add(choice);
            }
            if (choices.Children.Count == 0) choices.Children.Add(new TextBlock { Text = "没有可选值" });
            fields.Children.Add(Id(new Expander { Header = field.Title(), Content = choices,
                HorizontalAlignment = HorizontalAlignment.Stretch }, id));
        }
        new Flyout { Content = new ScrollViewer { Width = 260, MaxHeight = 335, Content = fields } }.ShowAt(filter);
    }

    private void ShowDisplayFields()
    {
        if (directory is not { } state || !CanEditDirectory(state)) return;
        var menu = new MenuFlyout();
        foreach (var field in HostAttributes.All)
        {
            var option = Id(new ToggleMenuFlyoutItem { Text = field.Title(),
                IsChecked = state.Preferences.DisplayFields.Contains(field) }, "Display-" + FieldId(field));
            option.Click += (_, _) =>
            {
                if (!CanEditDirectory(state)) return;
                if (option.IsChecked) state.Preferences.DisplayFields.Add(field);
                else state.Preferences.DisplayFields.Remove(field);
                SaveDirectory();
                ShowRows();
            };
            menu.Items.Add(option);
        }
        menu.ShowAt(display);
    }

    private static string FieldId(HostAttribute field) => field.ToString().ToLowerInvariant();
    private void SaveDirectory() => preferencesUnsaved = !directoryStore.Save();

    private void Paint()
    {
        if (closed) return;
        bool idle = !Busy && !loading;
        bool canWrite = idle && !HasUnknown && Ready && snapshot!.Binding.CanControl;
        var row = SelectedRow;
        services.IsEnabled = idle && !HasUnknown && services.Items.Count > 0;
        refreshServices.IsEnabled = idle && !HasUnknown;
        refresh.IsEnabled = idle && alias != null;
        hosts.IsEnabled = search.IsEnabled = sort.IsEnabled = filter.IsEnabled = display.IsEnabled =
            clearFilters.IsEnabled = idle && Ready;
        int active = directory?.Filter.ActiveCount ?? 0, fields = directory?.Preferences.DisplayFields.Count ?? 0;
        filter.Content = active == 0 ? "筛选" : $"筛选（{active}）";
        display.Content = fields == 0 ? "显示字段" : $"显示字段（{fields}）";
        clearFilters.Visibility = Ready && directory?.IsFiltering == true ? Visibility.Visible : Visibility.Collapsed;
        bool revealing = Ready && directory?.RevealedHost != null;
        restoreDirectory.Visibility = revealing ? Visibility.Visible : Visibility.Collapsed;
        returnOrigin.Visibility = revealing && returnToOrigin != null ? Visibility.Visible : Visibility.Collapsed;
        restoreDirectory.IsEnabled = returnOrigin.IsEnabled = idle && !HasUnknown;
        connect.IsEnabled = canWrite && row?.Allows(RegisteredConnectionAction.Connect) == true;
        disconnect.IsEnabled = canWrite && row?.Allows(RegisteredConnectionAction.Disconnect) == true;
        reconnect.IsEnabled = canWrite && row?.Allows(RegisteredConnectionAction.Reconnect) == true;
        review.Visibility = HasUnknown ? Visibility.Visible : Visibility.Collapsed;
        review.IsEnabled = idle && Ready && reviewed;
        close.IsEnabled = !Busy;
        PaintHostActions();
        terminalNotice.Visibility = string.IsNullOrEmpty(terminalNotice.Text) ? Visibility.Collapsed : Visibility.Visible;
        SetText(detail, Ready ? (row?.Detail ?? (directory?.SelectedHost is { } selected
            ? $"所选主机「{selected}」已隐藏。" : "")) : "");
    }

    private async Task<bool> Confirm(string title, string message, string primary)
    {
        if (closed || prompt != null || root.XamlRoot == null) return false;
        var dialog = Id(new ContentDialog { XamlRoot = root.XamlRoot, Title = title,
            Content = Id(new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, MaxWidth = 560 }, "ConfirmTarget"),
            PrimaryButtonText = primary, CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close }, "Confirm");
        prompt = dialog;
        Paint();
        try { return await dialog.ShowThemedAsync() == ContentDialogResult.Primary; }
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

    private static ActionRow Bar(params UIElement[] controls) => ActionRow.Create(controls);

    private void AddRow(FrameworkElement element, bool fill = false)
    {
        Grid.SetRow(element, root.RowDefinitions.Count);
        root.RowDefinitions.Add(new RowDefinition { Height = fill ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        root.Children.Add(element);
    }
}
