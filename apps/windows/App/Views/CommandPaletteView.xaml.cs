using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative.Views;

public sealed partial class CommandPaletteView : UserControl
{
    private MainWindow? owner;

    public CommandPaletteView() => InitializeComponent();

    internal void Bind(MainWindow main) => owner = main;

    private void PaletteTextChanged(object sender, TextChangedEventArgs e) => owner?.PaletteTextChanged(sender, e);
    private void PaletteSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.PaletteSelectionChanged(sender, e);
    private void PaletteItemClick(object sender, ItemClickEventArgs e) => owner?.PaletteItemClick(sender, e);
    private void PaletteContainerChanging(ListViewBase sender, ContainerContentChangingEventArgs args) => owner?.PaletteContainerChanging(sender, args);
}
