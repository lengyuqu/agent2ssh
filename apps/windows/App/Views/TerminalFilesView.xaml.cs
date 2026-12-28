using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative.Views;

public sealed partial class TerminalFilesView : UserControl
{
    private MainWindow? owner;

    public TerminalFilesView() => InitializeComponent();

    internal void Bind(MainWindow main) => owner = main;

    private void BrowseLocalFiles(object sender, RoutedEventArgs e) => owner?.BrowseLocalFiles(sender, e);
    private void CancelFileTransfer(object sender, RoutedEventArgs e) => owner?.CancelFileTransfer(sender, e);
    private void ClickPreviewFind(object sender, RoutedEventArgs e) => owner?.ClickPreviewFind(sender, e);
    private void ClosePreview(object sender, RoutedEventArgs e) => owner?.ClosePreview(sender, e);
    private void ClosePreviewFind(object sender, RoutedEventArgs e) => owner?.ClosePreviewFind(sender, e);
    private void CopyPreviewSelection(object sender, TextControlCopyingToClipboardEventArgs e) => owner?.CopyPreviewSelection(sender, e);
    private void CopyRemoteToOtherHostClick(object sender, RoutedEventArgs e) => owner?.CopyRemoteToOtherHostClick(sender, e);
    private void CreateFileDirectory(object sender, RoutedEventArgs e) => owner?.CreateFileDirectory(sender, e);
    private void DeleteFileEntries(object sender, RoutedEventArgs e) => owner?.DeleteFileEntries(sender, e);
    private void FileDoubleTap(object sender, DoubleTappedRoutedEventArgs e) => owner?.FileDoubleTap(sender, e);
    private void FileFilterChanged(object sender, RoutedEventArgs e) => owner?.FileFilterChanged(sender, e);
    private void FileGo(object sender, RoutedEventArgs e) => owner?.FileGo(sender, e);
    private void FileParallelModeChanged(object sender, RoutedEventArgs e) => owner?.FileParallelModeChanged(sender, e);
    private void FilePathChanged(object sender, TextChangedEventArgs e) => owner?.FilePathChanged(sender, e);
    private void FilePathKey(object sender, KeyRoutedEventArgs e) => owner?.FilePathKey(sender, e);
    private void FileRowMenuOpening(object sender, object e) => owner?.FileRowMenuOpening(sender, e);
    private void FileRowPointerPressed(object sender, PointerRoutedEventArgs e) => owner?.FileRowPointerPressed(sender, e);
    private void FileSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.FileSelectionChanged(sender, e);
    private void FileSortClick(object sender, RoutedEventArgs e) => owner?.FileSortClick(sender, e);
    private void FileUp(object sender, RoutedEventArgs e) => owner?.FileUp(sender, e);
    private void InsertFilePath(object sender, RoutedEventArgs e) => owner?.InsertFilePath(sender, e);
    private void NextPreviewMatch(object sender, RoutedEventArgs e) => owner?.NextPreviewMatch(sender, e);
    private void OpenAdvancedLink(object sender, RoutedEventArgs e) => owner?.OpenAdvancedLink(sender, e);
    private void OpenAdvancedResolve(object sender, RoutedEventArgs e) => owner?.OpenAdvancedResolve(sender, e);
    private void OpenAdvancedSearch(object sender, RoutedEventArgs e) => owner?.OpenAdvancedSearch(sender, e);
    private void OpenAdvancedStat(object sender, RoutedEventArgs e) => owner?.OpenAdvancedStat(sender, e);
    private void OpenBatchDetailClick(object sender, RoutedEventArgs e) => owner?.OpenBatchDetailClick(sender, e);
    private void OpenSharedFileMenu(object sender, RoutedEventArgs e) => owner?.OpenSharedFileMenu(sender, e);
    private void OpenTerminalDirectory(object sender, RoutedEventArgs e) => owner?.OpenTerminalDirectory(sender, e);
    private void PreviewDirectoryMerge(object sender, RoutedEventArgs e) => owner?.PreviewDirectoryMerge(sender, e);
    private void PreviewFile(object sender, RoutedEventArgs e) => owner?.PreviewFile(sender, e);
    private void PreviewKey(object sender, KeyRoutedEventArgs e) => owner?.PreviewKey(sender, e);
    private void PreviewQueryChanged(object sender, TextChangedEventArgs e) => owner?.PreviewQueryChanged(sender, e);
    private void PreviewQueryCompositionEnded(TextBox sender, TextCompositionEndedEventArgs args) => owner?.PreviewQueryCompositionEnded(sender, args);
    private void PreviewQueryCompositionStarted(TextBox sender, TextCompositionStartedEventArgs args) => owner?.PreviewQueryCompositionStarted(sender, args);
    private void PreviewQueryLostFocus(object sender, RoutedEventArgs e) => owner?.PreviewQueryLostFocus(sender, e);
    private void PreviousPreviewMatch(object sender, RoutedEventArgs e) => owner?.PreviousPreviewMatch(sender, e);
    private void RenameFileEntry(object sender, RoutedEventArgs e) => owner?.RenameFileEntry(sender, e);
    private void RestartFileTransfer(object sender, RoutedEventArgs e) => owner?.RestartFileTransfer(sender, e);
    private void ResumeFileTransfer(object sender, RoutedEventArgs e) => owner?.ResumeFileTransfer(sender, e);
    private void StartFileTransfer(object sender, RoutedEventArgs e) => owner?.StartFileTransfer(sender, e);
    private void TogglePreviewWrap(object sender, RoutedEventArgs e) => owner?.TogglePreviewWrap(sender, e);
    private void VerifyFileTransfer(object sender, RoutedEventArgs e) => owner?.VerifyFileTransfer(sender, e);
}
