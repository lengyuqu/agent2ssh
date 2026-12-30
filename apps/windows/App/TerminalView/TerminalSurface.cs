using System;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Agent2SSHNative;

internal sealed class TerminalSurface : Grid, IDisposable
{
    internal static readonly Thickness SingleMargin = new(22, 16, 20, 10);
    internal readonly Grid Header = new() { Visibility = Visibility.Collapsed };
    internal readonly Grid Surface = new() { Margin = SingleMargin, Background = new SolidColorBrush(Colors.Transparent) };
    internal readonly CanvasControl Preview = new();
    internal readonly Canvas InputLayer = new() { IsHitTestVisible = false };
    internal readonly Canvas Gutter = new()
    {
        Width = 20, HorizontalAlignment = HorizontalAlignment.Left, IsHitTestVisible = true,
        Background = new SolidColorBrush(Colors.Transparent), Visibility = Visibility.Collapsed
    };
    internal readonly ScrollBar History = new()
    {
        HorizontalAlignment = HorizontalAlignment.Right,
        Width = 14,
        Orientation = Orientation.Vertical,
        IndicatorMode = ScrollingIndicatorMode.MouseIndicator,
        SmallChange = 1
    };
    internal readonly TextBlock Error = new()
    {
        Margin = new Thickness(24), TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true,
        Foreground = new SolidColorBrush(Color.FromArgb(255, 255, 161, 139)), Visibility = Visibility.Collapsed
    };
    internal readonly InfoBar CredentialNotice = new()
    {
        HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Bottom,
        IsIconVisible = false, MaxWidth = 400, Margin = new Thickness(18, 6, 28, 6)
    };
    internal readonly Button Select = new() { HorizontalAlignment = HorizontalAlignment.Stretch };
    internal readonly TextBlock SelectLabel = new() { TextTrimming = TextTrimming.CharacterEllipsis };
    internal readonly Button Close = new() { Content = "×" };
    internal readonly Border ActiveOutline = new()
    {
        BorderThickness = new Thickness(1), IsHitTestVisible = false, Visibility = Visibility.Collapsed
    };
    internal readonly Renderer Renderer = new();
    internal VtFrame? Frame;

    internal TerminalSurface()
    {
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition());
        Header.ColumnDefinitions.Add(new ColumnDefinition());
        Header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Select.Background = Close.Background = new SolidColorBrush(Colors.Transparent);
        Select.HorizontalContentAlignment = HorizontalAlignment.Left;
        Select.MinWidth = 0;
        Select.Content = SelectLabel;
        AutomationProperties.SetName(Close, "关闭窗格");
        SetColumn(Close, 1);
        Header.Children.Add(Select);
        Header.Children.Add(Close);
        AutomationProperties.SetName(Preview, "终端画面");
        Surface.Children.Add(Preview);
        Surface.Children.Add(InputLayer);
        SetRow(Surface, 1);
        SetRow(Gutter, 1);
        SetRow(History, 1);
        SetRow(Error, 1);
        SetRow(CredentialNotice, 1);
        AutomationProperties.SetAutomationId(CredentialNotice, "TerminalCredentialNotice");
        AutomationProperties.SetLiveSetting(CredentialNotice, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        Children.Add(Header);
        Children.Add(Surface);
        Children.Add(Gutter);
        Children.Add(History);
        Children.Add(Error);
        Children.Add(CredentialNotice);
        SetRowSpan(ActiveOutline, 2);
        Children.Add(ActiveOutline);
    }

    internal void ShowError(string? message)
    {
        Error.Text = message ?? "";
        Error.Visibility = message == null ? Visibility.Collapsed : Visibility.Visible;
        Preview.Visibility = message == null ? Visibility.Visible : Visibility.Collapsed;
    }

    public void Dispose()
    {
        Frame = null;
        Renderer.Dispose();
        Preview.RemoveFromVisualTree();
    }
}
