using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using Windows.UI;

namespace Agent2SSHNative;

internal sealed class RegisteredTopologyGraph
{
    private readonly Action<TopologyId> select;
    private readonly Canvas surface = new() { Background = new SolidColorBrush(Colors.Transparent) };
    private readonly ScrollViewer viewport = new()
    {
        HorizontalScrollMode = ScrollMode.Enabled, VerticalScrollMode = ScrollMode.Enabled,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        ZoomMode = ZoomMode.Enabled, MinZoomFactor = 0.15f, MaxZoomFactor = 2.5f, IsTabStop = true
    };
    private readonly Dictionary<TopologyId, ToggleButton> buttons = [];
    private TopologyGraph rendered = TopologyGraph.Empty;
    private TopologyLayout layout = TopologyModel.Layout(TopologyGraph.Empty);
    private bool followFit = true, paintingSelection;
    private TopologyId? selection;

    internal FrameworkElement View { get; }

    internal RegisteredTopologyGraph(Action<TopologyId> select)
    {
        this.select = select;
        AutomationProperties.SetAutomationId(viewport, "RegisteredActivityTopologyGraph");
        AutomationProperties.SetName(viewport, "登记服务拓扑关系图");
        viewport.Content = surface;
        viewport.SizeChanged += (_, _) => { if (followFit) Fit(); };
        surface.SizeChanged += (_, _) => { if (followFit) Fit(); };
        var legend = new TextBlock { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        foreach (var relation in Enum.GetValues<TopologyRelation>())
        {
            legend.Inlines.Add(new Run { Text = "→ ", Foreground = RelationBrush(relation) });
            legend.Inlines.Add(new Run { Text = TopologyModel.Title(relation) + "  " });
        }
        AutomationProperties.SetAutomationId(legend, "RegisteredActivityTopologyLegend");
        var panel = new Grid { RowSpacing = 5 };
        panel.RowDefinitions.Add(new RowDefinition());
        panel.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        panel.Children.Add(viewport);
        Grid.SetRow(legend, 1);
        panel.Children.Add(legend);
        View = panel;
    }

    internal void Render(TopologyGraph graph, TopologyId? selected)
    {
        if (rendered.Nodes.Length != graph.Nodes.Length || !rendered.Edges.SequenceEqual(graph.Edges) ||
            !rendered.Nodes.Zip(graph.Nodes).All(pair => pair.First.Id == pair.Second.Id &&
                pair.First.Display == pair.Second.Display && pair.First.Subtitle == pair.Second.Subtitle))
        {
            rendered = graph;
            layout = TopologyModel.Layout(graph);
            surface.Width = layout.Width;
            surface.Height = layout.Height;
            surface.Children.Clear();
            buttons.Clear();
            foreach (var edge in graph.Edges) DrawEdge(edge);
            foreach (var node in graph.Nodes) DrawNode(node);
            if (followFit) Fit();
        }
        AutomationProperties.SetHelpText(viewport, $"{graph.Nodes.Length} 个节点，{graph.Edges.Length} 条关系。可滚动、缩放或选择节点。");
        Select(selected);
    }

    internal void Select(TopologyId? selected)
    {
        selection = selected;
        paintingSelection = true;
        foreach (var pair in buttons) pair.Value.IsChecked = pair.Key == selected;
        paintingSelection = false;
    }

    private void DrawNode(TopologyNode node)
    {
        var label = new TextBlock { Text = node.Label, FontWeight = FontWeights.SemiBold,
            TextTrimming = TextTrimming.CharacterEllipsis };
        var detail = new TextBlock
        {
            Text = $"{TopologyModel.Title(node.Id.Kind)} · {TopologyModel.Title(node.State)}",
            FontSize = 11, TextTrimming = TextTrimming.CharacterEllipsis
        };
        var button = new ToggleButton
        {
            Content = new StackPanel { Spacing = 3, Children = { label, detail } },
            Width = TopologyModel.NodeWidth, Height = TopologyModel.NodeHeight, HorizontalContentAlignment = HorizontalAlignment.Stretch
        };
        AutomationProperties.SetAutomationId(button, $"RegisteredActivityTopologyGraphNode-{node.Id}");
        AutomationProperties.SetName(button, node.Display);
        ToolTipService.SetToolTip(button, $"{node.Display}\n{node.Subtitle}");
        var point = layout.Positions[node.Id];
        Canvas.SetLeft(button, point.X);
        Canvas.SetTop(button, point.Y);
        button.Checked += (_, _) =>
        {
            if (!paintingSelection && selection != node.Id) select(node.Id);
        };
        button.Click += (_, _) => { if (selection == node.Id) button.IsChecked = true; };
        buttons.Add(node.Id, button);
        surface.Children.Add(button);
    }

    private void DrawEdge(TopologyEdge edge)
    {
        var from = layout.Positions[edge.From];
        var to = layout.Positions[edge.To];
        const double right = TopologyModel.NodeWidth, center = TopologyModel.NodeHeight / 2;
        Point start, end;
        double lane;
        if (from.X == to.X)
        {
            start = new(from.X + right, from.Y + center - 9);
            end = new(to.X + right, to.Y + center + (edge.From == edge.To ? 12 : 6));
            lane = from.X + right + (from.Y <= to.Y ? 23 : 36);
        }
        else
        {
            bool towardsRight = from.X < to.X;
            start = new(from.X + (towardsRight ? right : 0), from.Y + center);
            end = new(to.X + (towardsRight ? 0 : right), to.Y + center);
            lane = towardsRight ? Math.Max(start.X + 23, end.X - 36) : Math.Min(start.X - 23, end.X + 36);
        }
        var brush = RelationBrush(edge.Relation);
        var line = new Polyline
        {
            Stroke = brush, StrokeThickness = 1.7, IsHitTestVisible = false,
            Points = new PointCollection { start, new(lane, start.Y), new(lane, end.Y), end }
        };
        if (edge.Relation is TopologyRelation.Jump or TopologyRelation.TunnelVia)
            line.StrokeDashArray = new DoubleCollection { 4, 2 };
        surface.Children.Add(line);
        double tail = end.X + (lane < end.X ? -8 : 8);
        surface.Children.Add(new Polygon
        {
            Fill = brush, IsHitTestVisible = false,
            Points = new PointCollection { end, new(tail, end.Y - 4), new(tail, end.Y + 4) }
        });
    }

    private static SolidColorBrush RelationBrush(TopologyRelation relation) => new(relation switch
    {
        TopologyRelation.Manages => Color.FromArgb(255, 116, 130, 148),
        TopologyRelation.Jump => Color.FromArgb(255, 57, 144, 231),
        TopologyRelation.Proxy => Color.FromArgb(255, 172, 104, 213),
        TopologyRelation.OwnsTunnel => Color.FromArgb(255, 40, 153, 123),
        TopologyRelation.TunnelVia => Color.FromArgb(255, 209, 124, 35),
        _ => Color.FromArgb(255, 70, 155, 157)
    });

    internal void Fit()
    {
        followFit = true;
        if (viewport.ActualWidth <= 0 || viewport.ActualHeight <= 0) return;
        var zoom = (float)Math.Clamp(Math.Min(viewport.ActualWidth / layout.Width,
            viewport.ActualHeight / layout.Height), viewport.MinZoomFactor, 1);
        viewport.ChangeView(0, 0, zoom, true);
    }

    internal void ZoomBy(float multiplier)
    {
        followFit = false;
        var zoom = Math.Clamp(viewport.ZoomFactor * multiplier, viewport.MinZoomFactor, viewport.MaxZoomFactor);
        viewport.ChangeView(null, null, zoom, true);
    }
}
