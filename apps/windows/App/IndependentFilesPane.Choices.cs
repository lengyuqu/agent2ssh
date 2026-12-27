using System;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.Windows.Storage.Pickers;
using Windows.Foundation;

namespace Agent2SSHNative;

internal sealed partial class IndependentFilesPane
{
    private Button chooseDirectory = null!;
    private Button pickFiles = null!;
    private ComboBox typeFilter = null!;
    private bool choosingDirectory;

    internal long ViewVersion { get; private set; }

    private Grid FilePathControls()
    {
        chooseDirectory = Button("选择目录…", "ChooseDirectory");
        pickFiles = Button("选择上传文件…", "PickFiles");
        chooseDirectory.VerticalAlignment = VerticalAlignment.Bottom;
        chooseDirectory.Click += async (_, _) => await ChooseDirectory();
        pickFiles.Click += async (_, _) => await window.PickLocalFiles(this);
        var controls = new Grid { ColumnSpacing = 7 };
        controls.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        controls.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        controls.Children.Add(path);
        Grid.SetColumn(chooseDirectory, 1);
        controls.Children.Add(chooseDirectory);
        return controls;
    }

    private Grid FileFilterControls()
    {
        typeFilter = Id(new ComboBox
        {
            ItemsSource = new[] { "全部", "目录", "文件" },
            SelectedIndex = 0
        }, "TypeFilter");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(typeFilter, "文件类型");
        typeFilter.SelectionChanged += (_, _) => ViewChanged();
        search.MinWidth = 0;
        var controls = new Grid { ColumnSpacing = 7 };
        controls.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        controls.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        controls.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        controls.Children.Add(search);
        Grid.SetColumn(sort, 1);
        controls.Children.Add(sort);
        Grid.SetColumn(typeFilter, 2);
        controls.Children.Add(typeFilter);
        return controls;
    }

    private static Panel WrapControls(params FrameworkElement[] children)
    {
        var controls = new FileControlsRow();
        foreach (var child in children)
        {
            child.Margin = new Thickness(0, 0, 7, 3);
            controls.Children.Add(child);
        }
        return controls;
    }

    private sealed class FileControlsRow : Panel
    {
        protected override Size MeasureOverride(Size availableSize)
        {
            foreach (var child in Children)
                child.Measure(new Size(availableSize.Width, double.PositiveInfinity));
            return PlaceControls(availableSize.Width, arrange: false);
        }

        protected override Size ArrangeOverride(Size finalSize)
        {
            PlaceControls(finalSize.Width, arrange: true);
            return finalSize;
        }

        private Size PlaceControls(double availableWidth, bool arrange)
        {
            double x = 0, y = 0, rowHeight = 0, width = 0;
            foreach (var child in Children)
            {
                if (child.Visibility == Visibility.Collapsed) continue;
                var desired = child.DesiredSize;
                if (x > 0 && x + desired.Width > availableWidth)
                {
                    x = 0;
                    y += rowHeight;
                    rowHeight = 0;
                }
                if (arrange) child.Arrange(new Rect(x, y, desired.Width, desired.Height));
                x += desired.Width;
                width = Math.Max(width, x);
                rowHeight = Math.Max(rowHeight, desired.Height);
            }
            return new Size(width, y + rowHeight);
        }
    }

    private bool FileTypeMatches(TerminalFileEntry entry) =>
        IndependentFileCopy.MatchesType(entry, (IndependentFileType)typeFilter.SelectedIndex);

    private void ViewChanged()
    {
        ViewVersion++;
        ShowEntries();
    }

    internal void UpdateFileChoiceButtons()
    {
        if (window.ClosedWindow) return;
        chooseDirectory.IsEnabled = !active.Endpoint.IsRemote && !activeChange && !choosingDirectory;
        pickFiles.IsEnabled = !choosingDirectory && window.CanPickLocalFiles(this);
        typeFilter.IsEnabled = !activeChange;
    }

    private async Task ChooseDirectory()
    {
        if (!chooseDirectory.IsEnabled) return;
        var choice = active;
        var scope = (navigation, draftVersion);
        choosingDirectory = true;
        UpdateFileChoiceButtons();
        try
        {
            var picker = new FolderPicker(window.AppWindow.Id);
            var result = await picker.PickSingleFolderAsync();
            if (result != null && !window.ClosedWindow && !activeChange &&
                ReferenceEquals(choice, active) && scope == (navigation, draftVersion))
                await Load(result.Path);
        }
        catch (Exception error)
        {
            if (!window.ClosedWindow)
                status.Text = $"无法选择目录 · {SharedCoreModel.ErrorText(error)}";
        }
        finally
        {
            choosingDirectory = false;
            UpdateFileChoiceButtons();
        }
    }

    private static Grid FileRowCells(TerminalFileEntry entry)
    {
        var cells = new Grid { ColumnSpacing = 7 };
        cells.ColumnDefinitions.Add(new() { Width = new(3, GridUnitType.Star) });
        cells.ColumnDefinitions.Add(new() { Width = new(72) });
        cells.ColumnDefinitions.Add(new() { Width = new(2, GridUnitType.Star) });
        var name = new TextBlock { Text = entry.Name, TextTrimming = TextTrimming.CharacterEllipsis };
        var detail = new TextBlock { Text = entry.Detail, TextTrimming = TextTrimming.CharacterEllipsis };
        var modified = new TextBlock { Text = entry.ModifiedDisplay, TextTrimming = TextTrimming.CharacterEllipsis };
        cells.Children.Add(name);
        Grid.SetColumn(detail, 1);
        cells.Children.Add(detail);
        Grid.SetColumn(modified, 2);
        cells.Children.Add(modified);
        return cells;
    }

    private void BindDragRow(Panel cells, ListViewItem item, TerminalFileEntry entry)
    {
        cells.Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        item.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        cells.PointerPressed += (_, args) => window.PressFileRow(this, item, entry, args);
    }

    internal bool ContainsDropPoint(FrameworkElement relativeTo, Point position) =>
        rows.IsEnabled && rows.ActualWidth > 0 && rows.ActualHeight > 0 &&
        rows.TransformToVisual(relativeTo).TransformBounds(new Rect(0, 0, rows.ActualWidth, rows.ActualHeight))
            .Contains(position);

    internal void SelectClickedRow(ListViewItem item)
    {
        if (!rows.Items.Contains(item)) return;
        rows.SelectedItems.Clear();
        rows.SelectedItems.Add(item);
    }
}
