using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative.Views;

public sealed partial class TerminalFilesView : UserControl
{
    private MainWindow? owner;

    private bool singleBrowser, remoteBrowser = true;
    private bool showFileToolbar = true;
    private bool localShell, hasPeer;

    public TerminalFilesView()
    {
        InitializeComponent();
        SizeChanged += (_, e) => UpdateBrowserLayout(e.NewSize.Width);
        FileLocalList.SizeChanged += RevealSelection;
        FileRemoteList.SizeChanged += RevealSelection;
        FileLocalList.Loaded += RevealSelection;
        FileRemoteList.Loaded += RevealSelection;
    }

    internal void RestoreFileSelection()
    {
        QueueReveal(FileLocalList);
        QueueReveal(FileRemoteList);
    }

    private static void RevealSelection(object sender, object args) => QueueReveal((ListView)sender);

    private static void QueueReveal(ListView list)
    {
        if (list.SelectedItem is not { } selected) return;
        list.DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (!list.IsLoaded || list.SelectedItem != selected) return;
            list.UpdateLayout();
            if (list.ActualHeight > 0 && list.SelectedItem == selected)
                list.ScrollIntoView(selected, ScrollIntoViewAlignment.Leading);
        });
    }

    internal bool Exclusive => exclusive;
    internal bool Expanded { get; private set; }

    internal void ResetExpansion()
    {
        Expanded = false;
        UpdateExpandButton();
        CloseFilePopups();
    }

    internal void CloseFilePopups()
    {
        FileMoreFlyout.Hide();
        FileQueueFlyout.Hide();
    }

    internal void PaintQueueCaption(string? summary, string? details = null)
    {
        FileQueueButton.Visibility = summary == null ? Visibility.Collapsed : Visibility.Visible;
        if (summary == null)
        {
            FileQueueFlyout.Hide();
            return;
        }
        FileQueueCaption.Text = summary;
        AutomationProperties.SetName(FileQueueButton, $"传输队列 · {summary}");
        AutomationProperties.SetHelpText(FileQueueButton, details ?? summary);
        ToolTipService.SetToolTip(FileQueueButton, details ?? summary);
    }

    private void SwitchBrowser(object sender, RoutedEventArgs e)
    {
        remoteBrowser = !remoteBrowser;
        ApplyBrowserLayout();
    }

    private void UpdateBrowserLayout(double width)
    {
        if (width <= 0) return;
        bool narrow = FilePanelLayout.TerminalSingleBrowser(width);
        UpdatePreviewAction(width);
        if (narrow == singleBrowser) return;
        if (narrow && XamlRoot is { } root)
        {
            for (var current = FocusManager.GetFocusedElement(root) as DependencyObject;
                current != null; current = VisualTreeHelper.GetParent(current))
            {
                if (current == LocalFileBrowser || current == RemoteFileBrowser)
                {
                    remoteBrowser = current == RemoteFileBrowser;
                    break;
                }
            }
        }
        singleBrowser = narrow;
        // Move focus before the switch itself disappears.
        if (!narrow && FileBrowserSwitch.FocusState != FocusState.Unfocused)
        {
            var path = remoteBrowser && !localShell ? FileRemotePath : FileLocalPath;
            if (!path.Focus(FocusState.Programmatic))
                (remoteBrowser && !localShell ? FileRemoteList : FileLocalList).Focus(FocusState.Programmatic);
        }
        ApplyBrowserLayout();
    }

    internal void ShowEndpoint(bool shell, bool peer)
    {
        if (localShell != shell || (shell && !peer)) remoteBrowser = !shell;
        localShell = shell;
        hasPeer = shell && peer;
        if (!shell) LocalShellPeerBody.Content = LocalShellPeerPicker.Content = null;
        LocalShellPeerPicker.Visibility = shell && LocalShellPeerPicker.Content != null ? Visibility.Visible : Visibility.Collapsed;
        UpdatePreviewAction(ActualWidth);
        FileLocalBack.Visibility = FileLocalTerminalDirectory.Visibility =
            FileLocalEdit.Visibility = FileLocalRefresh.Visibility = shell ? Visibility.Visible : Visibility.Collapsed;
        FileUpload.Visibility = FileDownload.Visibility = ParallelSettings.Visibility =
            SshOperations.Visibility = FileMergeUpload.Visibility = InsertRemotePath.Visibility =
                shell ? Visibility.Collapsed : Visibility.Visible;
        ApplyBrowserLayout();
    }

    private void UpdatePreviewAction(double width)
    {
        bool inline = localShell && width >= 480;
        FileLocalPreview.Visibility = inline ? Visibility.Visible : Visibility.Collapsed;
        PreviewRemoteFile.Visibility = inline ? Visibility.Collapsed : Visibility.Visible;
    }

    private void ApplyBrowserLayout()
    {
        var display = FilePanelLayout.Browsers(localShell, hasPeer, singleBrowser, remoteBrowser);
        LocalFileBrowser.Visibility = display.Local ? Visibility.Visible : Visibility.Collapsed;
        RemoteFileBrowser.Visibility = display.Ssh ? Visibility.Visible : Visibility.Collapsed;
        LocalShellPeerBody.Visibility = display.Peer ? Visibility.Visible : Visibility.Collapsed;
        FileLocalList.IsHitTestVisible = display.Local;
        FileRemoteList.IsHitTestVisible = display.Ssh;
        Grid.SetColumnSpan(LocalFileBrowser, display.Ssh || display.Peer ? 1 : 2);
        Grid.SetColumn(RemoteFileBrowser, singleBrowser ? 0 : 1);
        Grid.SetColumnSpan(RemoteFileBrowser, singleBrowser ? 2 : 1);
        Grid.SetColumn(LocalShellPeerBody, singleBrowser ? 0 : 1);
        Grid.SetColumnSpan(LocalShellPeerBody, singleBrowser ? 2 : 1);
        FileBrowserSwitch.Visibility = display.Switch ? Visibility.Visible : Visibility.Collapsed;
        FileBrowserSwitch.Content = localShell ? (remoteBrowser ? "看本机" : "看远端") :
            remoteBrowser ? "远端 · 切到本机" : "本机 · 切到远端";
        UpdateFileHeaderLayout();
    }

    private void UpdateFileHeaderLayout()
    {
        FileHeaderRow.Visibility = exclusive || showFileToolbar || FileBrowserSwitch.Visibility == Visibility.Visible ||
            LocalShellPeerPicker.Visibility == Visibility.Visible ? Visibility.Visible : Visibility.Collapsed;
        SharedFilesButton.Visibility = showFileToolbar && !localShell ? Visibility.Visible : Visibility.Collapsed;
        FileExpand.Visibility = exclusive || showFileToolbar ? Visibility.Visible : Visibility.Collapsed;
        FileMore.Visibility = showFileToolbar ? Visibility.Visible : Visibility.Collapsed;
        FileCollapsedTarget.Visibility = FileHeaderRow.Visibility == Visibility.Visible
            ? Visibility.Collapsed : Visibility.Visible;
    }

    internal void ApplyLayoutPreferences(LayoutModePreferences preferences)
    {
        showFileToolbar = preferences.Shows(LayoutRegion.FileBar);
        UpdateFileHeaderLayout();
        LocalBrowserControls.Visibility = preferences.Shows(LayoutRegion.Local) ? Visibility.Visible : Visibility.Collapsed;
        RemoteBrowserControls.Visibility = preferences.Shows(LayoutRegion.Remote) ? Visibility.Visible : Visibility.Collapsed;
        LocalConfirmedPath.Visibility = preferences.Shows(LayoutRegion.Local) ? Visibility.Collapsed : Visibility.Visible;
        RemoteConfirmedPath.Visibility = preferences.Shows(LayoutRegion.Remote) ? Visibility.Collapsed : Visibility.Visible;
        SetPathDensity(FileLocalPath, preferences.Condensed(LayoutRegion.Local));
        SetPathDensity(FileRemotePath, preferences.Condensed(LayoutRegion.Remote));
        if (!showFileToolbar) FileMoreFlyout.Hide();
    }

    private static void SetPathDensity(TextBox path, bool compact)
    {
        if (compact)
        {
            path.MinHeight = 28;
            path.Padding = new Thickness(6, 2, 6, 2);
        }
        else
        {
            path.ClearValue(MinHeightProperty);
            path.ClearValue(PaddingProperty);
        }
    }

    internal void PaintLayoutSummary(string target, TerminalFileBrowser local, TerminalFileBrowser remote)
    {
        if (FileCollapsedTarget.Text != target)
        {
            FileCollapsedTarget.Text = target;
            ToolTipService.SetToolTip(FileCollapsedTarget, target);
        }
        PaintConfirmedPath(LocalConfirmedPath, "本机", local);
        PaintConfirmedPath(RemoteConfirmedPath, "远端", remote);
    }

    private static void PaintConfirmedPath(TextBlock caption, string side, TerminalFileBrowser browser)
    {
        string path = $"{side} · {(browser.HasListing ? browser.Path : "尚未读取目录")}";
        if (caption.Text == path) return;
        caption.Text = path;
        ToolTipService.SetToolTip(caption, path);
    }

    private bool exclusive;

    internal void SetExclusive(bool value)
    {
        if (exclusive == value) return;
        exclusive = value;
        UpdateExpandButton();
        UpdateFileHeaderLayout();
    }

    private void ExpandFilesPanel(object sender, RoutedEventArgs e)
    {
        if (exclusive) { owner?.ToggleFiles(sender, e); return; }
        Expanded = !Expanded;
        UpdateExpandButton();
        owner?.SizeFilePanel();
    }

    private void UpdateExpandButton()
    {
        FileExpand.Content = exclusive ? "返回终端" : Expanded ? "还原" : "放大";
        AutomationProperties.SetName(FileExpand, exclusive ? "返回终端" : Expanded ? "还原文件区" : "放大文件区");
    }

    internal void Bind(MainWindow main) => owner = main;

    private void LocalBack(object sender, RoutedEventArgs e) => owner?.LocalFileBack();
    private void LocalRefresh(object sender, RoutedEventArgs e) => owner?.LocalFileRefresh();
    private void LocalEdit(object sender, RoutedEventArgs e) => owner?.EditLocalShellFile();

    private void BrowseLocalFiles(object sender, RoutedEventArgs e)
    {
        FileMoreFlyout.Hide();
        owner?.BrowseLocalFiles(sender, e);
    }
    private void CancelFileTransfer(object sender, RoutedEventArgs e) => owner?.CancelFileTransfer(sender, e);
    private void ClickPreviewFind(object sender, RoutedEventArgs e) => owner?.ClickPreviewFind(sender, e);
    private void ClosePreview(object sender, RoutedEventArgs e) => owner?.ClosePreview(sender, e);
    private void ClosePreviewFind(object sender, RoutedEventArgs e) => owner?.ClosePreviewFind(sender, e);
    private void CopyPreviewSelection(object sender, TextControlCopyingToClipboardEventArgs e) => owner?.CopyPreviewSelection(sender, e);
    private void CopyRemoteToOtherHostClick(object sender, RoutedEventArgs e)
    {
        FileMoreFlyout.Hide();
        owner?.CopyRemoteToOtherHostClick(sender, e);
    }
    private void CreateFileDirectory(object sender, RoutedEventArgs e)
    {
        FileMoreFlyout.Hide();
        owner?.CreateFileDirectory(sender, e);
    }
    private void DeleteFileEntries(object sender, RoutedEventArgs e)
    {
        FileMoreFlyout.Hide();
        owner?.DeleteFileEntries(sender, e);
    }
    private void FileDoubleTap(object sender, DoubleTappedRoutedEventArgs e) => owner?.FileDoubleTap(sender, e);
    private void FileFilterChanged(object sender, RoutedEventArgs e) => owner?.FileFilterChanged(sender, e);
    private void FileGo(object sender, RoutedEventArgs e) => owner?.FileGo(sender, e);
    private void FileParallelModeChanged(object sender, RoutedEventArgs e) => owner?.FileParallelModeChanged(sender, e);
    private void FilePathChanging(TextBox sender, TextBoxTextChangingEventArgs e) => owner?.FilePathChanging(sender);
    private void FilePathKey(object sender, KeyRoutedEventArgs e) => owner?.FilePathKey(sender, e);
    private void FileRowMenuOpening(object sender, object e) => owner?.FileRowMenuOpening(sender, e);
    private void FileRowPointerPressed(object sender, PointerRoutedEventArgs e) => owner?.FileRowPointerPressed(sender, e);
    private void FileSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.FileSelectionChanged(sender, e);
    private void FileSortClick(object sender, RoutedEventArgs e) => owner?.FileSortClick(sender, e);
    private void FileUp(object sender, RoutedEventArgs e) => owner?.FileUp(sender, e);
    private void InsertFilePath(object sender, RoutedEventArgs e)
    {
        FileMoreFlyout.Hide();
        owner?.InsertFilePath(sender, e);
    }
    private void NextPreviewMatch(object sender, RoutedEventArgs e) => owner?.NextPreviewMatch(sender, e);
    private void OpenAdvancedLink(object sender, RoutedEventArgs e) => owner?.OpenAdvancedLink(sender, e);
    private void OpenAdvancedResolve(object sender, RoutedEventArgs e) => owner?.OpenAdvancedResolve(sender, e);
    private void OpenAdvancedSearch(object sender, RoutedEventArgs e) => owner?.OpenAdvancedSearch(sender, e);
    private void OpenAdvancedStat(object sender, RoutedEventArgs e) => owner?.OpenAdvancedStat(sender, e);
    private void OpenBatchDetailClick(object sender, RoutedEventArgs e) => owner?.OpenBatchDetailClick(sender, e);
    private void OpenSharedFileMenu(object sender, RoutedEventArgs e) => owner?.OpenSharedFileMenu(sender, e);
    private void OpenTerminalDirectory(object sender, RoutedEventArgs e) => owner?.OpenTerminalDirectory(sender, e);
    private void PreviewDirectoryMerge(object sender, RoutedEventArgs e)
    {
        FileMoreFlyout.Hide();
        owner?.PreviewDirectoryMerge(sender, e);
    }
    private void PreviewFile(object sender, RoutedEventArgs e)
    {
        FileMoreFlyout.Hide();
        owner?.PreviewFile(sender, e);
    }
    private void PreviewKey(object sender, KeyRoutedEventArgs e) => owner?.PreviewKey(sender, e);
    private void PreviewQueryChanged(object sender, TextChangedEventArgs e) => owner?.PreviewQueryChanged(sender, e);
    private void PreviewQueryCompositionEnded(TextBox sender, TextCompositionEndedEventArgs args) => owner?.PreviewQueryCompositionEnded(sender, args);
    private void PreviewQueryCompositionStarted(TextBox sender, TextCompositionStartedEventArgs args) => owner?.PreviewQueryCompositionStarted(sender, args);
    private void PreviewQueryLostFocus(object sender, RoutedEventArgs e) => owner?.PreviewQueryLostFocus(sender, e);
    private void PreviousPreviewMatch(object sender, RoutedEventArgs e) => owner?.PreviousPreviewMatch(sender, e);
    private void RenameFileEntry(object sender, RoutedEventArgs e)
    {
        FileMoreFlyout.Hide();
        owner?.RenameFileEntry(sender, e);
    }
    private void RestartFileTransfer(object sender, RoutedEventArgs e) => owner?.RestartFileTransfer(sender, e);
    private void ResumeFileTransfer(object sender, RoutedEventArgs e) => owner?.ResumeFileTransfer(sender, e);
    private void StartFileTransfer(object sender, RoutedEventArgs e) => owner?.StartFileTransfer(sender, e);
    private void TogglePreviewWrap(object sender, RoutedEventArgs e) => owner?.TogglePreviewWrap(sender, e);
    private void VerifyFileTransfer(object sender, RoutedEventArgs e) => owner?.VerifyFileTransfer(sender, e);
}
