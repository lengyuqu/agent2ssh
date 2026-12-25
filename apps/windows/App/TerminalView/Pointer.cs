using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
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
    private Point mousePosition;

    private void BindPointer(Grid surface, TerminalPane? pane)
    {
        surface.PointerWheelChanged += (_, e) =>
        {
            if (pane != currentPane) ActivatePane(pane);
            if (pane != currentPane) return;
            int delta = Math.Sign(e.GetCurrentPoint(surface).Properties.MouseWheelDelta);
            if (Held(VirtualKey.Control)) ChangeFont(fontSize + delta);
            else if (frame != null) ScrollTo(frame.Offset - delta * 3);
            e.Handled = true;
        };
        surface.PointerPressed += (_, e) =>
        {
            var point = e.GetCurrentPoint(surface);
            mousePosition = point.Position;
            if (!point.Properties.IsLeftButtonPressed) return;
            if (pane != currentPane) ActivatePane(pane);
            if (pane != currentPane) return;
            if (commandPanelMode != null) CloseCommandPanels(false);
            if (terminal == null || frame == null) return;
            FocusTerminal();
            selection = null;
            reporting = (remote == null ? mouse : remote.Writable && terminal.MouseTracking && MouseMode.IsChecked != true)
                && !Held(VirtualKey.Shift);
            if (reporting) ReportButton(true, mousePosition = point.Position);
            else anchor = Hit(point.Position);
            surface.CapturePointer(e.Pointer);
            Preview.Invalidate();
            e.Handled = true;
        };
        surface.PointerMoved += (_, e) =>
        {
            if (pane != currentPane) return;
            mousePosition = e.GetCurrentPoint(surface).Position;
            UpdateSelection(mousePosition);
        };
        surface.PointerReleased += (_, e) =>
        {
            if (pane != currentPane) return;
            if (reporting) ReportButton(false, e.GetCurrentPoint(surface).Position);
            else UpdateSelection(e.GetCurrentPoint(surface).Position);
            reporting = false;
            anchor = null;
            surface.ReleasePointerCapture(e.Pointer);
        };
        surface.PointerCaptureLost += (_, _) => { if (pane == currentPane) ResetPointerGesture(); };
    }

    private void EndPointerGesture()
    {
        ResetPointerGesture();
        Surface.ReleasePointerCaptures();
    }

    private void ResetPointerGesture()
    {
        if (reporting && (remote == null || remote.Writable)) ReportButton(false, mousePosition);
        reporting = false;
        anchor = null;
    }

    private void UpdateSelection(Point position)
    {
        if (anchor == null || frame == null) return;
        int end = Hit(position);
        if (end == anchor && selection == null) return;
        int first = Math.Min(anchor.Value, end), last = Math.Max(anchor.Value, end);
        CellWidth Width(int i)
        {
            int rawY = i / columns, x = i % columns;
            int visY = frame.RawRows != null ? Array.FindIndex(frame.RawRows, r => r == rawY) : rawY - frame.Offset;
            return visY >= 0 && visY < frame.Rows.Length ? frame.Rows[visY][x].Width : CellWidth.Narrow;
        }
        if (Width(first) == CellWidth.Tail) first--;
        if (Width(last) == CellWidth.Wide) last++;
        selection = (first, last);
        Preview.Invalidate();
    }

    private int Hit(Point position)
    {
        int x = Math.Clamp((int)(position.X / cellWidth), 0, columns - 1);
        int y = Math.Clamp((int)(position.Y / cellHeight), 0, rows - 1);
        int rawRow = frame!.RawRows != null && y < frame.RawRows.Length ? frame.RawRows[y] : frame.Offset + y;
        return rawRow * columns + x;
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

    /// <summary>Selection copy always passes through /redact/clipboard via the shared
    /// fail-closed coordinator; folded body rows are already excluded by SelectScreen.</summary>
    private async void Copy(object sender, RoutedEventArgs e)
    {
        if (commandPanelMode != null) CloseCommandPanels(false);
        FocusTerminal();
        if (terminal == null || selection is not { } range) { Bytes.Text = "请先拖选终端文本"; return; }
        string text;
        try
        {
            text = terminal.SelectScreen((ushort)(range.Start % columns), (uint)(range.Start / columns),
                (ushort)(range.End % columns), (uint)(range.End / columns));
        }
        catch (Exception error) { Bytes.Text = error.Message; return; }

        Guid sourceId = CopySourceIdFor(terminal);
        Bytes.Text = "正在按复制脱敏规则处理选区…";
        var result = await CopyRedactedTextAsync(text, sourceId);
        if (!closed && result.Status != ClipboardCopyStatus.Superseded)
            Bytes.Text = result.Status == ClipboardCopyStatus.Copied
                ? $"已复制选区（{result.Message}）"
                : result.Message;
    }
}
