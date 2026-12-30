using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace Agent2SSHNative;

/// <summary>Wrap tool actions in reading order without reparenting focused controls.</summary>
public sealed partial class ActionRow : Panel
{
    internal static ActionRow Create(params UIElement[] elements)
    {
        var row = new ActionRow();
        foreach (var child in elements) row.Children.Add(child);
        return row;
    }

    protected override Size MeasureOverride(Size size)
    {
        foreach (var child in Children) child.Measure(new Size(size.Width, double.PositiveInfinity));
        return Layout(size.Width, arrange: false);
    }

    protected override Size ArrangeOverride(Size size)
    {
        Layout(size.Width, arrange: true);
        return size;
    }

    private Size Layout(double width, bool arrange)
    {
        const double spacing = 8;
        double x = 0, y = 0, rowHeight = 0, usedWidth = 0;
        int start = 0;
        void ArrangeLine(int end)
        {
            double left = 0;
            for (int i = start; i < end; i++)
            {
                var child = Children[i];
                if (child.Visibility == Visibility.Collapsed) continue;
                double childWidth = Math.Min(width, child.DesiredSize.Width);
                child.Arrange(new Rect(left, y, childWidth, rowHeight));
                left += childWidth + spacing;
            }
        }
        for (int i = 0; i < Children.Count; i++)
        {
            var child = Children[i];
            if (child.Visibility == Visibility.Collapsed) continue;
            var size = child.DesiredSize;
            double childWidth = Math.Min(width, size.Width);
            if (x > 0 && x + childWidth > width)
            {
                if (arrange) ArrangeLine(i);
                start = i;
                x = 0;
                y += rowHeight + spacing;
                rowHeight = 0;
            }
            usedWidth = Math.Max(usedWidth, x + childWidth);
            x += childWidth + spacing;
            rowHeight = Math.Max(rowHeight, size.Height);
        }
        if (arrange) ArrangeLine(Children.Count);
        return new Size(usedWidth, y + rowHeight);
    }
}
