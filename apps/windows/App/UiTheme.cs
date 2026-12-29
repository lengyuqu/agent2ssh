using System;
using Microsoft.UI;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Agent2SSHNative;

/// <summary>
/// Shared Midnight Ops design tokens and native Windows 11 chrome helpers for C#-built UI.
/// Mirrors the resources declared in App.xaml so code-behind views stay visually consistent.
/// </summary>
internal static class UiTheme
{
    internal static readonly Color Canvas0 = Color.FromArgb(0xFF, 0x09, 0x0D, 0x15);
    internal static readonly Color Canvas1 = Color.FromArgb(0xD9, 0x0D, 0x12, 0x1C);
    internal static readonly Color Canvas2 = Color.FromArgb(0x0D, 0xFF, 0xFF, 0xFF);
    internal static readonly Color Canvas3 = Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF);
    internal static readonly Color Line = Color.FromArgb(0x12, 0xFF, 0xFF, 0xFF);
    internal static readonly Color Edge = Color.FromArgb(0x1B, 0xFF, 0xFF, 0xFF);
    internal static readonly Color EdgeStrong = Color.FromArgb(0x2C, 0xFF, 0xFF, 0xFF);
    internal static readonly Color Text1 = Color.FromArgb(0xFF, 0xF1, 0xF5, 0xF9);
    internal static readonly Color Text2 = Color.FromArgb(0xFF, 0x94, 0xA3, 0xB8);
    internal static readonly Color Text3 = Color.FromArgb(0xFF, 0x64, 0x74, 0x8B);
    internal static readonly Color Action = Color.FromArgb(0xFF, 0x2D, 0xD4, 0xBF);
    internal static readonly Color ActionInk = Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF);
    internal static readonly Color ActionSubtle = Color.FromArgb(0x1F, 0x14, 0xB8, 0xA6);
    internal static readonly Color ActionBorder = Color.FromArgb(0x48, 0x2D, 0xD4, 0xBF);
    internal static readonly Color RiskLow = Color.FromArgb(0xFF, 0x34, 0xD3, 0x99);
    internal static readonly Color RiskMedium = Color.FromArgb(0xFF, 0xFF, 0xB2, 0x24);
    internal static readonly Color RiskMediumBg = Color.FromArgb(0x1C, 0xFF, 0xB2, 0x24);
    internal static readonly Color RiskMediumBorder = Color.FromArgb(0x48, 0xFF, 0xB2, 0x24);
    internal static readonly Color RiskHigh = Color.FromArgb(0xFF, 0xF2, 0x55, 0x55);
    internal static readonly Color RiskHighBg = Color.FromArgb(0x1C, 0xF2, 0x55, 0x55);
    internal static readonly Color RiskHighBorder = Color.FromArgb(0x40, 0xF2, 0x55, 0x55);

    internal static SolidColorBrush Canvas0Brush => new(Canvas0);
    internal static SolidColorBrush Canvas1Brush => new(Canvas1);
    internal static SolidColorBrush Canvas2Brush => new(Canvas2);
    internal static SolidColorBrush Canvas3Brush => new(Canvas3);
    internal static SolidColorBrush LineBrush => new(Line);
    internal static SolidColorBrush EdgeBrush => new(Edge);
    internal static SolidColorBrush EdgeStrongBrush => new(EdgeStrong);
    internal static SolidColorBrush Text1Brush => new(Text1);
    internal static SolidColorBrush Text2Brush => new(Text2);
    internal static SolidColorBrush Text3Brush => new(Text3);
    internal static SolidColorBrush ActionBrush => new(Action);
    internal static SolidColorBrush ActionInkBrush => new(ActionInk);
    internal static SolidColorBrush ActionSubtleBrush => new(ActionSubtle);
    internal static SolidColorBrush ActionBorderBrush => new(ActionBorder);
    internal static SolidColorBrush RiskLowBrush => new(RiskLow);
    internal static SolidColorBrush RiskMediumBrush => new(RiskMedium);
    internal static SolidColorBrush RiskMediumBgBrush => new(RiskMediumBg);
    internal static SolidColorBrush RiskMediumBorderBrush => new(RiskMediumBorder);
    internal static SolidColorBrush RiskHighBrush => new(RiskHigh);
    internal static SolidColorBrush RiskHighBgBrush => new(RiskHighBg);
    internal static SolidColorBrush RiskHighBorderBrush => new(RiskHighBorder);
    internal static SolidColorBrush TransparentBrush => new(Colors.Transparent);

    internal static void ApplyWindowChrome(Window window, bool customTitleBar = false, bool micaAlt = true)
    {
        try
        {
            if (MicaController.IsSupported())
                window.SystemBackdrop = new MicaBackdrop { Kind = micaAlt ? MicaKind.BaseAlt : MicaKind.Base };
        }
        catch (Exception) { }

        try
        {
            var bar = window.AppWindow.TitleBar;
            if (customTitleBar)
            {
                bar.ButtonBackgroundColor = Colors.Transparent;
                bar.ButtonInactiveBackgroundColor = Colors.Transparent;
                bar.ButtonForegroundColor = Color.FromArgb(0xFF, 0xC8, 0xD5, 0xE8);
                bar.ButtonInactiveForegroundColor = Text3;
                bar.ButtonHoverBackgroundColor = Color.FromArgb(0xFF, 0x1E, 0x26, 0x36);
                bar.ButtonHoverForegroundColor = Colors.White;
                bar.ButtonPressedBackgroundColor = Color.FromArgb(0xFF, 0x14, 0x1A, 0x26);
                bar.ButtonPressedForegroundColor = Colors.White;
            }
            else
            {
                bar.BackgroundColor = Canvas0;
                bar.InactiveBackgroundColor = Canvas0;
                bar.ForegroundColor = Text1;
                bar.InactiveForegroundColor = Text3;
                bar.ButtonBackgroundColor = Canvas0;
                bar.ButtonInactiveBackgroundColor = Canvas0;
                bar.ButtonForegroundColor = Color.FromArgb(0xFF, 0xC8, 0xD5, 0xE8);
                bar.ButtonInactiveForegroundColor = Text3;
                bar.ButtonHoverBackgroundColor = Color.FromArgb(0xFF, 0x1E, 0x26, 0x36);
                bar.ButtonHoverForegroundColor = Colors.White;
                bar.ButtonPressedBackgroundColor = Color.FromArgb(0xFF, 0x14, 0x1A, 0x26);
                bar.ButtonPressedForegroundColor = Colors.White;
            }
        }
        catch (Exception) { }

        if (window.Content is Panel rootPanel && rootPanel.Background == null)
            rootPanel.Background = Canvas1Brush;
    }

    internal static void ApplySurface(Panel root)
    {
        if (root.Background == null)
            root.Background = Canvas1Brush;
    }

    internal static Border Card(UIElement child, Thickness? padding = null, double radius = 10) => new()
    {
        Background = Canvas2Brush,
        BorderBrush = new SolidColorBrush(Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF)),
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(radius),
        Padding = padding ?? new Thickness(16, 14, 16, 14),
        Child = child
    };

    internal static Border SettingsGroup(params UIElement[] rows)
    {
        var stack = new StackPanel();
        for (int i = 0; i < rows.Length; i++)
        {
            if (i > 0) stack.Children.Add(SettingsDivider());
            stack.Children.Add(rows[i]);
        }
        return new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(0x0D, 0xFF, 0xFF, 0xFF)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF)),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Child = stack
        };
    }

    internal static Border SettingsDivider() => new()
    {
        Height = 1,
        Background = new SolidColorBrush(Color.FromArgb(0x10, 0xFF, 0xFF, 0xFF)),
        Margin = new Thickness(16, 0, 16, 0)
    };

    internal static Grid SettingsRow(string title, string? description, UIElement? control, Thickness? padding = null)
    {
        var row = new Grid
        {
            Padding = padding ?? new Thickness(16, 13, 16, 13),
            ColumnSpacing = 14
        };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var copy = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        copy.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = 13.5,
            FontWeight = Microsoft.UI.Text.FontWeights.Medium,
            Foreground = Text1Brush,
            TextWrapping = TextWrapping.Wrap
        });
        if (!string.IsNullOrEmpty(description))
        {
            copy.Children.Add(new TextBlock
            {
                Text = description,
                FontSize = 12,
                LineHeight = 18,
                Foreground = Text2Brush,
                TextWrapping = TextWrapping.Wrap
            });
        }
        row.Children.Add(copy);
        if (control is FrameworkElement fe)
        {
            fe.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(fe, 1);
            row.Children.Add(fe);
        }
        return row;
    }

    internal static Border SettingsWarningBanner(UIElement content) => new()
    {
        Background = RiskMediumBgBrush,
        BorderBrush = RiskMediumBorderBrush,
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(8),
        Padding = new Thickness(12, 10, 12, 10),
        Child = content
    };

    internal static Border SettingsMonoBox(UIElement content) => new()
    {
        Background = new SolidColorBrush(Color.FromArgb(0x4A, 0x05, 0x08, 0x0F)),
        BorderBrush = new SolidColorBrush(Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF)),
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(8),
        Padding = new Thickness(12, 10, 12, 10),
        Child = content
    };

    internal static TextBlock SettingsSectionTitle(string text) => new()
    {
        Text = text,
        FontSize = 12,
        FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
        Foreground = Text3Brush,
        Margin = new Thickness(6, 2, 0, 7)
    };

    internal static Button StyleButton(Button button, string styleKey)
    {
        if (Application.Current?.Resources.TryGetValue(styleKey, out var resource) == true && resource is Style style)
            button.Style = style;
        return button;
    }
}
