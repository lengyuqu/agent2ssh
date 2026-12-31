using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative.Views;

public sealed partial class HostSidebarView : UserControl
{
    private MainWindow? owner;

    public HostSidebarView()
    {
        InitializeComponent();
        void ShowNotice() => HostManagementNotice.Visibility = string.IsNullOrWhiteSpace(HostManagementNotice.Text)
            ? Visibility.Collapsed : Visibility.Visible;
        HostManagementNotice.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) => ShowNotice());
        ShowNotice();
    }

    internal void Bind(MainWindow main) => owner = main;

    private void LayoutHostActions(object sender, SizeChangedEventArgs args)
    {
        bool narrow = args.NewSize.Width < 231;
        // Spend height gradually on spacing. A two-DIP resize must not add a
        // second action bar, a wrapping address and full padding at once.
        double air = Math.Clamp((args.NewSize.Height - 350) / 260, 0, 1);
        ShellCaption.Text = narrow ? "Shell" : "默认 Shell";
        Search.PlaceholderText = narrow ? "搜索主机…" : "搜索主机、分组或标签…";
        HostBody.RowSpacing = 3 + Math.Floor(5 * air);
        double inset = 3 + Math.Floor(7 * air);
        HostBody.Padding = new Thickness(12, inset, 12, inset);
        HostSelectionAddress.Visibility = air < .25 ? Visibility.Collapsed : Visibility.Visible;
        HostSelectionAddress.MaxLines = 1;
        HostSelectionAddress.TextTrimming = TextTrimming.CharacterEllipsis;
        // Grow the summary gradually so resizing never removes a full row from the host list.
        ContextSummary.MaxHeight = Math.Clamp(args.NewSize.Height - 420, 0, 18);
        HostSelectionAlias.MaxLines = 1;
        HostSelectionAlias.TextTrimming = TextTrimming.CharacterEllipsis;
        RenderSelection();
        double pad = 1 + Math.Floor(7 * air);
        HostSelectionDetail.Padding = new Thickness(6, pad, 4, pad);
        if (compactActions != narrow)
        {
            compactActions = narrow;
            OpenHostNewTab.Content = narrow ? new FontIcon { Glyph = "\uE710", FontSize = 13 } : "新标签";
            OpenHostSplit.Content = narrow ? new FontIcon { Glyph = "\uE8A9", FontSize = 13 } : "分屏 ▾";
        }
    }

    private bool compactActions;

    internal void ShowContextActions(bool profile, bool memory, string summary, string memoryLabel, string? hint, bool enabled)
    {
        ContextActions.Visibility = profile || memory ? Visibility.Visible : Visibility.Collapsed;
        ProfileAction.Visibility = profile ? Visibility.Visible : Visibility.Collapsed;
        MemoryAction.Visibility = memory ? Visibility.Visible : Visibility.Collapsed;
        ProfileAction.IsEnabled = MemoryAction.IsEnabled = enabled;
        ProfileAction.Content = HostContextCopy.ProfileLabel;
        MemoryLabel.Text = memoryLabel;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(MemoryAction, memoryLabel);
        ContextSummary.Text = summary;
        ContextSummary.Visibility = summary.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        ToolTipService.SetToolTip(ContextSummary, hint);
        ToolTipService.SetToolTip(ProfileAction, hint ?? HostContextCopy.ProfileLabel);
        ToolTipService.SetToolTip(MemoryAction, hint ?? memoryLabel);
    }

    private void ShowProfile(object sender, RoutedEventArgs e) => owner?.ShowSelectedContext(HostContextTab.Profile);
    private void ShowMemory(object sender, RoutedEventArgs e) => owner?.ShowSelectedContext(HostContextTab.Memory);

    private void KeepHostVisible(object sender, SizeChangedEventArgs args)
    {
        if (args.NewSize.Height < args.PreviousSize.Height && HostList.SelectedItem is { } selected)
            HostList.ScrollIntoView(selected);
    }

    private void BrowseRegisteredHosts(object sender, RoutedEventArgs e) => owner?.OpenRegisteredConnections();
    private void OpenRegisteredHub(object sender, RoutedEventArgs e) => owner?.ShowRegisteredHub();
    private void BindHostSortRefresh(object sender, RoutedEventArgs e) => owner?.BindHostSortRefresh(sender, e);
    private void ChooseHost(object sender, SelectionChangedEventArgs e) => owner?.ChooseHost(sender, e);
    private void ClearBatch(object sender, RoutedEventArgs e) => owner?.ClearBatch(sender, e);
    private void CreateHost(object sender, RoutedEventArgs e) => owner?.CreateHost(sender, e);
    private void DeleteBatch(object sender, RoutedEventArgs e) => owner?.DeleteBatch(sender, e);
    private void DiscoverClick(object sender, RoutedEventArgs e) => owner?.DiscoverClick(sender, e);
    private void DoubleOpen(object sender, DoubleTappedRoutedEventArgs e) => owner?.DoubleOpen(sender, e);
    private void EditHost(object sender, RoutedEventArgs e) => owner?.EditHost(sender, e);
    private void FilterHosts(object sender, TextChangedEventArgs e) => owner?.FilterHosts(sender, e);
    internal void SetSelectedAlias(string name)
    {
        HostSelectionAlias.Tag = name;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(HostSelectionAlias, name);
        RenderSelection();
    }

    private void RenderSelection()
    {
        string name = HostSelectionAlias.Tag as string ?? "";
        HostSelectionAlias.Text = HostSelectionAlias.MaxLines == 1
            ? FitLabel(HostSelectionAlias, name, ActualWidth - 78) : name;
    }

    private static void RenderHostAlias(Grid row)
    {
        if (row.DataContext is not MainWindow.Item item || row.Children.Count == 0 ||
            row.Children[0] is not TextBlock label) return;
        // The label's own width can shrink after assigning trimmed text. Measure
        // against the stretched row so a fitting name stays whole and grows back.
        double width = Math.Max(0, row.ActualWidth - row.Padding.Left - row.Padding.Right - label.Margin.Left);
        label.Text = FitLabel(label, item.Name, width);
    }

    private static string FitLabel(TextBlock label, string name, double width)
    {
        var measure = new TextBlock
        {
            FontFamily = label.FontFamily,
            FontSize = label.FontSize,
            FontWeight = label.FontWeight,
            Language = label.Language
        };
        return HostAliasDisplay.Fit(name, width, text =>
        {
            measure.Text = text;
            measure.Measure(new Windows.Foundation.Size(double.PositiveInfinity, double.PositiveInfinity));
            return measure.DesiredSize.Width;
        });
    }

    private void HostAliasRowSizeChanged(object sender, SizeChangedEventArgs e) => RenderHostAlias((Grid)sender);

    private void HostAliasRowDataChanged(FrameworkElement sender, DataContextChangedEventArgs args) =>
        RenderHostAlias((Grid)sender);

    private void HostRowChanged(ListViewBase sender, ContainerContentChangingEventArgs args) => owner?.HostRowChanged(sender, args);
    private void HostSearchKey(object sender, KeyRoutedEventArgs e) => owner?.HostSearchKey(sender, e);
    private void ImportHosts(object sender, RoutedEventArgs e) => owner?.ImportHosts(sender, e);
    private void ImportNetcatty(object sender, RoutedEventArgs e) => owner?.ImportNetcatty(sender, e);
    private void OpenSelected(object sender, RoutedEventArgs e) => owner?.OpenSelected(sender, e);
    private void OpenSelectedInNewTab(object sender, RoutedEventArgs e) => owner?.OpenSelectedInNewTab(sender, e);
    private void ResetHostFilters(object sender, RoutedEventArgs e) => owner?.ResetHostFilters(sender, e);
    private void ShowHostFields(object sender, RoutedEventArgs e) => owner?.ShowHostFields(sender, e);
    private void ShowHostFilters(object sender, RoutedEventArgs e) => owner?.ShowHostFilters(sender, e);
    private void ShowHostSort(object sender, RoutedEventArgs e) => owner?.ShowHostSort(sender, e);
    private void ShowTopology(object sender, RoutedEventArgs e) => owner?.ShowTopology(sender, e);
    private void SplitSelectedHost(object sender, RoutedEventArgs e) => owner?.SplitSelectedHost(sender, e);
    private void ToggleBatchMode(object sender, RoutedEventArgs e) => owner?.ToggleBatchMode(sender, e);
    private void UnbindHostSortRefresh(object sender, RoutedEventArgs e) => owner?.UnbindHostSortRefresh(sender, e);
}
