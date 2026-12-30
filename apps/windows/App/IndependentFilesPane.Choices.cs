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
        chooseDirectory.Click += async (_, _) => { CloseActions(); await ChooseDirectory(); };
        pickFiles.Click += async (_, _) => { CloseActions(); await window.PickLocalFiles(this); };
        var controls = new Grid { ColumnSpacing = 4 };
        controls.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        controls.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        controls.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        controls.Children.Add(up);
        Grid.SetColumn(path, 1);
        controls.Children.Add(path);
        Grid.SetColumn(go, 2);
        controls.Children.Add(go);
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

    private static Grid FileRowCells(TerminalFileEntry? entry)
    {
        bool header = entry == null;
        var cells = new Grid { ColumnSpacing = 7, Padding = header ? new Thickness(13, 3, 13, 1) : new Thickness(0) };
        cells.ColumnDefinitions.Add(new() { Width = new(3, GridUnitType.Star) });
        cells.ColumnDefinitions.Add(new() { Width = new(76) });
        cells.ColumnDefinitions.Add(new() { Width = new(2, GridUnitType.Star) });
        void Column(string text, int index)
        {
            var label = new TextBlock
            {
                Text = text, TextTrimming = TextTrimming.CharacterEllipsis,
                FontSize = header ? 11.5 : index == 0 ? 13 : 12,
                FontWeight = header ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
                Foreground = header ? UiTheme.Text3Brush : index == 0 ? UiTheme.Text1Brush : UiTheme.Text2Brush,
                Margin = index == 0 ? new Thickness(22, 0, 0, 0) : new Thickness(0),
                VerticalAlignment = VerticalAlignment.Center,
                TextAlignment = index == 0 ? TextAlignment.Left : TextAlignment.Right
            };
            if (!header)
            {
                ToolTipService.SetToolTip(label, text);
                if (index == 2 && text.Length == 16)
                {
                    // Preserve the full timestamp for assistive technology and the hover tip.
                    Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(label, text);
                    label.SizeChanged += (_, args) =>
                        label.Text = args.NewSize.Width < 76 ? text[5..10] : args.NewSize.Width < 112 ? text[5..] : text;
                }
            }
            Grid.SetColumn(label, index);
            cells.Children.Add(label);
        }
        Column(entry?.Name ?? "名称", 0);
        Column(entry?.Detail ?? "类型 / 大小", 1);
        Column(entry?.ModifiedDisplay ?? "修改时间", 2);
        if (entry != null)
            cells.Children.Add(new FontIcon
            {
                Glyph = entry.FileGlyph, FontSize = 14, HorizontalAlignment = HorizontalAlignment.Left,
                Foreground = entry.Directory ? UiTheme.ActionBrush : UiTheme.Text2Brush,
                IsHitTestVisible = false
            });
        return cells;
    }

    private void BindDragRow(Panel cells, ListViewItem item, TerminalFileEntry entry)
    {
        cells.Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        item.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        cells.PointerPressed += (_, args) => window.PressFileRow(this, item, entry, args);
    }

    internal bool ContainsDropPoint(FrameworkElement relativeTo, Point position) =>
        Root.Visibility == Visibility.Visible && rows.IsEnabled && rows.ActualWidth > 0 && rows.ActualHeight > 0 &&
        rows.TransformToVisual(relativeTo).TransformBounds(new Rect(0, 0, rows.ActualWidth, rows.ActualHeight))
            .Contains(position);

    internal void SelectClickedRow(ListViewItem item)
    {
        if (!rows.Items.Contains(item)) return;
        rows.SelectedItems.Clear();
        rows.SelectedItems.Add(item);
    }
}
