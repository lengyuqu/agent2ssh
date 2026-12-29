using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Text;
using Microsoft.Graphics.Canvas.UI;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.UI;
using Windows.UI.Text;

namespace Agent2SSHNative;

internal sealed class Renderer : IDisposable
{
    private static Color Rgb(int value) => Color.FromArgb(255, (byte)(value >> 16), (byte)(value >> 8), (byte)value);
    private static ArgbColor ToArgb(Color c) => new(c.A, c.R, c.G, c.B);
    internal static Color TerminalBackground => UiTheme.ActiveTerminalPalette.Background.ToWinColor();
    internal static Color TerminalForeground => UiTheme.ActiveTerminalPalette.Foreground.ToWinColor();
    internal static Color TerminalAccent => UiTheme.ActiveTerminalPalette.Cursor.ToWinColor();

    private static Color Resolve(string? value, Color fallback, TerminalPalette palette)
    {
        if (value == null) return fallback;
        if (value[0] == '#') return Rgb(int.Parse(value.AsSpan(1), NumberStyles.HexNumber));
        int index = int.Parse(value.AsSpan(6), CultureInfo.InvariantCulture);
        if (index < 16) return palette.AnsiColor(index).ToWinColor();
        if (index >= 232) return Rgb((8 + (index - 232) * 10) * 0x010101);
        static byte Channel(int i) => (byte)(i == 0 ? 0 : 55 + i * 40);
        int n = index - 16;
        return Color.FromArgb(255, Channel(n / 36), Channel(n / 6 % 6), Channel(n % 6));
    }

    private CanvasRenderTarget? image;
    private VtCell[][]? presented;
    private TerminalPalette? lastPalette;
    private readonly Dictionary<(int Size, int Style), CanvasTextFormat> fonts = new();
    private readonly Dictionary<(int Size, int Lines, int Columns), (string Label, float Width)> foldBadges = new();

    public void Dispose()
    {
        image?.Dispose();
        image = null;
        presented = null;
        lastPalette = null;
        foreach (var font in fonts.Values) font.Dispose();
        fonts.Clear();
        foldBadges.Clear();
    }

    private CanvasTextFormat Font(int size, int style)
    {
        if (!fonts.TryGetValue((size, style), out var font))
        {
            fonts[(size, style)] = font = new CanvasTextFormat
            {
                FontFamily = "Cascadia Mono",
                FontSize = size,
                FontWeight = (style & 1) != 0 ? FontWeights.Bold : FontWeights.Normal,
                FontStyle = (style & 2) != 0 ? FontStyle.Italic : FontStyle.Normal,
                VerticalAlignment = CanvasVerticalAlignment.Center,
                WordWrapping = CanvasWordWrapping.NoWrap,
                Options = CanvasDrawTextOptions.EnableColorFont | CanvasDrawTextOptions.Clip
            };
        }
        return font;
    }

