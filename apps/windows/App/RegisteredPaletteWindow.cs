using System;
using System.IO;
using System.Linq;
using System.Text.Json;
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

internal sealed partial class RegisteredPaletteWindow : Window
{
    private readonly MainWindow owner;
    private readonly Func<RegisteredConnectionBinding, string, string, Task<string?>> navigate;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Grid root = new() { Padding = new Thickness(16) };
    private readonly ScrollViewer paletteViewport;
    private readonly Grid palette = new() { RowSpacing = 10 };
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", PlaceholderText = "请选择登记服务", MinWidth = 210 }, "Service");
    private readonly Button refresh = Button("刷新登记", "RefreshServices");
    private readonly TextBox input = Id(new TextBox { Header = "主机与 MCP 工具", PlaceholderText = "搜索主机或工具，输入 > 仅查工具" }, "Query");
    private readonly ListView results = Id(new ListView { SelectionMode = ListViewSelectionMode.Single }, "Results");
    private readonly TextBlock status = Message("Status");
    private readonly TextBlock detail = Message("Detail");
    private readonly Button open = Button("打开操作", "Open");
    private readonly Button back = Button("返回工具列表", "Back");
    private RegisteredPaletteOperation? operation;
    private RegisteredPaletteScope? scope;
    private DaemonClient? source;
    private ContentDialog? dialog;
    private bool busy, selecting, closed, force;

    internal bool Busy => busy || dialog != null || operation?.Busy == true;
    internal bool HasUnknown => operation?.HasUnknown == true;
    internal bool HasDraft => operation?.HasDraft == true;

    internal bool NavigationCurrent(RegisteredConnectionBinding binding) =>
        !closed && source != null && source == owner.RegisteredSettingsSource &&
        scope?.Binding.SameTarget(binding) == true &&
        string.Equals(services.SelectedItem as string, binding.Alias, StringComparison.Ordinal);

    internal bool NavigationRouteCurrent(RegisteredConnectionBinding binding, string host, ExpectedExecRoute route)
    {
        if (!NavigationCurrent(binding) || scope is not { } selected) return false;
        try { return RegisteredConnectionOperation.SameRoute(selected.Route(host), route); }
        catch (InvalidDataException) { return false; }
    }

    internal Task<string?> NavigateFiles(RegisteredConnectionBinding binding, string tool, string host, string path)
    {
        if (tool is not ("ssh_sftp_ls" or "ssh_sftp_upload" or "ssh_sftp_download") || !NavigationCurrent(binding))
            return Task.FromResult<string?>("登记服务或文件来源已变化，请重新定位。");
        return navigate(binding, tool, JsonSerializer.Serialize(new { host, path }));
    }

    internal RegisteredPaletteWindow(MainWindow owner,
        Func<RegisteredConnectionBinding, string, string, Task<string?>> navigate)
    {
        this.owner = owner;
        this.navigate = navigate;
        Title = "登记服务 MCP 操作 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(area.Width, 880), Math.Min(area.Height, 750)));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 510;
            presenter.PreferredMinimumHeight = 410;
        }

