using System;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.Windows.Storage.Pickers;
using Windows.Foundation;
using Windows.System;
using Windows.UI.Core;

namespace Agent2SSHNative;

internal sealed partial class IndependentFilesWindow
{
    private sealed record FileCopyIntent(IndependentFilesPane From, IndependentFilesPane To,
        IndependentFileLocation Origin, IndependentFileLocation Target, TerminalFileEntry[] Entries,
        long SourceView, long DestinationView, Guid HostRevision, string DaemonInstance, string? Rejection);

    private sealed class PointerCopy(FileCopyIntent intent, Pointer pointer, Point position,
        ListViewItem? multiSelectedClick)
    {
        internal FileCopyIntent Intent { get; } = intent;
        internal Pointer Pointer { get; } = pointer;
        internal Point Position { get; } = position;
        internal ListViewItem? MultiSelectedClick { get; } = multiSelectedClick;
        internal long SelectionVersion { get; set; } = intent.From.SelectionVersion;
        internal bool Started { get; set; }
        internal bool Captured { get; set; }
        internal string? BeforeHint { get; set; }
        internal string? Hint { get; set; }
    }

    private PointerCopy? pointerCopy;
    private bool pickingFiles;

    private bool CanStartCopy => !closed && owner.IndependentTransfer != null && !reviewing &&
        prompt == null && !pickingFiles;

    private IndependentFilesPane OtherPane(IndependentFilesPane pane) => ReferenceEquals(pane, left) ? right : left;

    private FileCopyIntent? CaptureCopy(IndependentFilesPane from, IndependentFilesPane to,
        TerminalFileEntry[] entries, bool picking = false)
    {
        if (ReferenceEquals(from, to) || from.HasWork || to.HasWork ||
            from.CurrentLocation is not { Client: { } client } origin || to.CurrentLocation is not { } target ||
            !ReferenceEquals(client, CurrentDaemon) || !ReferenceEquals(client, target.Client) ||
            (!picking && entries.Length == 0))
            return null;
        return new(from, to, origin, target, entries, from.ViewVersion, to.ViewVersion, owner.HostRevision(),
            MainWindow.IndependentFilesBatchInstance(client), IndependentFileCopy.Rejection(origin, target, entries));
    }

    private bool IsCopyCurrent(FileCopyIntent intent) =>
        !closed && ReferenceEquals(CurrentDaemon, intent.Origin.Client) &&
        intent.Origin == intent.From.CurrentLocation && intent.Target == intent.To.CurrentLocation &&
        owner.HostRevision() == intent.HostRevision &&
        MainWindow.IndependentFilesBatchInstance(intent.Origin.Client!) == intent.DaemonInstance &&
        intent.SourceView == intent.From.ViewVersion && intent.DestinationView == intent.To.ViewVersion &&
        !intent.From.HasWork && !intent.To.HasWork;

    internal bool CanPickLocalFiles(IndependentFilesPane from) =>
        left != null && right != null && CanStartCopy &&
        from.CurrentLocation is { Endpoint.IsRemote: false } &&
        OtherPane(from) is { CurrentLocation.Endpoint.IsRemote: true } to &&
        CaptureCopy(from, to, [], picking: true) != null;

    internal async Task PickLocalFiles(IndependentFilesPane from)
    {
        if (!CanPickLocalFiles(from) || CaptureCopy(from, OtherPane(from), [], picking: true) is not { } intent)
            return;
        var selectionVersion = from.SelectionVersion;
        ManagedFileSourceGroup[] picked;
        pickingFiles = true;
        UpdateCopyButtons();
        try
        {
            var picker = new FileOpenPicker(AppWindow.Id);
            picker.FileTypeFilter.Add("*");
            var files = await picker.PickMultipleFilesAsync();
            if (files == null || files.Count == 0) return;
            if (!IsCopyCurrent(intent) || selectionVersion != from.SelectionVersion)
                throw new InvalidOperationException("文件选择期间源或目标已变化，请重新选择。");
            var paths = files.Select(file => file.Path).ToArray();
            picked = await Task.Run(() => IndependentFileCopy.PickSources(paths), Lifetime);
        }
        catch (Exception error)
        {
            if (!closed) status.Text = $"无法加入本机文件 · {SharedCoreModel.ErrorText(error)}";
            return;
        }
        finally
        {
            pickingFiles = false;
            UpdateCopyButtons();
        }
        await Copy(intent, selectionVersion, picked);
    }

