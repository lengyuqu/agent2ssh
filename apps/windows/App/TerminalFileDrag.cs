using System;
using System.IO;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private sealed class FilePointerDrag(Pointer pointer, Point origin, ulong timestamp, FileDragSnapshot snapshot)
    {
        internal Pointer Pointer { get; } = pointer;
        internal Point Origin { get; } = origin;
        internal ulong Timestamp { get; } = timestamp;
        internal FileDragSnapshot Snapshot { get; } = snapshot;
        internal bool Started { get; set; }
        internal bool Captured { get; set; }
    }

    private FilePointerDrag? filePointerDrag;
    private string? fileDragHint;

    private void BindFileDrag()
    {
        // Listen at the root even when a list row or its ScrollViewer handles the routed event.
        // Keeping capture in this window also works when Windows does not enable system drag/drop.
        Root.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler(FileRowPointerPressed), true);
        Root.AddHandler(UIElement.PointerMovedEvent, new PointerEventHandler(FilePointerMoved), true);
        Root.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler(FilePointerReleased), true);
        Root.AddHandler(UIElement.PointerCanceledEvent, new PointerEventHandler(FilePointerCanceled), true);
        Root.AddHandler(UIElement.PointerWheelChangedEvent, new PointerEventHandler(FilePointerCanceled), true);
        Root.AddHandler(UIElement.PointerCaptureLostEvent, new PointerEventHandler((_, e) =>
        {
            if (ReferenceEquals(e.OriginalSource, Root)) FilePointerCanceled(Root, e);
        }), true);
        Root.AddHandler(UIElement.PointerExitedEvent, new PointerEventHandler((_, e) =>
        {
            if (filePointerDrag is { Captured: false } drag && drag.Pointer.PointerId == e.Pointer.PointerId &&
                !new Rect(0, 0, Root.ActualWidth, Root.ActualHeight).Contains(e.GetCurrentPoint(Root).Position))
                EndFilePointerDrag(drag);
        }), true);
        Root.AddHandler(UIElement.KeyDownEvent, new KeyEventHandler((_, e) =>
        {
            if (e.Key != VirtualKey.Escape || filePointerDrag is not { Started: true } drag) return;
            EndFilePointerDrag(drag);
            e.Handled = true;
        }), true);
        Activated += (_, e) =>
        {
            if (e.WindowActivationState == WindowActivationState.Deactivated && filePointerDrag is { } drag)
                EndFilePointerDrag(drag);
        };
    }

    internal void FileRowPointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (e.Pointer.PointerDeviceType != PointerDeviceType.Mouse || currentPane is not { } tab) return;
        var point = e.GetCurrentPoint(Root);
        if (point.Properties.PointerUpdateKind != PointerUpdateKind.LeftButtonPressed) return;
        if (filePointerDrag is { } prior)
        {
            // The same press reaches the row template first, then the root. Keep the selection
            // the row saw before the ListView's built-in selection handler.
            if (prior.Pointer.PointerId == e.Pointer.PointerId && prior.Timestamp == point.Timestamp) return;
            EndFilePointerDrag(prior);
        }
        if (FileDropSide(point.Position) is not bool remote) return;
        var source = remote ? FileRemoteList : FileLocalList;
        TerminalFileEntry? row = null;
        for (var item = sender is FrameworkElement { DataContext: TerminalFileEntry } element
                ? element : e.OriginalSource as DependencyObject;
            item is UIElement; item = VisualTreeHelper.GetParent(item))
        {
            if (item is FrameworkElement { DataContext: TerminalFileEntry entry }) row ??= entry;
            if (item is ListViewItem { Content: TerminalFileEntry content }) row ??= content;
            if (!ReferenceEquals(item, source)) continue;
            if (row == null || CurrentFileBinding(tab) is not { } binding) return;
            var files = tab.Files;
            if (!files.Local.Settled || !files.Remote.Settled || files.Working) return;
            var entries = FileDragSnapshot.PickRows(row, SelectedFiles(source), remote);
            var snapshot = new FileDragSnapshot(binding, filePanelRevision, !remote,
                files.Local.Path, files.Remote.Path, files.Local.Revision, files.Remote.Revision, entries);
            filePointerDrag = new(e.Pointer, point.Position, point.Timestamp, snapshot);
            return;
        }
    }

    private void FilePointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (filePointerDrag is not { } drag || drag.Pointer.PointerId != e.Pointer.PointerId) return;
        var point = e.GetCurrentPoint(Root);
        if (!point.Properties.IsLeftButtonPressed)
        {
            EndFilePointerDrag(drag);
            return;
        }
        if (!drag.Started)
        {
            if (!FileDragSnapshot.CrossedThreshold(drag.Origin.X, point.Position.X)) return;
            if (currentPane is not { } tab)
            {
                EndFilePointerDrag(drag);
                return;
            }
            if (FileDragRejection(tab, drag.Snapshot, drag.Snapshot.Upload) is { } blocked)
            {
                EndFilePointerDrag(drag);
                ReportFileStatus(tab, blocked);
                return;
            }
            drag.Started = true;
            drag.Captured = Root.CapturePointer(e.Pointer);
        }
        var target = FileDropSide(point.Position);
        var recheck = currentPane is { } activePane ? FileDragRejection(activePane, drag.Snapshot, drag.Snapshot.Upload)
            : "拖放已失效：文件窗格已关闭。";
        bool allowed = recheck == null && target == drag.Snapshot.Upload;
        string direction = drag.Snapshot.Upload ? "上传到远端" : "下载到本机";
        UpdateFileDragHint(allowed ? target : null, recheck ?? (allowed
            ? $"释放鼠标以{direction} · {drag.Snapshot.Entries.Length} 项"
            : $"拖到另一栏以{direction} · {drag.Snapshot.Entries.Length} 项"));
        e.Handled = true;
    }

    private async void FilePointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (filePointerDrag is not { } drag || drag.Pointer.PointerId != e.Pointer.PointerId) return;
        if (e.GetCurrentPoint(Root).Properties.IsLeftButtonPressed) return;
        var target = drag.Started ? FileDropSide(e.GetCurrentPoint(Root).Position) : null;
        EndFilePointerDrag(drag);
        if (!drag.Started) return;
        e.Handled = true;
        if (currentPane is not { } tab) return;
        if (FileDragRejection(tab, drag.Snapshot, target ?? drag.Snapshot.Upload) is { } blocked)
        {
            ReportFileStatus(tab, blocked);
            return;
        }
        if (target == null)
        {
            ReportFileStatus(tab, "未投放到文件列表，已取消拖放。");
            return;
        }
        await StartFileTransfer(tab, drag.Snapshot.Upload, drag.Snapshot.Entries, drag.Snapshot);
    }

    private void FilePointerCanceled(object sender, PointerRoutedEventArgs e)
    {
        if (filePointerDrag is { } drag && drag.Pointer.PointerId == e.Pointer.PointerId) EndFilePointerDrag(drag);
    }

    private void EndFilePointerDrag(FilePointerDrag drag)
    {
        filePointerDrag = null;
        if (drag.Captured) Root.ReleasePointerCapture(drag.Pointer);
        UpdateFileDragHint(null, null);
    }

    private bool? FileDropSide(Point point)
    {
        if (previewOpen || currentPane is not { } tab || !FilesVisible(tab) || !Contains(FilesPanel, point))
            return null;
        if (Contains(FileRemoteList, point)) return true;
        if (Contains(FileLocalList, point)) return false;
        return null;

        bool Contains(FrameworkElement element, Point position) =>
            element.Visibility == Visibility.Visible && element.IsHitTestVisible &&
            element.ActualWidth > 0 && element.ActualHeight > 0 &&
            element.TransformToVisual(Root).TransformBounds(new Rect(0, 0,
                element.ActualWidth, element.ActualHeight)).Contains(position);
    }

    private void UpdateFileDragHint(bool? remote, string? hint)
    {
        FileLocalDropOutline.Visibility = remote == false ? Visibility.Visible : Visibility.Collapsed;
        FileRemoteDropOutline.Visibility = remote == true ? Visibility.Visible : Visibility.Collapsed;
        if (fileDragHint == hint) return;
        fileDragHint = hint;
        if (currentPane is { } tab && FilesVisible(tab)) UpdateFileActions(tab);
    }

    private string? FileDragRejection(TerminalPane tab, FileDragSnapshot drag, bool targetRemote) =>
        drag.Rejection(targetRemote, filePanelRevision, FilesVisible(tab) ? CurrentFileBinding(tab) : null, tab.Files);

    private void RequireFileDrag(TerminalPane tab, FileDragSnapshot? drag)
    {
        if (drag != null && FileDragRejection(tab, drag, drag.Upload) is { } blocked)
            throw new IOException(blocked);
    }
}
