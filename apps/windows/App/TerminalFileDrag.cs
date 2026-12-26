using System;
using System.IO;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private const string FileDragFormat = "Agent2SSH.TerminalFileDrag";
    private (ListView List, TerminalPane Pane, TerminalFileEntry Row, TerminalFileEntry[] Entries)? fileDragPress;
    private FileDragSnapshot? fileDrag;

    private void FileRowPointerPressed(object sender, PointerRoutedEventArgs e)
    {
        fileDragPress = null;
        if (sender is not FrameworkElement { DataContext: TerminalFileEntry row } element ||
            !e.GetCurrentPoint(element).Properties.IsLeftButtonPressed ||
            currentPane is not { } tab || !FilesVisible(tab)) return;
        // This template child gets PointerPressed before the ListViewItem can change selection.
        for (DependencyObject? parent = element; parent != null; parent = VisualTreeHelper.GetParent(parent))
        {
            if (parent is not ListView list) continue;
            bool remote = ReferenceEquals(list, FileRemoteList);
            fileDragPress = (list, tab, row, FileDragSnapshot.PickRows(row, SelectedFiles(list), remote));
            return;
        }
    }

    private void FileRowDragStarting(UIElement sender, DragStartingEventArgs e)
    {
        var press = fileDragPress;
        fileDragPress = null;
        if (press is not { } start || fileDrag != null ||
            sender is not FrameworkElement { DataContext: TerminalFileEntry row } || row != start.Row ||
            !FilesVisible(start.Pane) || CurrentFileBinding(start.Pane) is not { } binding)
        {
            e.Cancel = true;
            return;
        }
        var files = start.Pane.Files;
        bool upload = ReferenceEquals(start.List, FileLocalList);
        var drag = new FileDragSnapshot(Guid.NewGuid(), binding, filePanelRevision, upload,
            files.Local.Path, files.Remote.Path, files.Local.Revision, files.Remote.Revision, start.Entries);
        if (drag.Rejection(upload, filePanelRevision, binding, files) is { } blocked)
        {
            ReportFileStatus(start.Pane, blocked);
            e.Cancel = true;
            return;
        }
        fileDrag = drag;
        e.AllowedOperations = DataPackageOperation.Copy;
        e.Data.SetData(FileDragFormat, drag.Id.ToString("D"));
    }

    private void FileRowDropCompleted(UIElement sender, DropCompletedEventArgs e) => fileDrag = null;

    private string? FileDragRejection(TerminalPane tab, FileDragSnapshot drag, bool targetRemote) =>
        drag.Rejection(targetRemote, filePanelRevision, FilesVisible(tab) ? CurrentFileBinding(tab) : null, tab.Files);

    private void RequireFileDrag(TerminalPane tab, FileDragSnapshot? drag)
    {
        if (drag != null && FileDragRejection(tab, drag, drag.Upload) is { } blocked)
            throw new IOException(blocked);
    }

    private void FileDragOver(object sender, DragEventArgs e)
    {
        e.AcceptedOperation = DataPackageOperation.None;
        if (!e.DataView.Contains(FileDragFormat) || fileDrag is not { } drag || currentPane is not { } tab) return;
        bool remote = ReferenceEquals(sender, FileRemoteList);
        if (FileDragRejection(tab, drag, remote) is { } blocked)
        {
            if (drag.Upload == remote && tab.Files.Status != blocked) ReportFileStatus(tab, blocked);
            return;
        }
        e.AcceptedOperation = DataPackageOperation.Copy;
        e.DragUIOverride.Caption = remote ? "上传到远端目录" : "下载到本机目录";
        e.Handled = true;
    }

    private async void FileDrop(object sender, DragEventArgs e)
    {
        if (!e.DataView.Contains(FileDragFormat) || fileDrag is not { } drag || currentPane is not { } tab) return;
        bool remote = ReferenceEquals(sender, FileRemoteList);
        var deferral = e.GetDeferral();
        bool accepted = false;
        try
        {
            var token = await e.DataView.GetDataAsync(FileDragFormat);
            if (fileDrag != drag || token is not string id || id != drag.Id.ToString("D")) return;
            if (FileDragRejection(tab, drag, remote) is { } blocked)
            {
                ReportFileStatus(tab, blocked);
                return;
            }
            fileDrag = null;
            accepted = true;
            e.AcceptedOperation = DataPackageOperation.Copy;
            e.Handled = true;
        }
        catch (Exception error)
        {
            ReportFileStatus(tab, $"无法读取拖放 · {error.Message}");
        }
        finally { deferral.Complete(); }
        if (accepted) await StartFileTransfer(tab, drag.Upload, drag.Entries, drag);
    }
}