    internal void Draw(CanvasControl canvas, CanvasDrawingSession dc, VtFrame frame, int size, float w, float h,
        (int Start, int End)? selection, bool focused, string preedit)
    {
        var palette = UiTheme.ActiveTerminalPalette;
        if (!Equals(lastPalette, palette))
        {
            presented = null;
            lastPalette = palette;
        }
        var background = palette.Background.ToWinColor();
        var foreground = palette.Foreground.ToWinColor();
        var accent = palette.Cursor.ToWinColor();
        var selRaw = palette.SelectionBackground;
        var selectionBg = Color.FromArgb(palette.IsLightBackground ? (byte)155 : (byte)130, selRaw.R, selRaw.G, selRaw.B);
        var highlightFill = Color.FromArgb(palette.IsLightBackground ? (byte)36 : (byte)42, accent.R, accent.G, accent.B);
        var highlightStroke = Color.FromArgb(palette.IsLightBackground ? (byte)185 : (byte)220, accent.R, accent.G, accent.B);
        var badgeBg = palette.IsLightBackground ? Color.FromArgb(240, 232, 238, 246) : Color.FromArgb(235, 27, 48, 62);

        image ??= new CanvasRenderTarget(canvas, frame.Columns * w, frame.Rows.Length * h, canvas.Dpi);
        using (var layer = image.CreateDrawingSession())
        {
            for (int y = 0; y < frame.Rows.Length; y++)
            {
                var row = frame.Rows[y];
                if (presented != null && ReferenceEquals(presented[y], row)) continue;
                layer.FillRectangle(0, y * h, w * row.Length, h, background);
                for (int x = 0; x < row.Length; x++)
                {
                    var cell = row[x];
                    if (cell.Width is CellWidth.Head or CellWidth.Tail) continue;
                    var style = cell.Style;
                    int flags = style.Flags;
                    float width = cell.Width == CellWidth.Wide ? w * 2 : w;
                    var fg = Resolve(style.Foreground, foreground, palette);
                    var bg = Resolve(style.Background, background, palette);
                    if ((flags & 16) != 0) (fg, bg) = (bg, fg);
                    if (style.Foreground != null || (flags & 16) != 0)
                        fg = palette.AdjustedForeground(ToArgb(fg), ToArgb(bg)).ToWinColor();
                    if (bg != background) layer.FillRectangle(x * w, y * h, width, h, bg);
                    if ((flags & 32) != 0) continue;
                    if ((flags & 4) != 0) fg.A = 145;
                    if (cell.Text.Length != 0)
                        layer.DrawText(cell.Text, x * w, y * h, width, h, fg, Font(size, flags & 3));
                    if ((flags & 0x700) != 0)
                        layer.FillRectangle(x * w, (y + 1) * h - 2, width, 1, Resolve(style.Underline, fg, palette));
                    if ((flags & 64) != 0) layer.FillRectangle(x * w, (y + .55f) * h, width, 1, fg);
                    if ((flags & 128) != 0) layer.FillRectangle(x * w, y * h, width, 1, fg);
                }
            }
        }
        dc.DrawImage(image);
        presented = frame.Rows;
        if (selection is { } range)
        {
            for (int y = 0; y < frame.Rows.Length; y++)
            {
                int rawY = frame.RawRows != null && y < frame.RawRows.Length ? frame.RawRows[y] : frame.Offset + y;
                int first = rawY * frame.Columns;
                int left = Math.Max(0, range.Start - first);
                int right = Math.Min(frame.Columns, range.End - first + 1);
                if (left < right)
                    dc.FillRectangle(left * w, y * h, (right - left) * w, h, selectionBg);
            }
        }
        // Command highlight and in-place fold summaries are drawn on top of the cached cell
        // image, so toggling them never requires touching Ghostty's VT grid.
        if (frame.CommandRanges != null)
        {
            foreach (var commandRange in frame.CommandRanges)
            {
                if (frame.HighlightedCommandId == commandRange.Id)
                {
                    float top = commandRange.FirstRow * h, bottom = (commandRange.LastRow + 1) * h;
                    dc.FillRectangle(0, top, frame.Columns * w, bottom - top, highlightFill);
                    dc.DrawRectangle(1, top + 1, frame.Columns * w - 2, Math.Max(2, bottom - top - 2), highlightStroke, 2);
                }
                if (commandRange.HeaderRow is int header && commandRange.FoldState is { IsFolded: true } folded)
                {
                    int badgeSize = Math.Max(10, size - 3);
                    var font = Font(badgeSize, 0);
                    var key = (badgeSize, folded.HiddenRows, frame.Columns);
                    if (!foldBadges.TryGetValue(key, out var measured))
                    {
                        float available = frame.Columns * w * .72f;
                        foreach (string text in new[] { $"▸ 已折叠 {folded.HiddenRows} 行 · 点击左侧标记展开",
                            $"▸ 已折叠 {folded.HiddenRows} 行", $"▸ {folded.HiddenRows}", "▸" })
                        {
                            using var layout = new CanvasTextLayout(canvas, text, font, 0, 0);
                            float width = (float)Math.Ceiling(layout.LayoutBounds.Width) + 18;
                            if (width > available) continue;
                            measured = (text, width);
                            break;
                        }
                        if (foldBadges.Count >= 256) foldBadges.Clear();
                        foldBadges[key] = measured;
                    }
                    if (measured.Width == 0) continue;
                    var (badge, badgeWidth) = measured;
                    float bx = frame.Columns * w - badgeWidth - 6, by = header * h + 1;
                    dc.FillRoundedRectangle(bx, by, badgeWidth, Math.Max(14, h - 2), 4, 4, badgeBg);
                    dc.DrawRoundedRectangle(bx, by, badgeWidth, Math.Max(14, h - 2), 4, 4, accent, 1);
                    dc.DrawText(badge, bx + 8, by, badgeWidth - 12, Math.Max(14, h - 2), accent, font);
                }
            }
        }
        if (!frame.Visible) return;
        float cx = frame.X * w, cy = frame.Y * h;
        if (!focused) dc.DrawRectangle(cx + 1, cy + 1, w - 2, h - 2, accent);
        else if (preedit.Length == 0) dc.FillRectangle(cx, cy + 2, 2, h - 4, accent);
        else
        {
            float extent = Math.Min(frame.Columns * w - cx, w * (preedit.Length * 2 + 1));
            dc.FillRectangle(cx, cy, extent, h, background);
            dc.DrawText(preedit, cx, cy, extent, h, accent, Font(size, 0));
            dc.FillRectangle(cx, cy + h - 2, Math.Min(extent, preedit.Length * w), 1, accent);
        }
    }
}

