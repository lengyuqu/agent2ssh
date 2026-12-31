using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed class RegisteredTunnelsWindow : Window
{
    private const string Stale = "原定位的登记服务或规则已变化，请返回拓扑重新选择。";
    private sealed record Filter(string? Alias)
    {
        public override string ToString() => Alias ?? "全部主机";
    }
    private readonly MainWindow owner;
    private readonly CancellationTokenSource lifetime = new();
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", MinWidth = 204,
        PlaceholderText = "选择登记服务" }, "SourcePicker");
    private readonly Button reload = Button("刷新登记列表", "RefreshServices");
    private readonly FrameworkElement picker;
    private MonitorRegistry? registry;
    private DaemonClient? registrySource;
    private readonly TextBlock service = Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, "Service");
    private readonly TextBlock status = Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, "Status");
    private readonly ComboBox host = Id(new ComboBox { Header = "按隧道所属主机筛选", MinWidth = 210 }, "Host");
    private readonly ListView rules = Id(new ListView { SelectionMode = ListViewSelectionMode.Single }, "List");
    private readonly Button clear = Button("恢复原筛选", "ClearScope");
    private readonly Button locate = Button("定位所属主机", "LocateHost");
    private readonly Button refresh = Button("刷新规则", "Refresh");
    private readonly Button control = Button("查看规则操作…", "Control");
    private readonly Dictionary<string, string?> filters = new(StringComparer.Ordinal);
    private RegisteredActivitySnapshot? view;
    private RegisteredTunnelScope? pinned;
    private bool updating, closed, stale;
    internal bool Busy { get; private set; }
    private ForwardRule? Selected => (rules.SelectedItem as ListViewItem)?.Tag as ForwardRule;

    internal RegisteredTunnelsWindow(MainWindow owner)
    {
        this.owner = owner;
        Title = "登记服务隧道 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(840, area.Width), Math.Min(590, area.Height)));
        var root = new Grid { Padding = new Thickness(18), RowSpacing = 12 };
        void Row(FrameworkElement element, bool fill = false)
        {
            Grid.SetRow(element, root.RowDefinitions.Count);
            root.RowDefinitions.Add(new() { Height = fill ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
            root.Children.Add(element);
        }
        picker = UiTheme.SourceBar(services, reload);
        picker.Visibility = Visibility.Collapsed;
        Row(picker);
        Row(UiTheme.SourceDetails(service));
        Row(Bar(host, clear, refresh));
        Row(status);
        Row(rules, true);
        var dismiss = Button("关闭", "Close");
        var frame = new Grid();
        frame.RowDefinitions.Add(new());
        frame.RowDefinitions.Add(new() { Height = GridLength.Auto });
        var footer = Bar(locate, control, dismiss);
        footer.Margin = new Thickness(18, 4, 18, 12);
        Grid.SetRow(footer, 1);
        UiTheme.CompactInfo(status, 2);
        frame.Children.Add(UiTheme.ToolViewport(root, width => width < 515 ? 490 : 310));
        frame.Children.Add(footer);
        Content = frame;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [control], quiet: [clear, dismiss]);
        UiTheme.ToolStatus(status, service);
        UiTheme.ToolLists(rules);

        PaintActions();
        services.SelectionChanged += async (_, _) =>
        {
            if (!updating && !Busy && services.SelectedItem is string alias)
                await LoadDirect(alias);
        };
        reload.Click += async (_, _) => await LoadDirect(null);
        host.SelectionChanged += (_, _) =>
        {
            if (updating || Busy || pinned != null || view == null || host.SelectedItem is not Filter selected) return;
            filters[view.Binding.Target.Alias] = selected.Alias;
            PaintRows(Selected);
        };
        rules.SelectionChanged += (_, _) => PaintActions();
        clear.Click += async (_, _) => await Read(true);
        refresh.Click += async (_, _) => await Read(false);
        locate.Click += async (_, _) => await Navigate(false);
        control.Click += async (_, _) => await Navigate(true);
        dismiss.Click += (_, _) => Close();
        Closed += (_, _) => { closed = true; lifetime.Cancel(); lifetime.Dispose(); };
    }

    internal void OpenDirect()
    {
        Activate();
        // A topology-scoped window stays pinned until the operator explicitly changes it.
        if (Busy || picker.Visibility == Visibility.Visible || view != null) return;
        picker.Visibility = Visibility.Visible;
        _ = LoadDirect(null);
    }

    private async Task LoadDirect(string? alias)
    {
        if (closed || Busy) return;
        Busy = true;
        view = null;
        pinned = null;
        stale = false;
        service.Text = "";
        host.ItemsSource = null;
        rules.Items.Clear();
        var source = owner.RegisteredSettingsSource;
        PaintActions();
        try
        {
            if (source == null) { status.Text = "本机服务未连接，连接后请刷新服务。"; return; }
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            deadline.CancelAfter(TimeSpan.FromSeconds(75));
            if (alias == null)
            {
                registrySource = null;
                registry = null;
                services.ItemsSource = null;
                status.Text = "正在读取登记服务…";
                var fresh = await DaemonClient.ReadMonitorRegistry(deadline.Token);
                if (closed) return;
                if (source != owner.RegisteredSettingsSource) throw new DaemonInstanceChangedException();
                registrySource = source;
                registry = fresh;
                var choices = fresh.Entries.Select(entry => entry.Alias).ToArray();
                services.ItemsSource = choices;
                services.SelectedIndex = choices.Length == 1 ? 0 : -1;
                if (choices.Length != 1)
                {
                    status.Text = choices.Length == 0 ? "暂无登记服务，请在服务工作台添加后刷新。" : "请选择登记服务查看隧道。";
                    return;
                }
                alias = choices[0];
            }
            if (registry == null || registrySource != source) throw new DaemonInstanceChangedException();
            status.Text = $"正在读取「{alias}」的隧道…";
            var snapshot = await source.OpenRegisteredActivity(alias, registry, deadline.Token);
            if (closed) return;
            if (source != owner.RegisteredSettingsSource || services.SelectedItem as string != alias ||
                snapshot.Binding.Target.Alias != alias) throw new DaemonInstanceChangedException();
            if (snapshot.ForwardRead.Value == null)
            {
                status.Text = $"无法读取「{alias}」的隧道规则，请核对服务权限后刷新。";
                return;
            }
            view = snapshot;
            PaintRows(null);
        }
        catch (Exception error)
        {
            if (!closed) status.Text = error is DaemonInstanceChangedException
                ? "服务来源已变化，请刷新服务后重新选择。" : DaemonClient.MonitorFailure(error).Message();
        }
        finally { Busy = false; PaintActions(); }
    }

    internal string? Present(RegisteredActivitySnapshot live, RegisteredTunnelScope? scope)
    {
        if (closed || Busy) return "隧道窗口正在核对操作，请稍后重试。";
        if (live.ForwardRead.Value == null) return "无法读取该登记服务的隧道规则。";
        if (scope != null && !scope.StillMatches(live.Binding.Target, live.ForwardRead.Value, live.Rules)) return Stale;
        var previous = view?.Binding.Target.SameTarget(live.Binding.Target) == true ? Selected : null;
        picker.Visibility = Visibility.Collapsed;
        view = live;
        pinned = scope;
        stale = false;
        PaintRows(scope == null ? previous : scope.Rules.Length == 1 ? scope.Rules[0] : null);
        Activate();
        return null;
    }

    private void PaintRows(ForwardRule? selected)
    {
        if (view is not { } snapshot) return;
        var binding = snapshot.Binding.Target;
        service.Text = binding.Label;
        var saved = filters.GetValueOrDefault(binding.Alias);
        var filter = pinned == null ? saved : null;
        var choices = snapshot.Connections.Rows.Select(r => r.Host.Name).Order(StringComparer.Ordinal)
            .Select(alias => new Filter(alias)).Prepend(new Filter(null)).ToArray();
        // Losing a filtered host must not silently reveal another service's rows.
        if (filter != null && !choices.Any(c => c.Alias == filter)) choices = choices.Append(new Filter(filter)).ToArray();
        updating = true;
        try
        {
            host.ItemsSource = choices;
            host.SelectedItem = choices.Single(c => c.Alias == filter);
            rules.Items.Clear();
            var visible = TunnelFilterModel.Visible(pinned?.Rules ?? snapshot.Rules, filter);
            foreach (var rule in visible)
            {
                var states = snapshot.Stats?.Where(s => s.Id == rule.Id && s.Host == rule.Host).ToArray();
                var state = states is [var one] ? one.State : "状态未知";
                var item = Id(new ListViewItem { Tag = rule, Content = new TextBlock
                {
                    Text = $"{rule.Name ?? rule.Host} · {state}\n{rule.Detail}\n{rule.Id:D}", TextWrapping = TextWrapping.Wrap
                } }, $"Rule-{rule.Id:D}");
                AutomationProperties.SetName(item, $"{rule.Name} {rule.Detail} {state} {rule.Id:D}");
                rules.Items.Add(item);
                if (rule == selected) rules.SelectedItem = item;
            }
            if (rules.SelectedItem != null) rules.ScrollIntoView(rules.SelectedItem);
            status.Text = pinned == null ? snapshot.Rules.Length == 0
                ? $"「{binding.Alias}」暂无隧道规则。"
                : $"显示 {visible.Length} / {snapshot.Rules.Length} 条隧道" :
                $"已按拓扑定位 {visible.Length} 条规则 · 原筛选：{saved ?? "全部主机"}";
        }
        finally { updating = false; PaintActions(); }
    }

    private async Task<RegisteredActivitySnapshot> Check(RegisteredActivitySnapshot previous, bool release)
    {
        if (owner.RegisteredSettingsSource is not { } source) throw new DaemonInstanceChangedException();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        deadline.CancelAfter(TimeSpan.FromSeconds(75));
        var fresh = await source.RefreshRegisteredActivity(previous.Binding, deadline.Token);
        if (closed || owner.RegisteredSettingsSource != source || !ReferenceEquals(previous, view) ||
            fresh.ForwardRead.Value == null || !previous.Binding.Target.SameTarget(fresh.Binding.Target) ||
            !release && pinned != null && !pinned.StillMatches(fresh.Binding.Target, fresh.ForwardRead.Value, fresh.Rules))
            throw new DaemonInstanceChangedException();
        return fresh;
    }

    private async Task Read(bool release)
    {
        if (closed || Busy || view is not { } previous) return;
        var selected = Selected;
        Busy = true;
        PaintActions();
        try
        {
            view = await Check(previous, release);
            if (release) pinned = null;
            stale = false;
            PaintRows(selected);
        }
        catch (Exception error) { Reject(error); }
        finally { Busy = false; PaintActions(); }
    }

    private async Task Navigate(bool toControl)
    {
        if (closed || Busy || stale || view is not { } previous || Selected is not { } selected) return;
        Busy = true;
        PaintActions();
        try
        {
            var fresh = await Check(previous, false);
            if (fresh.Rules.Count(r => r.Id == selected.Id) != 1 || !fresh.Rules.Contains(selected) ||
                !RegisteredOverviewRoute.SameHost(previous.Connections, fresh.Connections, selected.Host))
                throw new DaemonInstanceChangedException();
            bool Current() => !closed && !stale && ReferenceEquals(view, previous) && Selected == selected;
            var error = await owner.OpenRegisteredRule(this, fresh, selected, toControl, Current);
            if (Current()) status.Text = error ?? $"已定位「{selected.Host}」· {selected.Id:D}";
        }
        catch (Exception error) { Reject(error); }
        finally { Busy = false; PaintActions(); }
    }

    private void Reject(Exception error)
    {
        if (closed) return;
        stale = true;
        status.Text = error is DaemonInstanceChangedException
            ? picker.Visibility == Visibility.Visible ? "登记来源已变化，请刷新登记列表后重新选择。" : Stale
            : DaemonClient.MonitorFailure(error).Message();
        rules.Items.Clear();
    }

    private void PaintActions()
    {
        if (closed || updating) return;
        clear.Visibility = pinned == null ? Visibility.Collapsed : Visibility.Visible;
        reload.IsEnabled = !Busy;
        services.IsEnabled = !Busy && registrySource == owner.RegisteredBroker && services.Items.Count > 0;
        clear.IsEnabled = refresh.IsEnabled = !Busy && view != null;
        host.IsEnabled = !Busy && view != null && pinned == null && !stale;
        rules.IsEnabled = !Busy && view != null && !stale;
        locate.IsEnabled = control.IsEnabled = !Busy && !stale && Selected != null;
    }

    private static T Id<T>(T item, string id) where T : DependencyObject
    {
        AutomationProperties.SetAutomationId(item, "RegisteredTunnels" + id);
        return item;
    }
    private static Button Button(string text, string id) => Id(new Button { Content = text }, id);
    private static ActionRow Bar(params UIElement[] controls) => ActionRow.Create(controls);
}
