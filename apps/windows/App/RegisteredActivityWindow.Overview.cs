using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

internal sealed partial class RegisteredActivityWindow
{
    private enum ActivityView { Overview, Activity, Topology }
    private ActivityView view = ActivityView.Activity;
    private readonly Grid eventPanel = new() { RowSpacing = 7 };
    private readonly Grid topologyPanel = new() { RowSpacing = 7 };
    private readonly Grid legacySummary = new() { RowSpacing = 7 };
    private readonly ScrollViewer overviewPanel = Id(new ScrollViewer(), "Overview");
    private readonly TextBlock overviewStatus = Text("OverviewStatus");
    private readonly Button overviewRefresh = Button("刷新概览", "OverviewRefresh");
    private readonly Dictionary<ActivityView, ToggleButton> viewTabs = [];
    private readonly Dictionary<string, (TextBlock Value, TextBlock Detail, TextBlock Scope, Button Link)> overviewCards = [];
    private MonitorRead<RegisteredCredentialSummary>? overviewCredential;

    private FrameworkElement ViewBar()
    {
        var tabs = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foreach (var (page, title) in new[] {
            (ActivityView.Activity, "实时活动"), (ActivityView.Overview, "服务概览"), (ActivityView.Topology, "连接拓扑") })
        {
            var tab = Id(new ToggleButton { Content = title }, $"{page}Tab");
            tab.Checked += (_, _) => { if (view != page) ShowView(page); };
            tab.Click += (_, _) => { if (view == page) tab.IsChecked = true; };
            viewTabs.Add(page, tab);
            tabs.Children.Add(tab);
        }
        return tabs;
    }

    private void ShowView(ActivityView next)
    {
        if (next != view)
        {
            navigationRevision++;
            result.Text = "";
        }
        view = next;
        foreach (var tab in viewTabs) tab.Value.IsChecked = tab.Key == next;
        eventPanel.Visibility = legacySummary.Visibility = next == ActivityView.Activity ? Visibility.Visible : Visibility.Collapsed;
        topologyPanel.Visibility = next == ActivityView.Overview ? Visibility.Collapsed : Visibility.Visible;
        Grid.SetColumn(topologyPanel, next == ActivityView.Topology ? 0 : 1);
        Grid.SetColumnSpan(topologyPanel, next == ActivityView.Topology ? 2 : 1);
        overviewPanel.Visibility = next == ActivityView.Overview ? Visibility.Visible : Visibility.Collapsed;
        SetTopologyMode(next == ActivityView.Topology);
        PaintOverview();
        if (next == ActivityView.Overview && snapshot?.Overview == null && selection is { } current)
            QueueActivityRefresh(current);
        PaintControls();
    }

    private FrameworkElement OverviewPanel()
    {
        var dashboard = new Grid { RowSpacing = 10 };
        var cards = new Grid { RowSpacing = 10, ColumnSpacing = 10, Padding = new Thickness(0, 0, 6, 6) };
        cards.ColumnDefinitions.Add(new ColumnDefinition());
        cards.ColumnDefinitions.Add(new ColumnDefinition());
        int index = 0;
        foreach (var card in RegisteredOverviewModel.Build(null, null, "", ""))
        {
            var value = Text($"OverviewValue-{card.Action}");
            value.FontSize = 21;
            value.FontWeight = FontWeights.SemiBold;
            var detail = Text($"OverviewDetail-{card.Action}");
            var scope = Text($"OverviewScope-{card.Action}");
            scope.FontSize = 12;
            var link = Button(card.Link, $"OverviewAction-{card.Action}");
            link.Click += async (_, _) =>
            {
                if (card.Action == "topology") ShowView(ActivityView.Topology);
                else await Navigate(card.Action, null);
            };
            var content = new Grid { RowSpacing = 7 };
            AddRow(content, new TextBlock { Text = card.Title, FontWeight = FontWeights.SemiBold });
            AddRow(content, value);
            AddRow(content, detail, fill: true);
            AddRow(content, scope);
            AddRow(content, link);
            var border = Id(new Border
            {
                Padding = new Thickness(12), CornerRadius = new CornerRadius(7),
                BorderThickness = new Thickness(1), Child = content,
                Background = (Brush)Application.Current.Resources["CardBackgroundFillColorDefaultBrush"],
                BorderBrush = (Brush)Application.Current.Resources["CardStrokeColorDefaultBrush"]
            }, $"OverviewCard-{card.Action}");
            if (index % 2 == 0) cards.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            Grid.SetRow(border, index / 2);
            Grid.SetColumn(border, index % 2);
            cards.Children.Add(border);
            overviewCards.Add(card.Action, (value, detail, scope, link));
            index++;
        }
        overviewRefresh.Click += (_, _) => RequestActivityRefresh();
        AutomationProperties.SetLiveSetting(overviewStatus, AutomationLiveSetting.Polite);
        AddRow(dashboard, Bar(overviewStatus, overviewRefresh));
        AddRow(dashboard, cards);
        overviewPanel.Content = dashboard;
        return overviewPanel;
    }

