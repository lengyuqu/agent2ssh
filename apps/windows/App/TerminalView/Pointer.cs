using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private (int Start, int End)? selection;
    private int? anchor;
    private bool reporting;

    private void BindPointer()
    {
        Surface.PointerWheelChanged += (_, e) =>
        {
            int delta = Math.Sign(e.GetCurrentPoint(Surface).Properties.MouseWheelDelta);
            if (Held(VirtualKey.Control)) ChangeFont(fontSize + delta);
            else if (frame != null) ScrollTo(frame.Offset - delta * 3);
            e.Handled = true;
        };
        Surface.PointerPressed += (_, e) =>
        {
            var point = e.GetCurrentPoint(Surface);
            if (terminal == null || frame == null || !point.Properties.IsLeftButtonPressed) return;
            FocusTerminal();
            selection = null;
            reporting = (remote == null ? mouse : remote.Writable && terminal.MouseTracking && MouseMode.IsChecked != true)
                && !Held(VirtualKey.Shift);
            if (reporting) ReportButton(true, point.Position);
            else anchor = Hit(point.Position);
            Surface.CapturePointer(e.Pointer);
            Preview.Invalidate();
            e.Handled = true;
        };
        Surface.PointerMoved += (_, e) =>
        {
            UpdateSelection(e.GetCurrentPoint(Surface).Position);
        };
        Surface.PointerReleased += (_, e) =>
        {
            if (reporting) ReportButton(false, e.GetCurrentPoint(Surface).Position);
            else UpdateSelection(e.GetCurrentPoint(Surface).Position);
            reporting = false;
            anchor = null;
            Surface.ReleasePointerCapture(e.Pointer);
        };
        Surface.PointerCaptureLost += (_, _) => { anchor = null; reporting = false; };
    }

    private void UpdateSelection(Point position)
    {
        if (anchor == null || frame == null) return;
        int end = Hit(position);
        if (end == anchor && selection == null) return;
        int first = Math.Min(anchor.Value, end), last = Math.Max(anchor.Value, end);
        CellWidth Width(int i) => frame.Rows[i / columns - frame.Offset][i % columns].Width;
        if (Width(first) == CellWidth.Tail) first--;
        if (Width(last) == CellWidth.Wide) last++;
        selection = (first, last);
        Preview.Invalidate();
    }

    private int Hit(Point position)
    {
        int x = Math.Clamp((int)(position.X / cellWidth), 0, columns - 1);
        int y = Math.Clamp((int)(position.Y / cellHeight), 0, rows - 1);
        return (frame!.Offset + y) * columns + x;
    }

    private void ReportButton(bool down, Point point)
    {
        if (terminal != null)
            Capture("鼠标", terminal.LeftButton(down, (float)(point.X * scale), (float)(point.Y * scale), cellWidthPx, cellHeightPx));
    }

    private void OnScroll(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (!updatingHistory) ScrollTo((int)Math.Round(e.NewValue));
    }

    private void ScrollTo(int offset)
    {
        if (terminal == null || frame == null) return;
        anchor = null;
        terminal.ScrollTo(Math.Clamp(offset, 0, frame.History));
        Refresh();
    }

    private void Copy(object sender, RoutedEventArgs e)
    {
        FocusTerminal();
        if (terminal == null || selection is not { } range) { Bytes.Text = "请先拖选终端文本"; return; }
        try
        {
            string text = terminal.SelectScreen((ushort)(range.Start % columns), (uint)(range.Start / columns),
                (ushort)(range.End % columns), (uint)(range.End / columns));
            var data = new DataPackage();
            data.SetText(text);
            Clipboard.SetContent(data);
            Bytes.Text = "已复制选区";
        }
        catch (Exception error) { Bytes.Text = error.Message; }
    }
}
