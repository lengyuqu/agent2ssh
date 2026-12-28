using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative.Views;

/// <summary>
/// Reusable macOS-style horizontal grouped settings row: optional colored squircle icon badge,
/// left title + description (LineHeight 18), right-aligned action control, and optional inset divider.
/// </summary>
[ContentProperty(Name = nameof(ActionContent))]
public sealed partial class SettingsRowControl : UserControl
{
    public static readonly DependencyProperty TitleProperty =
        DependencyProperty.Register(nameof(Title), typeof(string), typeof(SettingsRowControl),
            new PropertyMetadata("", OnVisualPropertyChanged));

    public static readonly DependencyProperty DescriptionProperty =
        DependencyProperty.Register(nameof(Description), typeof(string), typeof(SettingsRowControl),
            new PropertyMetadata("", OnVisualPropertyChanged));

    public static readonly DependencyProperty IconGlyphProperty =
        DependencyProperty.Register(nameof(IconGlyph), typeof(string), typeof(SettingsRowControl),
            new PropertyMetadata("", OnVisualPropertyChanged));

    public static readonly DependencyProperty IconTintProperty =
        DependencyProperty.Register(nameof(IconTint), typeof(string), typeof(SettingsRowControl),
            new PropertyMetadata("#14B8A6", OnVisualPropertyChanged));

    public static readonly DependencyProperty ActionContentProperty =
        DependencyProperty.Register(nameof(ActionContent), typeof(object), typeof(SettingsRowControl),
            new PropertyMetadata(null, OnVisualPropertyChanged));

    public static readonly DependencyProperty ShowDividerProperty =
        DependencyProperty.Register(nameof(ShowDivider), typeof(bool), typeof(SettingsRowControl),
            new PropertyMetadata(false, OnVisualPropertyChanged));

    public static readonly DependencyProperty UseMonoDescriptionProperty =
        DependencyProperty.Register(nameof(UseMonoDescription), typeof(bool), typeof(SettingsRowControl),
            new PropertyMetadata(false, OnVisualPropertyChanged));

    public SettingsRowControl()
    {
        InitializeComponent();
        RefreshVisuals();
    }

    public string Title
    {
        get => (string)GetValue(TitleProperty);
        set => SetValue(TitleProperty, value);
    }

    public string Description
    {
        get => (string)GetValue(DescriptionProperty);
        set => SetValue(DescriptionProperty, value);
    }

    public string IconGlyph
    {
        get => (string)GetValue(IconGlyphProperty);
        set => SetValue(IconGlyphProperty, value);
    }

    public string IconTint
    {
        get => (string)GetValue(IconTintProperty);
        set => SetValue(IconTintProperty, value);
    }

    public object? ActionContent
    {
        get => GetValue(ActionContentProperty);
        set => SetValue(ActionContentProperty, value);
    }

    public bool ShowDivider
    {
        get => (bool)GetValue(ShowDividerProperty);
        set => SetValue(ShowDividerProperty, value);
    }

    public bool UseMonoDescription
    {
        get => (bool)GetValue(UseMonoDescriptionProperty);
        set => SetValue(UseMonoDescriptionProperty, value);
    }

    private static void OnVisualPropertyChanged(DependencyObject d, DependencyPropertyChangedEventArgs e) =>
        ((SettingsRowControl)d).RefreshVisuals();

    private void RefreshVisuals()
    {
        if (TitleText == null) return;
        TitleText.Text = Title ?? "";

        bool hasDescription = !string.IsNullOrWhiteSpace(Description);
        DescriptionText.Text = Description ?? "";
        DescriptionText.Visibility = hasDescription ? Visibility.Visible : Visibility.Collapsed;
        DescriptionText.FontFamily = UseMonoDescription
            ? new FontFamily("Cascadia Mono")
            : new FontFamily("Segoe UI Variable Text, Microsoft YaHei UI");
        DescriptionText.FontSize = UseMonoDescription ? 11.5 : 12;

        bool hasIcon = !string.IsNullOrWhiteSpace(IconGlyph);
        IconElement.Glyph = IconGlyph ?? "";
        IconBadge.Background = HexToBrushConverter.Parse(IconTint);
        IconBadge.Visibility = hasIcon ? Visibility.Visible : Visibility.Collapsed;

        ActionHost.Content = ActionContent;
        DividerLine.Visibility = ShowDivider ? Visibility.Visible : Visibility.Collapsed;
    }
}