        var sourceBar = UiTheme.SourceBar(services, refresh);
        var top = new StackPanel { Spacing = 6 };
        top.Children.Add(sourceBar);
        top.Children.Add(input);
        top.Children.Add(status);
        BindHostActions();
        top.Children.Add(hostPanel);
        var actions = new Grid { ColumnSpacing = 8 };
        actions.ColumnDefinitions.Add(new());
        actions.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        actions.Children.Add(detail);
        Grid.SetColumn(open, 1);
        actions.Children.Add(open);
        Add(top);
        Add(results, expand: true);
        Add(actions);
        UiTheme.CompactInfo(status, 2);
        UiTheme.CompactInfo(detail, 2);
        UiTheme.CompactInfo(hostReason, 2);
        AutomationProperties.SetName(services, "登记服务");
        AutomationProperties.SetName(input, "主机与 MCP 工具");
        AutomationProperties.SetName(hostRows, "匹配的登记主机");
        paletteViewport = UiTheme.ToolViewport(palette, _ => 0);
        // Bound both lists. Long notices may grow the form, never consume the tools row.
        void ReserveTools() => palette.MinHeight = top.ActualHeight + actions.ActualHeight + 86;
        top.SizeChanged += (_, _) => ReserveTools();
        actions.SizeChanged += (_, _) => ReserveTools();
        root.SizeChanged += (_, args) =>
        {
            bool small = args.NewSize.Height < 570;
            root.Padding = new Thickness(small ? 9 : 16);
            palette.RowSpacing = small ? 6 : 10;
            sourceBar.Padding = small ? new Thickness(8, 4, 8, 4) : new Thickness(12, 9, 12, 11);
            services.Header = small ? null : "登记服务";
            input.Header = small ? null : "主机与 MCP 工具";
            hostRows.Header = small ? null : "匹配的登记主机";
            hostRows.MaxHeight = small ? Math.Clamp(args.NewSize.Height - 319, 50, 110) : 136;
        };
        root.Children.Add(paletteViewport);
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [open], quiet: [back, refresh]);
        UiTheme.ToolStatus(status);
        UiTheme.ToolLists(results);

        services.SelectionChanged += async (_, _) =>
        {
            if (selecting || Busy || closed) return;
            if (services.SelectedItem is string alias) await Load(alias);
        };
        refresh.Click += async (_, _) => ShowStatus(await OpenAsync());
        input.TextChanged += (_, _) => ShowResults();
        input.KeyDown += async (_, args) =>
        {
            if (args.Key != VirtualKey.Enter || !open.IsEnabled) return;
            args.Handled = true;
            ShowStatus(await Choose());
        };
        results.SelectionChanged += (_, _) => Paint();
        results.DoubleTapped += async (_, _) => ShowStatus(await Choose());
        open.Click += async (_, _) => ShowStatus(await Choose());
        back.Click += async (_, _) =>
        {
            if (Busy || HasUnknown || !await ConfirmDraft()) return;
            ShowPalette();
        };
        AppWindow.Closing += async (_, args) =>
        {
            if (force) return;
            if (!Busy && !HasUnknown && !HasDraft) return;
            args.Cancel = true;
            if (!Busy && !HasUnknown && await ConfirmDraft()) ForceClose();
        };
        Closed += (_, _) =>
        {
            closed = true;
            lifetime.Cancel();
            lifetime.Dispose();
        };
        ShowResults();

        void Add(FrameworkElement element, bool expand = false)
        {
            Grid.SetRow(element, palette.RowDefinitions.Count);
            palette.RowDefinitions.Add(new RowDefinition { Height = expand ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
            palette.Children.Add(element);
        }
    }

    internal void ForceClose()
    {
        if (closed) return;
        force = true;
        operation?.HideDialog();
        dialog?.Hide();
        Close();
    }

    internal async Task<string?> OpenAsync()
    {
        if (closed || Busy || HasDraft || HasUnknown) return "面板正在处理操作或保留草稿。";
        string? alias = services.SelectedItem as string;
        if (alias != null)
        {
            await Load(alias);
            return null;
        }
        await ReadRegistry();
        return null;
    }

    internal async Task<string?> OpenAsync(RegisteredConnectionBinding binding, string query)
    {
        if (closed || Busy || HasDraft || HasUnknown) return "命令面板有操作、草稿或待核对结果。";
        if (!await Load(binding.Alias, binding)) return status.Text;
        input.Text = query;
        Activate();
        return null;
    }

    internal Task<string?> OpenOperationAsync(RegisteredConnectionBinding binding, string tool, string raw,
        ExpectedExecRoute? expectedRoute, Func<bool> current) => OpenOperationAsync(binding, tool, raw, expectedRoute, current, null);

    internal async Task<string?> OpenOperationAsync(RegisteredConnectionBinding binding, string tool, string raw,
        ExpectedExecRoute? expectedRoute, Func<bool> current, ForwardRule? expectedRule)
    {
        if (closed || Busy || HasDraft || HasUnknown) return "命令面板有操作、草稿或待核对结果。";
        if (!current() || owner.RegisteredSettingsSource is not { } broker)
            return Failure(new DaemonInstanceChangedException());

        busy = true;
        Paint();
        try
        {
            var target = RegisteredPaletteModel.OperationTarget(tool, raw);
            if (tool == "ssh_exec" && expectedRoute == null) throw new DaemonInstanceChangedException();
            if (tool == "ssh_forward_control")
            {
                if (expectedRule == null || expectedRule.Id.ToString("D") != target.Object || expectedRoute == null)
                    throw new DaemonInstanceChangedException();
                target = target with { Host = expectedRule.Host };
            }
            var entry = RegisteredPaletteModel.Tools.Single(item => item.Name == tool);
            using var timeout = Deadline(55);
            var selected = await broker.BindRegisteredPalette(binding.Alias, timeout.Token, binding);
            RequireOrigin();
            if (selected.Refusal(entry) is { } refusal) return refusal;
            if (target.Host != null)
            {
                var route = selected.Route(target.Host);
                if (expectedRoute != null && !RegisteredConnectionOperation.SameRoute(expectedRoute, route))
                    throw new DaemonInstanceChangedException();
            }
            else if (expectedRoute != null) throw new DaemonInstanceChangedException();

            var candidate = new RegisteredPaletteOperation(this, broker, selected, entry, target,
                lifetime.Token, RequireOrigin, expectedRule);
            await candidate.LoadInitial(timeout.Token);
            RequireOrigin();

            source = broker;
            scope = selected;
            PresentRegistry(selected.Binding.Registry, selected.Binding.Alias);
            status.Text = selected.Binding.Label;
            input.Text = ">" + tool;
            ShowOperation(candidate);
            Activate();
            return null;

            void RequireOrigin()
            {
                if (closed || owner.RegisteredSettingsSource != broker || !current())
                    throw new DaemonInstanceChangedException();
            }
        }
        catch (Exception error) { return Failure(error); }
        finally { busy = false; Paint(); }
    }

    private async Task ReadRegistry()
    {
        if (owner.RegisteredSettingsSource is not { } broker)
        {
            status.Text = "等待本机 daemon，之后请刷新登记。";
            return;
        }
        busy = true;
        Paint();
        try
        {
            using var timeout = Deadline(15);
            var registry = await DaemonClient.ReadMonitorRegistry(timeout.Token);
            if (closed || owner.RegisteredSettingsSource != broker) throw new DaemonInstanceChangedException();
            PresentRegistry(registry, null);
            scope = null;
            source = broker;
            status.Text = registry.Entries.Length == 0 ? "暂无登记服务。" : "请选择登记服务。";
        }
        catch (Exception error) { status.Text = Failure(error); }
        finally { busy = false; Paint(); }
    }

    private async Task<bool> Load(string alias, RegisteredConnectionBinding? expected = null)
    {
        if (closed || Busy || HasUnknown || HasDraft) return false;
        if (owner.RegisteredSettingsSource is not { } broker)
        {
            status.Text = "本机 daemon 尚未连接。";
            return false;
        }
        source = broker;
        scope = null;
        FindHosts();
        busy = true;
        status.Text = $"正在核对登记服务「{alias}」…";
        Paint();
        try
        {
            using var timeout = Deadline(35);
            var loaded = await broker.BindRegisteredPalette(alias, timeout.Token, expected);
            RequireBroker(broker);
            PresentRegistry(loaded.Binding.Registry, alias);
            scope = loaded;
            FindHosts();
            ShowPalette();
            status.Text = loaded.Binding.Label;
            return true;
        }
        catch (Exception error)
        {
            status.Text = Failure(error);
            return false;
        }
        finally { busy = false; Paint(); }
    }

    private void PresentRegistry(MonitorRegistry directory, string? alias)
    {
        selecting = true;
        services.ItemsSource = directory.Entries.Select(item => item.Alias).ToArray();
        services.SelectedItem = alias;
        selecting = false;
    }

    private void ShowResults()
    {
        var query = RegisteredPaletteModel.Parse(input.Text);
        FindHosts();
        results.ItemsSource = RegisteredPaletteModel.Filter(query).ToArray();
        results.SelectedIndex = results.Items.Count == 0 ? -1 : 0;
        Paint();
    }

    private async Task<string?> Choose()
    {
        if (closed || Busy || HasUnknown || HasDraft || results.SelectedItem is not RegisteredPaletteTool tool) return null;
        var query = RegisteredPaletteModel.Parse(input.Text);
        string raw = query.Tool == tool ? query.Raw : "";
        if (tool.Surface == RegisteredPaletteSurface.Protocol)
        {
            return tool.Name == "ssh_load_tools"
                ? "工具组加载属于当前 MCP 客户端会话。客户端使用 ssh_load_tools 更新本次会话的可见工具组。"
                : "订阅游标属于当前 MCP 客户端会话。客户端使用 ssh_events_subscribe 更新订阅及游标。";
        }
        if (scope is not { } selected || source is not { } broker) return "请选择登记服务。";
        if (!NavigationCurrent(selected.Binding)) return "登记服务已变化，请刷新。";
        if (selected.Refusal(tool) is { } refused) return refused;
        if (!RegisteredPaletteModel.TryTarget(tool, raw, selected.Binding.Alias, selected.Hosts.Select(x => x.Name),
            out var target, out var error)) return error;

        busy = true;
        Paint();
        try
        {
            using var timeout = Deadline(55);
            var current = await broker.BindRegisteredPalette(selected.Binding.Alias, timeout.Token, selected.Binding);
            Recheck(current, selected, tool, target.Host, broker);
            if (tool.Surface is RegisteredPaletteSurface.Connections or RegisteredPaletteSurface.Team or RegisteredPaletteSurface.Sync)
                return await navigate(selected.Binding, tool.Name, raw);

            var candidate = new RegisteredPaletteOperation(this, broker, selected, tool, target, lifetime.Token);
            await candidate.LoadInitial(timeout.Token);
            RequireBroker(broker);

            ShowOperation(candidate);
            return null;
        }
        catch (Exception failure) { return Failure(failure); }
        finally { busy = false; Paint(); }
    }

    private void ShowOperation(RegisteredPaletteOperation candidate)
    {
        var content = new Grid { RowSpacing = 12 };
        content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        content.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        if (back.Parent is Grid parent) parent.Children.Remove(back);
        content.Children.Add(back);
        Grid.SetRow(candidate.View, 1);
        content.Children.Add(candidate.View);
        root.Children.Clear();
        root.Children.Add(content);
        operation = candidate;
    }

    internal void Recheck(RegisteredPaletteScope current, RegisteredPaletteScope previous, RegisteredPaletteTool tool,
        string? host, DaemonClient broker)
    {
        RequireBroker(broker);
        if (!previous.SameBoundary(current) || current.Refusal(tool) != null ||
            host != null && !RegisteredConnectionOperation.SameRoute(previous.Route(host), current.Route(host)))
            throw new DaemonInstanceChangedException();
    }

    internal void RequireBroker(DaemonClient broker)
    {
        RequireOwnerBroker(broker);
        if (source != broker) throw new DaemonInstanceChangedException();
    }

    internal void RequireOwnerBroker(DaemonClient broker)
    {
        if (closed || owner.RegisteredSettingsSource != broker) throw new DaemonInstanceChangedException();
    }

    private async Task<bool> ConfirmDraft()
    {
        if (!HasDraft) return true;
        var prompt = new ContentDialog
        {
            Title = "舍弃此操作的草稿？",
            Content = "已预填或修改的操作仍保留在当前登记服务表单。",
            PrimaryButtonText = "舍弃草稿", CloseButtonText = "继续编辑",
            DefaultButton = ContentDialogButton.Close, XamlRoot = root.XamlRoot
        };
        dialog = prompt;
        try { return await prompt.ShowThemedAsync() == ContentDialogResult.Primary; }
        finally { dialog = null; }
    }

    private void ShowPalette()
    {
        // Keep a single Back button, but detach it from the form being retired.
        // WinUI does not release that parent when just removing the outer grid.
        if (back.Parent is Grid previous) previous.Children.Remove(back);
        operation = null;
        root.Children.Clear();
        root.Children.Add(paletteViewport);
        Paint();
    }

    private void ShowStatus(string? message)
    {
        if (!closed && message != null) status.Text = message;
    }

    internal void OperationStateChanged() => Paint();

    private void Paint()
    {
        if (closed) return;
        services.IsEnabled = !Busy;
        refresh.IsEnabled = !Busy;
        input.IsEnabled = !Busy;
        results.IsEnabled = !Busy;
        var tool = results.SelectedItem as RegisteredPaletteTool;
        detail.Text = tool == null ? "没有匹配的工具。" : $"{tool.Label} · {tool.Group}" +
            (scope?.Refusal(tool) is { } refusal ? $" · {refusal}" : "");
        open.IsEnabled = !Busy && tool != null && (tool.Surface == RegisteredPaletteSurface.Protocol ||
            scope != null && scope.Refusal(tool) == null);
        back.IsEnabled = !Busy && !HasUnknown;
        PaintHostActions();
    }

    private CancellationTokenSource Deadline(int seconds)
    {
        var value = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        value.CancelAfter(TimeSpan.FromSeconds(seconds));
        return value;
    }

    internal static string Failure(Exception error) => error switch
    {
        DaemonInstanceChangedException => "本机 daemon、登记版本、所选服务或目标路由已变化。请重新打开操作。",
        MonitorReadException monitor => monitor.Issue.Message(),
        OperationCanceledException => "请求已取消或超过等待时间。",
        _ => error.Message
    };

    internal static T Id<T>(T element, string suffix) where T : DependencyObject
    {
        AutomationProperties.SetAutomationId(element, "RegisteredPalette" + suffix);
        return element;
    }

    internal static Button Button(string title, string id) => Id(new Button { Content = title }, id);
    internal static TextBlock Message(string id)
    {
        var text = Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, id);
        AutomationProperties.SetLiveSetting(text, AutomationLiveSetting.Polite);
        return text;
    }

    internal static ActionRow Bar(params UIElement[] controls) => ActionRow.Create(controls);
}
