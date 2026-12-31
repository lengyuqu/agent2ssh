using System;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed partial class RegisteredManagementWindow : Window
{
    private readonly MainWindow owner;
    private readonly Func<RegisteredConnectionBinding, string, string, Task<string?>> navigate;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Grid root = new() { Padding = new Thickness(16), RowSpacing = 10 };
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", MinWidth = 235,
        PlaceholderText = "明确选择登记服务" }, "Service");
    private readonly ComboBox hosts = Id(new ComboBox { Header = "关联 SSH 主机", MinWidth = 220,
        PlaceholderText = "选择主机" }, "Hosts");
    private readonly TextBox filePath = Id(new TextBox { Header = "对端文件路径", Text = ".", MinWidth = 215 }, "FilePath");
    private readonly TextBox paletteQuery = Id(new TextBox { Header = "操作搜索", MinWidth = 215 }, "PaletteQuery");
    private readonly TextBlock sourceText = Message("Source");
    private readonly TextBlock status = Message("Status");
    private readonly TextBlock result = Message("Result");
    private readonly MenuFlyout groupMenu = new();
    private readonly StackPanel tools = new() { Spacing = 6 };
    private readonly StackPanel pane = new() { Spacing = 9 };
    private readonly ContentControl toolControls = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly ContentControl pageControls = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly Button refreshServices = Button("刷新服务", "RefreshServices");
    private readonly Button refresh = Button("刷新当前页", "RefreshPage");
    private readonly Button readback = Button("回查原服务", "Readback");
    private readonly Button acknowledge = Button("确认已核对…", "Acknowledge");
    private readonly Button close = Button("关闭", "Close");
    private readonly (Button Button, string Tool)[] routes =
    [
        (Button("代理", "Proxies"), "proxies"),
        (Button("密钥", "Keys"), "keys"),
        (Button("终端录制", "Recordings"), "recordings"),
        (Button("凭据状态", "Credentials"), "credentials"),
        (Button("SSH 交互提示", "Prompts"), "prompts"),
        (Button("团队配置", "Team"), "team"),
        (Button("内置模板", "Templates"), "templates"),
        (Button("SSH 同步", "Sync"), "sync"),
        (Button("远程 Doctor", "Doctor"), "ssh_doctor"),
        (Button("配置快照", "Snapshots"), "snapshots"),
        (Button("隧道", "Tunnels"), "tunnels"),
        (Button("容器", "Containers"), "containers"),
        (Button("审批策略", "Policies"), "policies"),
        (Button("常驻 Shell", "Resident"), "resident"),
        (Button("一次性执行", "LocalExec"), "local_exec"),
        (Button("服务活动", "Activity"), "activity"),
        (Button("连接", "Connections"), "connections"),
        (Button("旧版 WebDAV 设置", "WebDav"), "webdav"),
        (Button("WebDAV V2…", "WebDavV2"), "webdav-v2"),
        (Button("WebDAV 立即同步…", "WebDavPush"), "webdav-push"),
    ];
    private readonly Button proxyForHost = Button("定位该主机的代理", "ProxyForHost");
    private readonly Button files = Button("打开该主机的文件", "Files");
    private readonly Button palette = Button("查找操作…", "Palette");
    private DaemonClient? broker;
    private RegisteredManagementBinding? current;
    private string? alias;
    private string section = "management";
    private Pending? pending;
    private ContentDialog? dialog;
    private bool busy, painting, closed, forceClose, prepareWebDav;

    private sealed record Pending(DaemonClient Source, RegisteredConnectionBinding Binding, string Caption,
        string Subject, Func<RegisteredManagementBinding, CancellationToken, Task<string>> Observe);

    internal bool Busy => busy || dialog != null;
    internal bool HasUnknown => pending != null;
    internal bool HasDraft => WebDavEdited || (section == "local_exec" && execCommand.Text.Length != 0);

    internal RegisteredManagementWindow(MainWindow owner,
        Func<RegisteredConnectionBinding, string, string, Task<string?>> navigate)
    {
        this.owner = owner;
        this.navigate = navigate;
        Title = "登记服务管理 · Agent2SSH";
        AppWindow.ResizeClient(new SizeInt32(900, 740));
        var jump = Button("跳转分组 ▾", "JumpGroup");
        jump.Flyout = groupMenu;
        var sourceBar = UiTheme.SourceBar(services, refreshServices, jump);
        Row(root, sourceBar);
        AutomationProperties.SetName(services, "登记服务");
        root.SizeChanged += (_, args) =>
        {
            bool small = args.NewSize.Height < 600;
            root.Padding = new Thickness(small ? 10 : 16);
            root.RowSpacing = small ? 5 : 10;
            services.Header = small ? null : "登记服务";
            sourceBar.Padding = small ? new Thickness(8, 4, 8, 4) : new Thickness(12, 9, 12, 11);
        };
        result.Visibility = Visibility.Collapsed;
        result.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) =>
            result.Visibility = string.IsNullOrEmpty(result.Text) ? Visibility.Collapsed : Visibility.Visible);
        Row(root, UiTheme.SourceDetails(sourceText));
        Row(root, status);
        Row(root, result);
        Row(root, new ScrollViewer { Content = BuildBody(), VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
            new GridLength(1, GridUnitType.Star));
        Row(root, Bar(refresh, readback, acknowledge, close));
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [palette, davSave], quiet: [refreshServices, close], danger: [davRestore, davLatest]);
        UiTheme.ToolStatus(status, sourceText);

        foreach (var (button, tool) in routes)
            button.Click += async (_, _) => await OpenSelected(tool, tool == "connections" ? HostArguments() : "");
        proxyForHost.Click += async (_, _) => await OpenSelected("proxies", HostArguments());
        files.Click += async (_, _) => await OpenSelected("ssh_sftp_ls", HostArguments(filePath.Text));
        palette.Click += async (_, _) => await OpenSelected("palette", paletteQuery.Text);
        refreshServices.Click += async (_, _) => await Run(ListServices);
        refresh.Click += async (_, _) => await Run(RefreshPage);
        readback.Click += async (_, _) => await Run(ReadPending);
        acknowledge.Click += async (_, _) => await Acknowledge();
        close.Click += async (_, _) => await CloseWindow();
        hosts.SelectionChanged += (_, _) => Paint();
        services.SelectionChanged += async (_, _) =>
        {
            if (painting || closed || services.SelectedItem is not string selected || selected == alias) return;
            if (Busy || HasUnknown || HasDraft)
            {
                SelectAlias();
                return;
            }
            await Run(async () =>
            {
                ClearSection();
                alias = selected;
                broker = null;
                current = null;
                sourceText.Text = "";
                status.Text = "正在核对登记服务…";
                var source = owner.RegisteredSettingsSource ?? throw new DaemonInstanceChangedException();
                var target = await Bind(source, selected);
                SetCurrent(source, target);
                status.Text = "已核对登记服务。";
                if (prepareWebDav)
                {
                    prepareWebDav = false;
                    await Route(target, "webdav", "");
                }
            });
        };
        root.Loaded += async (_, _) => await Run(ListServices);
        AppWindow.Closing += async (_, args) =>
        {
            if (forceClose || !Busy && !HasUnknown && !HasDraft) return;
            args.Cancel = true;
            await CloseWindow();
        };
        Closed += (_, _) => { closed = true; lifetime.Cancel(); lifetime.Dispose(); };
        status.Text = "请选择登记服务。";
        Paint();
    }

    private StackPanel BuildBody()
    {
        static string Category(string tool) => tool switch
        {
            "connections" or "proxies" or "keys" or "credentials" or "prompts" or "tunnels" => "连接与凭据",
            "team" or "templates" or "sync" or "snapshots" or "webdav" or "webdav-push" => "配置与同步",
            "containers" or "policies" or "resident" or "local_exec" => "执行与审批",
            _ => "活动与诊断"
        };
        var groups = new Grid { ColumnSpacing = 10, RowSpacing = 8 };
        foreach (var group in routes.GroupBy(route => Category(route.Tool)))
        {
            var sectionBody = new StackPanel { Spacing = 4 };
            var title = UiTheme.SettingsSectionTitle(group.Key);
            title.Margin = new Thickness(0);
            sectionBody.Children.Add(title);
            var row = new ActionRow();
            foreach (var (button, _) in group)
            {
                button.MinWidth = 87;
                button.Padding = new Thickness(7, 3, 7, 3);
                row.Children.Add(button);
            }
            sectionBody.Children.Add(row);
            groups.Children.Add(sectionBody);
            var entry = new MenuFlyoutItem { Text = group.Key };
            entry.Click += (_, _) => sectionBody.StartBringIntoView(new BringIntoViewOptions
                { VerticalAlignmentRatio = 0, AnimationDesired = false });
            groupMenu.Items.Add(entry);
        }
        void ArrangeGroups(double width)
        {
            int count = width < 600 ? 1 : 2;
            if (groups.ColumnDefinitions.Count == count) return;
            groups.ColumnDefinitions.Clear();
            groups.RowDefinitions.Clear();
            for (int i = 0; i < count; i++) groups.ColumnDefinitions.Add(new());
            for (int i = 0; i < groups.Children.Count; i++)
            {
                if (i % count == 0) groups.RowDefinitions.Add(new() { Height = GridLength.Auto });
                var child = (FrameworkElement)groups.Children[i];
                Grid.SetColumn(child, i % count);
                Grid.SetRow(child, i / count);
            }
        }
        ArrangeGroups(800);
        groups.SizeChanged += (_, args) => ArrangeGroups(args.NewSize.Width);
        tools.Children.Add(groups);
        tools.Children.Add(Bar(hosts, filePath));
        tools.Children.Add(Bar(proxyForHost, files));
        tools.Children.Add(Bar(paletteQuery, palette));
        var body = new StackPanel { Spacing = 16 };
        toolControls.Content = tools;
        pageControls.Content = pane;
        body.Children.Add(toolControls);
        body.Children.Add(pageControls);
        return body;
    }

    internal bool NavigationCurrent(RegisteredConnectionBinding binding) =>
        !closed && !HasUnknown && owner.RegisteredSettingsSource is { } source && broker == source &&
        services.SelectedItem as string == binding.Alias && current?.Connection.SameTarget(binding) == true;

    internal async void PrepareWebDav()
    {
        if (closed) return;
        Activate();
        if (Busy || HasUnknown || HasDraft) return;
        if (current == null)
        {
            prepareWebDav = true;
            status.Text = "请选择要使用 WebDAV 的登记服务。";
            return;
        }
        await OpenSelected("webdav", "");
    }

    internal void ForceClose()
    {
        if (closed) return;
        forceClose = true;
        dialog?.Hide();
        Close();
    }

    internal async Task<string?> OpenAsync(RegisteredConnectionBinding binding, string tool, string arguments)
    {
        if (closed || Busy || HasUnknown) return "登记服务管理窗口有操作进行中或结果待核对。";
        if (HasDraft) return WebDavEdited ? WebDavModel.DraftNotice : "请先处理一次性执行草稿。";
        Activate();
        return await Run(async () =>
        {
            var source = owner.RegisteredSettingsSource ?? throw new DaemonInstanceChangedException();
            var target = await Bind(source, binding.Alias, binding);
            SetCurrent(source, target);
            await Route(target, tool, arguments);
        });
    }

    private async Task OpenSelected(string tool, string arguments)
    {
        if (current is not { } selected || broker is not { } source || !NavigationCurrent(selected.Connection)) return;
        if (HasDraft)
        {
            status.Text = WebDavEdited ? WebDavModel.DraftNotice : "请先提交命令或清空一次性执行草稿。";
            return;
        }
        await Run(async () =>
        {
            var target = await Bind(source, selected.Connection.Alias, selected.Connection);
            SetCurrent(source, target);
            await Route(target, tool, arguments);
        });
    }

    private async Task Route(RegisteredManagementBinding target, string tool, string arguments)
    {
        if (target.RouteBlock(tool) is { } block) throw new InvalidOperationException(block);
        if (RegisteredManagementModel.Delegated(tool))
        {
            if (await navigate(target.Connection, tool, arguments) is { } error)
                throw new InvalidOperationException(error);
            if (NavigationCurrent(target.Connection)) status.Text = $"已定位登记服务「{target.Connection.Alias}」。";
            return;
        }
        if (tool == "webdav-v2")
        {
            await ShowRegisteredDataset(target);
            return;
        }
        var args = RegisteredManagementModel.Arguments(arguments);
        ClearSection();
        section = tool switch
        {
            "" or "management" => "management",
            "webdav" or "webdav-push" => "webdav",
            "resident" or "local_exec" or "proxies" or "policies" => tool,
            _ => throw new InvalidOperationException("此登记服务管理窗口不提供该操作。")
        };
        status.Text = "已核对登记服务。";
        await LoadSection(target, args);
        if (tool == "webdav-push") await ChangeWebDav(RegisteredWebDavAction.Push);
    }

    private async Task LoadSection(RegisteredManagementBinding target, JsonElement args = default)
    {
        switch (section)
        {
            case "webdav": await ShowWebDav(target); break;
            case "resident": await ShowResidents(target, RegisteredManagementModel.StringArgument(args, "id")); break;
            case "local_exec": await ShowExec(target, RegisteredManagementModel.StringArgument(args, "host"),
                RegisteredManagementModel.StringArgument(args, "command")); break;
            case "proxies": await ShowProxies(target, RegisteredManagementModel.StringArgument(args, "id"),
                RegisteredManagementModel.StringArgument(args, "host")); break;
            case "policies": await ShowPolicies(target); break;
        }
    }

    private async Task RefreshPage()
    {
        if (current is not { } target || broker is not { } source) return;
        if (HasDraft && !await Confirm("放弃草稿并刷新？", target.Label, "放弃并刷新", "DiscardDraft"))
            return;
        var fresh = await Bind(source, target.Connection.Alias, target.Connection);
        SetCurrent(source, fresh);
        ClearSection(keepSection: true);
        await LoadSection(fresh);
        status.Text = "已从原登记服务刷新。";
    }

    private async Task ListServices()
    {
        if (HasDraft || HasUnknown) return;
        var registry = await DaemonClient.ReadMonitorRegistry(lifetime.Token);
        if (closed) return;
        var options = registry.Entries.Select(item => item.Alias).Order(StringComparer.Ordinal).ToArray();
        if (alias != null && (!options.Contains(alias, StringComparer.Ordinal) ||
            current?.Connection.Registry.Revision != registry.Revision))
        {
            alias = null;
            current = null;
            broker = null;
            ClearSection();
            status.Text = "登记信息已变化，请重新选择服务。";
        }
        painting = true;
        services.ItemsSource = options;
        services.SelectedItem = alias;
        painting = false;
        if (options.Length == 0) status.Text = "本机没有可选的登记服务。";
    }

    private async Task<RegisteredManagementBinding> Bind(DaemonClient source, string selected,
        RegisteredConnectionBinding? expected = null, CancellationToken cancellation = default)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token, cancellation);
        timeout.CancelAfter(TimeSpan.FromSeconds(18));
        var target = await source.BindRegisteredManagement(selected, timeout.Token, expected);
        if (closed || owner.RegisteredSettingsSource != source) throw new DaemonInstanceChangedException();
        return target;
    }

    private void SetCurrent(DaemonClient source, RegisteredManagementBinding target)
    {
        var host = hosts.SelectedItem as string;
        if (current?.Connection.SameTarget(target.Connection) != true)
        {
            host = null;
            ClearSection();
        }
        broker = source;
        current = target;
        alias = target.Connection.Alias;
        SelectAlias();
        hosts.ItemsSource = target.Hosts.Where(item => !RegisteredManagementModel.LocalTarget(item.Name))
            .Select(item => item.Name).Order(StringComparer.Ordinal).ToArray();
        hosts.SelectedItem = host;
        sourceText.Text = $"{target.Label}\n对端实例 {target.Connection.Peer.InstanceId:D} · 本机登记代理 {target.Connection.Local.InstanceId:D}";
    }

    private void SelectAlias()
    {
        painting = true;
        if (alias is { } selected && (services.ItemsSource is not string[] list || !list.Contains(selected, StringComparer.Ordinal)))
            services.ItemsSource = current?.Connection.Registry.Entries.Select(item => item.Alias)
                .Order(StringComparer.Ordinal).ToArray();
        services.SelectedItem = alias;
        painting = false;
    }

    private string HostArguments(string? path = null) => hosts.SelectedItem is not string host ? "" :
        path == null ? JsonSerializer.Serialize(new { host }) : JsonSerializer.Serialize(new { host, path });

    private void ClearSection(bool keepSection = false)
    {
        if (!keepSection) section = "management";
        proxySelection = null;
        pane.Children.Clear();
        ClearWebDav();
        execCommand.Text = "";
        if (execCommand.Parent is Panel parent) parent.Children.Remove(execCommand);
        result.Text = "";
        if (current == null) sourceText.Text = "";
    }

    private async Task<string?> Run(Func<Task> work)
    {
        if (closed || Busy) return "登记服务管理窗口正在处理操作。";
        busy = true;
        Paint();
        try { await work(); return null; }
        catch (Exception error)
        {
            var notice = Describe(error);
            if (!closed) status.Text = notice;
            return notice;
        }
        finally { busy = false; if (!closed) Paint(); }
    }


    private async Task Write(string caption, string subject, string confirmId,
        Func<RegisteredManagementBinding, CancellationToken, Action, Task<string>> send,
        Func<RegisteredManagementBinding, CancellationToken, Task<string>> observe)
    {
        if (broker is not { } source || current is not { } target || !NavigationCurrent(target.Connection)) return;
        result.Text = "";
        if (!await Confirm(caption + "？", $"{target.Label}\n{subject}", caption, confirmId))
        {
            status.Text = "已取消。";
            return;
        }

        var binding = target.Connection;
        var receipt = new Pending(source, binding, caption, subject, observe);
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        budget.CancelAfter(TimeSpan.FromSeconds(140));
        int sent = 0;
        try
        {
            status.Text = $"正在核对并提交到 {target.Label}…";
            var fresh = await Bind(source, binding.Alias, binding, budget.Token);
            if (!NavigationCurrent(binding)) throw new DaemonInstanceChangedException();
            result.Text = await send(fresh, budget.Token, () =>
            {
                budget.Token.ThrowIfCancellationRequested();
                if (closed || owner.RegisteredSettingsSource != source) throw new DaemonInstanceChangedException();
                if (Interlocked.Exchange(ref sent, 1) != 0)
                    throw new InvalidOperationException("该操作已提交。");
            });
            status.Text = "已收到登记服务回执。";
        }
        catch (Exception error) when (Volatile.Read(ref sent) != 0 &&
            !RegisteredManagementModel.DefinitiveRefusal(error))
        {
            if (closed) return;
            pending = receipt;
            status.Text = $"{target.Label} · {caption}结果待核对。";
            await ReadPending();
        }
    }

    private async Task ReadPending()
    {
        if (pending is not { } saved) return;
        try
        {
            var target = await Bind(saved.Source, saved.Binding.Alias, saved.Binding);
            using var budget = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            budget.CancelAfter(TimeSpan.FromSeconds(14));
            result.Text = $"{saved.Caption}结果待核对。\n{saved.Subject}\n" + await saved.Observe(target, budget.Token);
        }
        catch (Exception)
        {
            if (!closed) result.Text = $"{saved.Caption}结果待核对。\n{saved.Subject}\n原实例暂不可回查。";
        }
    }

    private async Task Acknowledge()
    {
        if (Busy || pending is not { } saved) return;
        if (await Confirm("确认已核对？", $"{saved.Binding.Label}\n{saved.Caption}\n{saved.Subject}",
            "确认已核对", "AcknowledgeConfirm"))
        {
            pending = null;
            status.Text = "已标记人工核对。";
        }
        Paint();
    }

    private async Task CloseWindow()
    {
        if (closed || Busy) return;
        if (pending is { } saved && !await Confirm("结果待核对，关闭窗口？",
            $"{saved.Binding.Label}\n{saved.Caption}\n{saved.Subject}", "关闭窗口", "CloseConfirm")) return;
        if (HasDraft && !await Confirm("放弃草稿并关闭窗口？", sourceText.Text, "放弃并关闭", "CloseDraft")) return;
        ForceClose();
    }

    private async Task<bool> Confirm(string title, string content, string primary, string id)
    {
        if (closed || root.XamlRoot == null || dialog != null) return false;
        var prompt = Id(new ContentDialog
        {
            Title = title, Content = new ScrollViewer { MaxHeight = 380,
                Content = new TextBlock { Text = content, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true } },
            PrimaryButtonText = primary, CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close,
            XamlRoot = root.XamlRoot
        }, id);
        dialog = prompt;
        Paint();
        try { return await prompt.ShowThemedAsync() == ContentDialogResult.Primary && !closed; }
        finally { dialog = null; if (!closed) Paint(); }
    }

    private void Paint()
    {
        bool ready = !Busy && !HasUnknown;
        bool canNavigate = ready && current != null;
        services.IsEnabled = refreshServices.IsEnabled = ready && !HasDraft;
        toolControls.IsEnabled = canNavigate;
        refresh.IsEnabled = canNavigate;
        pageControls.IsEnabled = ready;
        readback.IsEnabled = acknowledge.IsEnabled = HasUnknown && !Busy;
        close.IsEnabled = !Busy;
        foreach (var (button, tool) in routes)
        {
            var reason = current?.RouteBlock(tool);
            button.IsEnabled = reason == null && canNavigate;
            ToolTipService.SetToolTip(button, reason);
        }
        files.IsEnabled = canNavigate && current?.Files == true && hosts.SelectedItem != null;
        proxyForHost.IsEnabled = canNavigate && current?.CanProxies == true &&
            current.Hosts.Any(host => host.Name == hosts.SelectedItem as string && !string.IsNullOrEmpty(host.ProxyId));
        PaintWebDav();
        PaintWorkflow();
    }

    private static string Describe(Exception error) => error switch
    {
        DaemonInstanceChangedException => RegisteredManagementModel.Stale,
        DaemonApiException { StatusCode: System.Net.HttpStatusCode.PreconditionFailed } => RegisteredManagementModel.Stale,
        MonitorReadException { Issue: MonitorIssue.Changed } => RegisteredManagementModel.Stale,
        MonitorReadException read => read.Issue.Message(),
        OperationCanceledException => "登记服务操作超时或已取消。",
        JsonException => "登记服务返回的数据或导航参数格式无效。",
        HttpRequestException http => $"登记服务操作失败（HTTP {(int?)http.StatusCode}）。",
        _ => error.Message
    };

    private static T Id<T>(T element, string name) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, "RegisteredManagement" + name);
        return element;
    }

    private static Button Button(string caption, string id) => Id(new Button { Content = caption }, id);
    private static TextBlock Message(string id)
    {
        var block = Id(new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }, id);
        AutomationProperties.SetLiveSetting(block, AutomationLiveSetting.Polite);
        return block;
    }

    private static ActionRow Bar(params UIElement[] controls) => ActionRow.Create(controls);

    private static void Row(Grid grid, FrameworkElement element, GridLength? height = null)
    {
        var row = grid.RowDefinitions.Count;
        grid.RowDefinitions.Add(new RowDefinition { Height = height ?? GridLength.Auto });
        Grid.SetRow(element, row);
        grid.Children.Add(element);
    }
}