    private void PaintOverview()
    {
        if (view != ActivityView.Overview) return;
        overviewStatus.Text = snapshot is { } data
            ? $"登记服务「{data.Binding.Target.Alias}」 · {data.ReadAt:yyyy-MM-dd HH:mm:ss}"
            : status.Text;
        foreach (var card in RegisteredOverviewModel.Build(snapshot, overviewCredential, status.Text, eventStatus.Text))
        {
            var control = overviewCards[card.Action];
            control.Value.Text = card.Value;
            control.Detail.Text = card.Detail;
            control.Scope.Text = card.Scope;
            control.Scope.Visibility = card.Scope.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            control.Link.IsEnabled = card.Enabled && !locating && !manualRefresh &&
                (card.Action == "topology" || owner.RegisteredSettingsSource == selection?.Source);
        }
    }

    private static void QueueActivityRefresh(Selection current)
    {
        if (current.Refresh.CurrentCount == 0) current.Refresh.Release();
    }

    private void RequestActivityRefresh()
    {
        if (selection is not { } current || !Owns(current) || manualRefresh) return;
        navigationRevision++;
        manualRefresh = true;
        result.Text = "正在刷新登记服务…";
        QueueActivityRefresh(current);
        PaintControls();
        PaintOverview();
    }

    private async Task Navigate(string action, TopologyId? node)
    {
        if (locating || manualRefresh || selection is not { } current || !Owns(current) ||
            owner.RegisteredSettingsSource != current.Source || snapshot is not { } displayed ||
            RegisteredOverviewNavigation.Capture(displayed, action, node, overviewCredential?.Value != null) is not { } target)
            return;
        var source = current.Source;
        var bound = displayed.Binding.Target;
        var revision = ++navigationRevision;
        locating = true;
        result.Text = "正在核对登记服务与目标…";
        PaintControls();
        PaintOverview();
        bool SameSelection() => Owns(current) && navigationRevision == revision;
        bool Current() => SameSelection() && owner.RegisteredSettingsSource == source &&
            target.Matches(snapshot, overviewCredential?.Value != null);
        try
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(current.Stop.Token);
            deadline.CancelAfter(TimeSpan.FromSeconds(25));
            // The terminal owner captures the matching pane before its first await.
            // It verifies the current broker, registry and SSH route before mounting.
            bool confirmed = action is "terminal" or "focus" ||
                await source.ConfirmRegisteredOverviewNavigation(target, deadline.Token);
            if (!SameSelection()) return;
            if (!Current() || !confirmed)
            {
                result.Text = "登记服务或所选目标已变化，请刷新后重新选择。";
                return;
            }
            string? failure;
            if (action == "locate" && node is { } hostId &&
                displayed.Connections.Find(hostId.Key) is { } row)
            {
                failure = await locate(source, bound.Alias, bound.Registry.Revision, bound.Local.InstanceId!.Value,
                    bound.Peer.InstanceId!.Value, row.Host, Current);
            }
            else failure = await owner.NavigateRegisteredOverview(displayed, action, node, Current);
            if (SameSelection()) result.Text = failure ?? (Current() ? "已打开所选登记服务目标。" : "所选目标已变化。");
        }
        catch (Exception error)
        {
            if (SameSelection()) result.Text = DaemonClient.MonitorFailure(error).Message();
        }
        finally
        {
            if (Owns(current))
            {
                locating = false;
                PaintControls();
                PaintOverview();
            }
        }
    }
}
