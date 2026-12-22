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
            if (!point.Properties.IsLeftButtonPressed) return;
            if (pane != currentPane) ActivatePane(pane);
            if (pane != currentPane) return;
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

    private int copyGeneration;

    /// <summary>PW22 / F23. Every terminal copy entry (Ctrl+Shift+C, toolbar, title menu) ends
    /// here. The text only reaches the clipboard after the daemon's copy-redaction endpoint
    /// returns `redacted`; any failure keeps the existing clipboard and says so. A stale reply
    /// from an earlier copy or another pane is discarded instead of overwriting a newer copy.</summary>
    private async void Copy(object sender, RoutedEventArgs e)
    {
        FocusTerminal();
        if (terminal == null || selection is not { } range) { Bytes.Text = "请先拖选终端文本"; return; }
        string text;
        try
        {
            text = terminal.SelectScreen((ushort)(range.Start % columns), (uint)(range.Start / columns),
                (ushort)(range.End % columns), (uint)(range.End / columns));
        }
        catch (Exception error) { Bytes.Text = error.Message; return; }
        int generation = ++copyGeneration;
        var pane = currentPane;
        var source = client;
        if (source == null || !source.Supports("redact.clipboard"))
        {
            Bytes.Text = "未复制：当前 daemon 不支持复制脱敏（redact.clipboard）；剪贴板保持不变，不会静默复制原文。";
            return;
        }
        Bytes.Text = "正在按复制脱敏规则处理选区…";
        try
        {
            var result = await source.RedactClipboard(text, System.Threading.CancellationToken.None);
            if (closed || generation != copyGeneration || currentPane != pane || client != source)
            {
                if (!closed && generation == copyGeneration)
                    Bytes.Text = "复制已取消：窗格或 daemon 已切换；剪贴板保持不变。";
                return;
            }
            var data = new DataPackage();
            data.SetText(result.Redacted);
            Clipboard.SetContent(data);
            Bytes.Text = result.Redacted == text
                ? "已复制选区（已按复制脱敏规则检查，文本未变化）"
                : "已复制选区（已按复制脱敏规则替换敏感内容）";
        }
        catch (Exception error)
        {
            if (!closed && generation == copyGeneration && currentPane == pane && client == source)
                Bytes.Text = $"复制已取消：脱敏失败（{error.Message}）；未写入剪贴板，剪贴板保持不变。";
        }
    }
}