public sealed partial class MainWindow
{
    private Renderer renderer => activeSurface.Renderer;
    private int fontSize = DefaultSettingsTerminalSize;
    private double scale = 1;
    private float cellWidth, cellHeight;
    private uint cellWidthPx, cellHeightPx;
    private ushort columns = 80, rows = 24;
    private (ushort Columns, ushort Rows, uint CellWidth, uint CellHeight) demoSize;

    private void Zoom(object sender, RoutedEventArgs e)
    {
        ChangeFont(ReferenceEquals(sender, SizeLabel) ? settingsTerminalSize : fontSize + (ReferenceEquals(sender, Larger) ? 1 : -1));
        FocusTerminal();
    }

    private void ChangeFont(int size)
    {
        fontSize = Math.Clamp(size, MinimumSettingsTerminalSize, MaximumSettingsTerminalSize);
        SizeLabel.Content = fontSize.ToString();
        LayoutTerminal(true);
        RefreshVisiblePanes();
    }

    private (double Scale, ushort Columns, ushort Rows, uint CellWidth, uint CellHeight)? MeasureTerminal(Grid surface)
    {
        if (closed || remotePage || surface.ActualWidth < 1 || surface.ActualHeight < 1 || Root.XamlRoot == null) return null;
        double dpiScale = Root.XamlRoot.RasterizationScale;
        uint px = (uint)Math.Ceiling(fontSize * .6 * dpiScale);
        uint py = (uint)Math.Ceiling(fontSize * 1.5 * dpiScale);
        ushort cols = (ushort)Math.Max(1, Math.Floor(surface.ActualWidth * dpiScale / px));
        ushort lines = (ushort)Math.Max(1, Math.Floor(surface.ActualHeight * dpiScale / py));
        return (dpiScale, cols, lines, px, py);
    }

    private void LayoutTerminal(bool force = false)
    {
        if (MeasureTerminal(Surface) is not { } measured) return;
        var (dpiScale, cols, lines, px, py) = measured;
        var size = (cols, lines, px, py);
        if (!force && (scale, columns, rows, cellWidthPx, cellHeightPx) == (dpiScale, cols, lines, px, py) &&
            (currentPane?.Size ?? demoSize) == size) return;
        (scale, columns, rows, cellWidthPx, cellHeightPx) = (dpiScale, cols, lines, px, py);
        cellWidth = (float)(px / scale);
        cellHeight = (float)(py / scale);
        selection = null;
        anchor = null;
        renderer.Dispose();
        if (terminal == null) return;
        if (currentPane is { } tab) ResizePane(tab, size);
        else if (demoSize != size)
        {
            demoSize = size;
            Capture("协议", terminal.Resize(columns, rows, px, py));
        }
        Refresh(true);
    }

    private void ResizePane(TerminalPane pane, (ushort Columns, ushort Rows, uint CellWidth, uint CellHeight) size)
    {
        if (pane.Size == size) return;
        pane.Size = size;
        var (cols, lines, px, py) = size;
        if (!pane.Session.Resize(cols, lines)) WarnTab(pane, "尺寸队列已满，请再次调整窗口大小。");
        var reply = pane.Session.Vt.Resize(cols, lines, px, py);
        if (reply.Length > 0 && pane.Session.Writable && !pane.Session.Send(reply))
            WarnTab(pane, "终端协议回复未发送，请核对连接状态。");
    }

