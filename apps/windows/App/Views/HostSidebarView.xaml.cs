using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative.Views;

public sealed partial class HostSidebarView : UserControl
{
    private MainWindow? owner;

    public HostSidebarView() => InitializeComponent();

    internal void Bind(MainWindow main) => owner = main;

    private void BrowseRegisteredHosts(object sender, RoutedEventArgs e) => owner?.OpenRegisteredConnections();
    private void OpenRegisteredHub(object sender, RoutedEventArgs e) => owner?.ShowRegisteredHub();
    private void BindHostSortRefresh(object sender, RoutedEventArgs e) => owner?.BindHostSortRefresh(sender, e);
    private void ChooseHost(object sender, SelectionChangedEventArgs e) => owner?.ChooseHost(sender, e);
    private void ClearBatch(object sender, RoutedEventArgs e) => owner?.ClearBatch(sender, e);
    private void CreateHost(object sender, RoutedEventArgs e) => owner?.CreateHost(sender, e);
    private void DeleteBatch(object sender, RoutedEventArgs e) => owner?.DeleteBatch(sender, e);
    private void DeleteHost(object sender, RoutedEventArgs e) => owner?.DeleteHost(sender, e);
    private void DiscoverClick(object sender, RoutedEventArgs e) => owner?.DiscoverClick(sender, e);
    private void DoubleOpen(object sender, DoubleTappedRoutedEventArgs e) => owner?.DoubleOpen(sender, e);
    private void EditHost(object sender, RoutedEventArgs e) => owner?.EditHost(sender, e);
    private void FilterHosts(object sender, TextChangedEventArgs e) => owner?.FilterHosts(sender, e);
    private static void RenderHostAlias(Grid row)
    {
        if (row.DataContext is not MainWindow.Item item || row.Children.Count == 0 ||
            row.Children[0] is not TextBlock label) return;
        // The label's own width can shrink after assigning trimmed text. Measure
        // against the stretched row so a fitting name stays whole and grows back.
        double width = row.ActualWidth - row.Padding.Left - row.Padding.Right;
        var measure = new TextBlock
        {
            FontFamily = label.FontFamily,
            FontSize = label.FontSize,
            FontWeight = label.FontWeight,
            Language = label.Language
        };
        label.Text = HostAliasDisplay.Fit(item.Name, width, text =>
        {
            measure.Text = text;
            measure.Measure(new Windows.Foundation.Size(double.PositiveInfinity, double.PositiveInfinity));
            return measure.DesiredSize.Width;
        });
    }

    private void HostAliasRowSizeChanged(object sender, SizeChangedEventArgs e) => RenderHostAlias((Grid)sender);

    private void HostAliasRowDataChanged(FrameworkElement sender, DataContextChangedEventArgs args) =>
        RenderHostAlias((Grid)sender);

    private void HostActionsOpening(object sender, object e) => owner?.HostActionsOpening(sender, e);
    private void HostRowChanged(ListViewBase sender, ContainerContentChangingEventArgs args) => owner?.HostRowChanged(sender, args);
    private void HostSearchKey(object sender, KeyRoutedEventArgs e) => owner?.HostSearchKey(sender, e);
    private void ImportHosts(object sender, RoutedEventArgs e) => owner?.ImportHosts(sender, e);
    private void ImportNetcatty(object sender, RoutedEventArgs e) => owner?.ImportNetcatty(sender, e);
    private void OpenSelected(object sender, RoutedEventArgs e) => owner?.OpenSelected(sender, e);
    private void OpenSelectedHostView(object sender, RoutedEventArgs e) => owner?.OpenSelectedHostView(sender, e);
    private void OpenSelectedInNewTab(object sender, RoutedEventArgs e) => owner?.OpenSelectedInNewTab(sender, e);
    private void ResetHostFilters(object sender, RoutedEventArgs e) => owner?.ResetHostFilters(sender, e);
    private void ShowFingerprint(object sender, RoutedEventArgs e) => owner?.ShowFingerprint(sender, e);
    private void ShowHostFields(object sender, RoutedEventArgs e) => owner?.ShowHostFields(sender, e);
    private void ShowHostFilters(object sender, RoutedEventArgs e) => owner?.ShowHostFilters(sender, e);
    private void ShowHostSort(object sender, RoutedEventArgs e) => owner?.ShowHostSort(sender, e);
    private void ShowTopology(object sender, RoutedEventArgs e) => owner?.ShowTopology(sender, e);
    private void SplitSelectedHost(object sender, RoutedEventArgs e) => owner?.SplitSelectedHost(sender, e);
    private void ToggleBatchMode(object sender, RoutedEventArgs e) => owner?.ToggleBatchMode(sender, e);
    private void ToggleRetained(object sender, RoutedEventArgs e) => owner?.ToggleRetained(sender, e);
    private void UnbindHostSortRefresh(object sender, RoutedEventArgs e) => owner?.UnbindHostSortRefresh(sender, e);
}
