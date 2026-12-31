using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

// The attached value survives recycling and stays available to UIA and the tooltip.
public sealed partial class FileTimestamp : DependencyObject
{
    public static readonly DependencyProperty FullProperty = DependencyProperty.RegisterAttached(
        "Full", typeof(string), typeof(FileTimestamp), new PropertyMetadata(null, Changed));

    public static string? GetFull(DependencyObject item) => item.GetValue(FullProperty) as string;
    public static void SetFull(DependencyObject item, string? value) => item.SetValue(FullProperty, value);

    private static void Changed(DependencyObject item, DependencyPropertyChangedEventArgs args)
    {
        if (item is not TextBlock label) return;
        label.SizeChanged -= Resized;
        label.SizeChanged += Resized;
        string full = GetFull(label) ?? "";
        AutomationProperties.SetName(label, full);
        ToolTipService.SetToolTip(label, full);
        Paint(label, label.ActualWidth);
    }

    private static void Resized(object sender, SizeChangedEventArgs args) => Paint((TextBlock)sender, args.NewSize.Width);

    private static void Paint(TextBlock label, double width)
    {
        string full = GetFull(label) ?? "";
        label.Text = full.Length != 16 || width >= 112 ? full :
            width < 76 ? full[5..10] : full[5..];
    }
}
