using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Agent2SSHNative;

internal sealed class OverviewCards : Grid
{
    private sealed record CardView(Border Frame, TextBlock State, TextBlock Value, TextBlock Detail, TextBlock Scope);

    private readonly Grid cards = new() { ColumnSpacing = 10, RowSpacing = 10 };
    private readonly CardView[] views;
    private readonly TextBlock status = Text("OverviewStatus");
    private readonly TextBlock timestamp = Text("OverviewSnapshotTime");
    private readonly Button topology;
    private int columns;

    internal OverviewCards(Action<OverviewKind> navigate, Action refresh, Action openTopology, Action openMonitor)
    {
        AutomationProperties.SetAutomationId(this, "OverviewView");
        AutomationProperties.SetName(this, "活动概览");
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        var refreshButton = ActionButton("OverviewRefresh", "刷新概览", refresh);
        topology = ActionButton("OverviewTopology", "连接拓扑", openTopology);
        topology.IsEnabled = false;
        var toolbar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        toolbar.Children.Add(refreshButton);
        toolbar.Children.Add(topology);
        toolbar.Children.Add(ActionButton("OverviewMonitor", "服务监控", openMonitor));
        Children.Add(toolbar);

        var body = new StackPanel { Spacing = 8, Margin = new Thickness(0, 8, 8, 8) };
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        body.Children.Add(status);
        body.Children.Add(timestamp);
        body.Children.Add(cards);
        var scroll = new ScrollViewer { Content = body, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        AutomationProperties.SetAutomationId(scroll, "OverviewScroll");
        SetRow(scroll, 1);
        Children.Add(scroll);

        views = [
            Card(OverviewKind.Hosts, "主机与连接", "查看主机", navigate),
            Card(OverviewKind.Approvals, "待审批事项", "查看待审批", navigate),
            Card(OverviewKind.Anomalies, "异常与失败", "查看审计", navigate),
            Card(OverviewKind.Executions, "最近执行与审计", "打开审计", navigate),
            Card(OverviewKind.Credentials, "凭据状态", "查看凭据", navigate),
            Card(OverviewKind.Daemon, "daemon 运行状态", "打开诊断", navigate)
        ];
        foreach (var view in views) cards.Children.Add(view.Frame);
        SetColumns(1);
        SizeChanged += (_, e) => SetColumns(e.NewSize.Width >= 830 ? 3 : e.NewSize.Width >= 500 ? 2 : 1);
    }

    internal void ShowSnapshot(OverviewInput input, bool topologyAvailable)
    {
        topology.IsEnabled = topologyAvailable;
        SetText(status, input.Online ? (input.Loading ? "本地 daemon 在线 · 正在刷新" : "本地 daemon 在线") : input.Discovering ? "正在核对本地 daemon…" :
            input.LastOnlineAt != null ? "本地 daemon 离线 · 显示最后快照" : "本地 daemon 离线 · 尚无有效快照");
        SetText(timestamp, input.LastOnlineAt is { } at ? $"快照时间 {OverviewModel.Time(at)}" : "");
        foreach (var card in OverviewModel.Build(input))
        {
            var view = views[(int)card.Kind];
            SetText(view.State, card.State switch
            {
                OverviewState.Loading => "加载中",
                OverviewState.Empty => "空",
                OverviewState.Unknown => "未知",
                OverviewState.Failed => "读取失败",
                OverviewState.Offline => "离线快照",
                _ => ""
            });
            SetText(view.Value, card.Value);
            SetText(view.Detail, card.Detail);
            SetText(view.Scope, card.Scope);
        }
    }

    private static void SetText(TextBlock element, string text)
    {
        if (element.Text != text) element.Text = text;
        element.Visibility = text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void SetColumns(int count)
    {
        if (columns == count) return;
        columns = count;
        cards.ColumnDefinitions.Clear();
        cards.RowDefinitions.Clear();
        for (int col = 0; col < count; col++) cards.ColumnDefinitions.Add(new ColumnDefinition());
        for (int row = 0; row < (views.Length + count - 1) / count; row++)
            cards.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        for (int index = 0; index < views.Length; index++)
        {
            SetColumn(views[index].Frame, index % count);
            SetRow(views[index].Frame, index / count);
        }
    }

    private static CardView Card(OverviewKind kind, string title, string action, Action<OverviewKind> navigate)
    {
        string id = $"Overview{kind}";
        var caption = Text(id + "Title");
        caption.Text = title;
        caption.Foreground = UiTheme.Text2Brush;
        caption.FontWeight = Microsoft.UI.Text.FontWeights.Medium;
        var state = Text(id + "State", 11);
        state.Foreground = UiTheme.Text3Brush;
        var value = Text(id + "Value", 22);
        value.Foreground = UiTheme.Text1Brush;
        value.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        var detail = Text(id + "Detail");
        detail.Foreground = UiTheme.Text2Brush;
        var scope = Text(id + "Scope", 11);
        scope.Foreground = UiTheme.Text3Brush;
        var header = new Grid { ColumnSpacing = 8 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.Children.Add(caption);
        state.VerticalAlignment = VerticalAlignment.Center;
        SetColumn(state, 1);
        header.Children.Add(state);
        var openButton = ActionButton(id + "Open", action, () => navigate(kind));
        openButton.Margin = new Thickness(0, 4, 0, 0);
        openButton.HorizontalAlignment = HorizontalAlignment.Left;
        var content = new StackPanel { Spacing = 6 };
        foreach (var element in new FrameworkElement[] { header, value, detail, scope, openButton })
            content.Children.Add(element);
        var frame = UiTheme.Card(content, new Thickness(14, 12, 14, 12));
        AutomationProperties.SetAutomationId(frame, id + "Card");
        return new(frame, state, value, detail, scope);
    }

    private static TextBlock Text(string id, int size = 13)
    {
        var element = new TextBlock { FontSize = size, TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetAutomationId(element, id);
        return element;
    }

    private static Button ActionButton(string id, string text, Action action)
    {
        var button = new Button { Content = text };
        AutomationProperties.SetAutomationId(button, id);
        button.Click += (_, _) => action();
        return button;
    }
}