    private void LayoutPassivePane(TerminalPane pane, bool force = false)
    {
        if (pane.Group != mountedGroup || MeasureTerminal(pane.View.Surface) is not { } measured) return;
        var size = (measured.Columns, measured.Rows, measured.CellWidth, measured.CellHeight);
        if (!force && pane.Size == size) return;
        pane.View.Renderer.Dispose();
        ResizePane(pane, size);
        RefreshPassivePane(pane, true);
    }

    private void RefreshPassivePane(TerminalPane pane, bool force = false)
    {
        var view = pane.View;
        view.Frame = pane.Session.Vt.Frame(force);
        // This scrollbar is read-only while another pane accepts input.
        view.History.Maximum = view.Frame.History;
        view.History.ViewportSize = pane.Size.Rows;
        view.History.Value = view.Frame.Offset;
        UpdateCommandMarkers(view, pane, view.Frame);
        view.Preview.Invalidate();
    }

    private void BindSurface(TerminalSurface view, TerminalPane? pane)
    {
        AutomationProperties.SetAutomationId(view.Preview, pane == null ? "Preview" : $"TerminalPaneView{pane.ViewId}");
        AutomationProperties.SetAutomationId(view.History, pane == null ? "History" : $"TerminalPaneHistory{pane.ViewId}");
        AutomationProperties.SetAutomationId(view.Error, pane == null ? "Error" : $"TerminalPaneError{pane.ViewId}");
        if (pane != null)
        {
            AutomationProperties.SetAutomationId(view.Select, $"TerminalPaneSelect{pane.ViewId}");
            AutomationProperties.SetAutomationId(view.Close, $"TerminalPaneClose{pane.ViewId}");
            view.Select.Click += (_, _) => ActivatePane(pane);
            view.Close.Click += async (_, _) => await ClosePane(pane);
        }
        BindPointer(view.Surface, pane);
        view.Surface.ContextFlyout = BuildCommandContextFlyout(pane);
        view.Surface.SizeChanged += (_, _) =>
        {
            if (view == activeSurface) LayoutTerminal();
            else if (pane != null && pane.Group.Layout.Panes.Contains(pane)) LayoutPassivePane(pane);
        };
        view.History.ValueChanged += (sender, args) =>
        {
            if (view == activeSurface) OnScroll(sender, args);
        };
        view.Preview.CreateResources += (_, _) =>
        {
            view.Renderer.Dispose();
            if (closed || remotePage) return;
            if (view == activeSurface) Refresh(true);
            else if (pane != null && pane.Group == mountedGroup && pane.Group.Layout.Panes.Contains(pane))
                RefreshPassivePane(pane, true);
        };
        view.Preview.Draw += (sender, args) => DrawSurface(view, pane, sender, args);
    }

    private void PositionInput()
    {
        if (frame == null) return;
        Input.FontSize = fontSize;
        Input.Height = cellHeight;
        Input.Width = Math.Max(cellWidth, Math.Min(240, (columns - frame.X) * cellWidth));
        Canvas.SetLeft(Input, frame.X * cellWidth);
        Canvas.SetTop(Input, Math.Clamp(frame.Y, 0, rows - 1) * cellHeight);
    }

    private void DrawSurface(TerminalSurface view, TerminalPane? pane, CanvasControl sender, CanvasDrawEventArgs args)
    {
        if (closed || remotePage || view.Frame is not { } image || Root.XamlRoot == null) return;
        bool selected = view == activeSurface;
        var dpiScale = Root.XamlRoot.RasterizationScale;
        var size = pane?.Size ?? demoSize;
        if (size.CellWidth == 0 || size.CellHeight == 0) return;
        try
        {
            view.Renderer.Draw(sender, args.DrawingSession, image, fontSize,
                (float)(size.CellWidth / dpiScale), (float)(size.CellHeight / dpiScale),
                selected ? selection : null, selected && focused, selected ? preedit : "");
            // Keep the IME host on the cursor, so a Chinese candidate window opens where the
            // caret is instead of at a fixed corner of the terminal.
            if (selected) PositionInput();
            if (selected) Status.Text = pane == null ? $"Ghostty VT {version}   ·   回读成功   #{generation}" : $"Ghostty VT {version}";
        }
        catch (Exception ex) when (!sender.Device.IsDeviceLost(ex.HResult))
        {
            if (pane == null) ShowFailure(ex);
            else
            {
                pane.RenderError = ex.Message;
                view.ShowError(ex.Message);
            }
        }
    }
}