    private void BindFileDrag()
    {
        root.AddHandler(UIElement.PointerMovedEvent, new PointerEventHandler(MoveFilePointer), true);
        root.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler(ReleaseFilePointer), true);
        root.AddHandler(UIElement.PointerCanceledEvent, new PointerEventHandler(CancelFilePointer), true);
        root.AddHandler(UIElement.PointerWheelChangedEvent, new PointerEventHandler(CancelFilePointer), true);
        root.AddHandler(UIElement.PointerCaptureLostEvent, new PointerEventHandler((_, e) =>
        {
            if (ReferenceEquals(e.OriginalSource, root)) CancelFilePointer(root, e);
        }), true);
        root.AddHandler(UIElement.PointerExitedEvent, new PointerEventHandler((_, e) =>
        {
            if (pointerCopy is { Captured: false } drag && drag.Pointer.PointerId == e.Pointer.PointerId &&
                !new Rect(0, 0, root.ActualWidth, root.ActualHeight).Contains(e.GetCurrentPoint(root).Position))
                EndFilePointer(drag);
        }), true);
        root.AddHandler(UIElement.KeyDownEvent, new KeyEventHandler((_, e) =>
        {
            if (e.Key != VirtualKey.Escape || pointerCopy is not { Started: true } drag) return;
            EndFilePointer(drag);
            e.Handled = true;
        }), true);
        Activated += (_, e) =>
        {
            if (e.WindowActivationState == WindowActivationState.Deactivated && pointerCopy is { } drag)
                EndFilePointer(drag);
        };
    }

    internal void PressFileRow(IndependentFilesPane from, ListViewItem item, TerminalFileEntry entry,
        PointerRoutedEventArgs e)
    {
        if (e.Pointer.PointerDeviceType != PointerDeviceType.Mouse ||
            ModifierDown(VirtualKey.Control) || ModifierDown(VirtualKey.Shift)) return;
        var point = e.GetCurrentPoint(root);
        if (point.Properties.PointerUpdateKind != PointerUpdateKind.LeftButtonPressed) return;
        if (pointerCopy is { } prior) EndFilePointer(prior);
        if (!CanStartCopy || from.CurrentLocation is not { } location) return;
        var entries = FileDragSnapshot.PickRows(entry, from.Selected, location.Endpoint.IsRemote);
        if (CaptureCopy(from, OtherPane(from), entries) is not { } intent) return;
        // Delay collapse of an existing multi-selection until this press turns into a click.
        var multiSelectedClick = entries.Length > 1 ? item : null;
        pointerCopy = new(intent, e.Pointer, point.Position, multiSelectedClick);
        if (multiSelectedClick != null) e.Handled = true;
    }

    private static bool ModifierDown(VirtualKey key) =>
        (InputKeyboardSource.GetKeyStateForCurrentThread(key) & CoreVirtualKeyStates.Down) != 0;

    private void MoveFilePointer(object sender, PointerRoutedEventArgs e)
    {
        if (pointerCopy is not { } drag || drag.Pointer.PointerId != e.Pointer.PointerId) return;
        var point = e.GetCurrentPoint(root);
        if (!point.Properties.IsLeftButtonPressed)
        {
            EndFilePointer(drag);
            return;
        }
        if (!drag.Started)
        {
            if (!FileDragSnapshot.CrossedThreshold(drag.Position.X, point.Position.X)) return;
            var from = drag.Intent.From;
            if (drag.SelectionVersion != from.SelectionVersion && !drag.Intent.Entries.SequenceEqual(from.Selected))
            {
                EndFilePointer(drag);
                status.Text = "拖放已失效：源选择已变化。";
                return;
            }
            drag.Started = true;
            drag.SelectionVersion = from.SelectionVersion;
            drag.BeforeHint = status.Text;
            drag.Captured = root.CapturePointer(e.Pointer);
        }
        bool current = CanStartCopy && IsCopyCurrent(drag.Intent) &&
            drag.SelectionVersion == drag.Intent.From.SelectionVersion;
        string hint = !current ? "拖放已失效：源、目标、选择或服务已变化。" :
            drag.Intent.Rejection ?? (IsDropTarget(drag.Intent.To, point.Position)
                ? $"释放鼠标以预览复制 · {drag.Intent.Entries.Length} 项"
                : singlePane ? $"拖到另一栏的端点摘要 · {drag.Intent.Entries.Length} 项"
                    : $"拖到另一栏的文件列表 · {drag.Intent.Entries.Length} 项");
        if (drag.Hint != hint) status.Text = drag.Hint = hint;
        e.Handled = true;
    }

    private async void ReleaseFilePointer(object sender, PointerRoutedEventArgs e)
    {
        if (pointerCopy is not { } drag || drag.Pointer.PointerId != e.Pointer.PointerId) return;
        var point = e.GetCurrentPoint(root);
        if (point.Properties.IsLeftButtonPressed) return;
        EndFilePointer(drag);
        if (!drag.Started)
        {
            if (drag.MultiSelectedClick is { } item && IsCopyCurrent(drag.Intent))
                drag.Intent.From.SelectClickedRow(item);
            return;
        }

        e.Handled = true;
        if (!IsDropTarget(drag.Intent.To, point.Position))
        {
            status.Text = singlePane ? "请拖到另一栏的端点摘要。已取消拖放。" :
                "请拖到另一栏的文件列表。已取消拖放。";
            return;
        }
        await Copy(drag.Intent, drag.SelectionVersion);
    }

    private void CancelFilePointer(object sender, PointerRoutedEventArgs e)
    {
        if (pointerCopy is { } drag && drag.Pointer.PointerId == e.Pointer.PointerId) EndFilePointer(drag);
    }

    private void EndFilePointer(PointerCopy drag)
    {
        pointerCopy = null;
        if (drag.Captured) root.ReleasePointerCapture(drag.Pointer);
        if (drag.Hint != null && drag.Hint == status.Text) status.Text = drag.BeforeHint ?? "";
    }
}
