using System;
using System.Text;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace Agent2SSHNative;

public sealed partial class MainWindow : Window
{
    internal static MainWindow? Active { get; private set; }
    private VtSession? demoTerminal;
    private readonly SettingsWindow settingsWindow;
    private readonly TerminalSurface demoSurface = new();
    private TerminalSurface activeSurface => currentPane?.View ?? demoSurface;
    private Grid Surface => activeSurface.Surface;
    private Microsoft.Graphics.Canvas.UI.Xaml.CanvasControl Preview => activeSurface.Preview;
    private Canvas InputLayer => activeSurface.InputLayer;
    private Microsoft.UI.Xaml.Controls.Primitives.ScrollBar History => activeSurface.History;
    private VtSession? terminal => currentPane?.Session.Vt ?? (offlineDemoOpen ? demoTerminal : null);
    private VtFrame? frame;
    private int generation;
    private string version = "";
    private bool closed;
    private bool active;
    private bool mouse;
    private bool updatingHistory;
    private const string Prompt = "\u001b[1;38;2;111;226;190mlocal\u001b[0;94m  ~/demo\u001b[0;96m  ❯ \u001b[0m";
    private const string Demo =
        "\u001b[?2004h" + Prompt + "agent2ssh demo\r\n\r\n" +
        "\u001b[1;97mAgent2SSH  \u001b[0;96m/  Terminal Lab\u001b[0m\r\n" +
        "\u001b[90m──────────────────────────────────────────────────────────\u001b[0m\r\n" +
        "\u001b[96m01  \u001b[0m中文宽格    你好，原生终端！\r\n" +
        "\u001b[96m02  \u001b[0m组合字符    cafe\u0301   A\u030a   🚀   \u001b[?2027h👩‍💻\u001b[?2027l\r\n" +
        "\u001b[96m03  \u001b[0m文字样式    \u001b[1mBold\u001b[0m   \u001b[3mItalic\u001b[0m   \u001b[4mUnderline\u001b[0m   \u001b[7m Inverse \u001b[0m\r\n" +
        "\u001b[96m04  \u001b[0m终端色板    \u001b[101m    \u001b[103m    \u001b[102m    \u001b[106m    \u001b[104m    \u001b[105m    \u001b[48;5;141m    \u001b[0m\r\n" +
        "\u001b[90m──────────────────────────────────────────────────────────\u001b[0m\r\n\r\n" +
        "在下方输入，查看编码后的字节。所有内容仅在本地回显。\r\n" +
        "\u001b[90m向上滚动查看历史记录  ·  F6 切换焦点  ·  F11 全屏\u001b[0m\r\n\r\n" + Prompt;

    public MainWindow() : this(null) { }

    internal MainWindow(Func<DaemonClient, IDesktopPrivilegeAdapter?>? desktopPrivilegeAdapter)
    {
        this.desktopPrivilegeAdapter = desktopPrivilegeAdapter;
        InitializeComponent();
        WorkspaceHostNotice.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) =>
            WorkspaceHostNotice.Visibility = string.IsNullOrWhiteSpace(WorkspaceHostNotice.Text) ? Visibility.Collapsed : Visibility.Visible);
        CredentialTools.RegisterPropertyChangedCallback(UIElement.VisibilityProperty, (_, _) => UpdateCredentialFooter());
        settingsWindow = new SettingsWindow(this);
        CommandPaletteViewHost.Bind(this);
        SettingsOverlayViewHost.Bind(this);
        RegisteredHubViewHost.Bind(this);
        TerminalFilesViewHost.Bind(this);
        ActivityPageViewHost.Bind(this);
        ManagementPageViewHost.Bind(this);
        ReviewSidebarViewHost.Bind(this);
        HostSidebarViewHost.Bind(this);
        BindLocalShell();
        IndependentTransfer = PreviewIndependentTransferAsync;
        Active = this;
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleRegion);
        UiTheme.Initialize(DispatcherQueue);
        UiTheme.ApplyWindowChrome(this, customTitleBar: true);
        UiTheme.ThemeChanged += OnThemeChanged;
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 720;
            presenter.PreferredMinimumHeight = 400;
        }
        BindSurface(demoSurface, null);
        TerminalLayoutHost.Children.Add(demoSurface);
        BindDividerDrag();
        BindFileDrag();
        BindLayoutRegions();
        TopChromeGrid.SizeChanged += (_, _) => ClampTabStripWidth();
        TerminalLayoutHost.SizeChanged += (_, _) => LayoutPaneSurfaces();
        RenderPaneLayout();
        BindInput();
        BindWorkspaceStartupFocus();
        Search.TextCompositionStarted += (_, _) => hostSearchComposing = true;
        Search.TextCompositionEnded += (_, _) => hostSearchComposing = false;
        Search.LostFocus += (_, _) => hostSearchComposing = false;
        BindPalette();
        OverviewTopologyRequested = OpenTopology;
        BindRemote();
        BindOverview();
        BindCommandPanels();
        BindManagedBatchExitBridge();
        Root.SizeChanged += (_, _) => OnShellResized();
        reviewClock.Tick += (_, _) => TickReview();
        // The stored mode decides the first layout, so it is read before the first terminal pass.
        LoadLayout();
        InitializeSettingsPreferences();
        SettingsSidebar.Navigated += NavigateSettings;
        InitializeAutoBackup();
        Root.Loaded += (_, _) =>
        {
            double scale = Root.XamlRoot.RasterizationScale;
            // ResizeClient takes physical pixels, so the logical size is scaled up. On a small or
            // high-DPI display that can exceed the work area, which would open the window partly
            // off-screen — clamp to what the display actually offers.
            var area = Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(
                AppWindow.Id, Microsoft.UI.Windowing.DisplayAreaFallback.Primary);
            int width = (int)(970 * scale);
            int height = (int)(690 * scale);
            if (area != null)
            {
                var work = area.WorkArea;
                width = Math.Min(width, (int)(work.Width * 0.92));
                height = Math.Min(height, (int)(work.Height * 0.92));
            }
            AppWindow.ResizeClient(new SizeInt32(width, height));
            Root.XamlRoot.Changed += RootChanged;
            TerminalPage.SizeChanged += (_, _) => SizeFilePanel();
            Root.DispatcherQueue.TryEnqueue(() =>
            {
                ApplyLayout();
                SyncTerminalControls();
                if (finding == null && inventory == null) _ = DiscoverHosts();
            });
        };
        Activated += (_, e) =>
        {
            active = e.WindowActivationState != WindowActivationState.Deactivated;
            if (!active) CancelComposition();
            else TryFocusWorkspaceStartup();
            UpdateFocus();
        };
        Closed += (_, _) =>
        {
            closed = true;
            UiTheme.ThemeChanged -= OnThemeChanged;
            StopAutoBackup();
            finding?.Cancel();
            redraw.Stop();
            // Child windows are independent top-level windows, so they have to be closed here or
            // the process outlives the window that launched them.
            configRefreshTimer?.Stop();
            RecordingWindow.CloseAll();
            PlaybooksWindow.ForceCloseForExit();
            ExecutionWindow.CloseIfOpen();
            settingsWindow.ForceCloseForExit();
            topologyWindow?.Close();
            approvalPolicyWindow?.ForceClose();
            localEnvironmentEditor?.ForceClose();
            CloseServiceWorkspaces();
            registeredActivity?.ForceClose();
            registeredKeys?.ForceClose();
            registeredConnections?.ForceClose();
            CloseRegisteredSettingsForExit();
            CloseIndependentFiles();
            tunnelBatchWindow?.Close();
            SharedFileBatchWindow.ForceCloseForExit();
            SnippetRunWindow.ForceCloseForExit();
            StopReview();
            if (ReferenceEquals(Active, this)) Active = null;
            foreach (var tab in Panes.ToArray()) _ = ReleasePane(tab);
            tabs.Clear();
            currentPane = null;
            client?.Dispose();
            Root.XamlRoot.Changed -= RootChanged;
            CancelComposition();
            demoTerminal?.Dispose();
            demoTerminal = null;
            demoSurface.Dispose();
        };
    }

    private void RootChanged(XamlRoot sender, XamlRootChangedEventArgs args)
    {
        LayoutTerminal();
        RefreshVisiblePanes();
        UpdateOverview();
    }

    private void ArrangeCredentialActions(object sender, SizeChangedEventArgs e)
    {
        bool wrap = e.NewSize.Width < 410;
        Grid.SetColumn(PassphraseClear, wrap ? 0 : 3);
        Grid.SetColumnSpan(PassphraseClear, wrap ? 4 : 1);
        Grid.SetRow(PassphraseClear, wrap ? 1 : 0);
    }

    private void OnThemeChanged()
    {
        if (closed) return;
        Root.Background = UiTheme.CurrentPalette.UseMicaBackdrop ? UiTheme.TransparentBrush : UiTheme.Canvas0Brush;
        PaintWorkspaceBackground();
        LayoutHostSidebar();
        // Repaint existing frames only. A palette change must not resize the PTY or clear selection.
        demoSurface.Preview.Invalidate();
        if (mountedGroup != null)
            foreach (var pane in mountedGroup.Layout.Panes)
                pane.View.Preview.Invalidate();
        QueuePreviewColors();
        RefreshAppearanceThemePreviews();
    }

    // Resizing a window must not overwrite a saved layout.
    private void OnShellResized()
    {
        ReflowWorkspaceOverlay();
    }

    private void OnReload(object sender, RoutedEventArgs e) => Reset();

    private void Reset()
    {
        if (closed || currentPane != null || !offlineDemoOpen) return;
        try
        {
            CancelComposition();
            demoTerminal?.Dispose();
            demoTerminal = null;
            frame = null;
            selection = null;
            anchor = null;
            reporting = false;
            mouse = false;
            MouseMode.IsChecked = Alternate.IsChecked = false;
            records.Clear();
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(Bytes, "");
            sequence = 0;
            Bytes.Text = "等待输入";
            Log.Text = "";
            (version, string path) = Ghostty.Inspect();
            ToolTipService.SetToolTip(Status, path);
            Ghostty.ReadSample();
            LayoutTerminal();
            demoTerminal = new VtSession(columns, rows);
            demoTerminal.Resize(columns, rows, cellWidthPx, cellHeightPx);
            demoSize = (columns, rows, cellWidthPx, cellHeightPx);
            var data = new StringBuilder();
            for (int i = 1; i <= 80; i++)
                data.Append($"\u001b[90m  {i:000}\u001b[0m    历史记录   /   scrollback   \u001b[96m✓\u001b[0m\r\n");
            data.Append("\u001b[2J\u001b[H").Append(Demo);
            demoTerminal.Feed(Encoding.UTF8.GetBytes(data.ToString()));
            demoError = null;
            ShowTerminalError(null);
            generation++;
            Refresh(true);
            FocusTerminal();
        }
        catch (Exception error) { ShowFailure(error); }
    }

    private void Refresh(bool force = false)
    {
        if (terminal == null || closed) return;
        activeSurface.Frame = frame = terminal.Frame(force);
        anchor = null;
        updatingHistory = true;
        History.Maximum = frame.History;
        History.ViewportSize = rows;
        History.LargeChange = rows;
        History.Value = frame.Offset;
        updatingHistory = false;
        CanvasInfo.Text = $"{(frame.Alternate ? "副屏" : "主屏")}   ·   {columns} × {rows}   ·   " +
            $"{scale:P0}   ·   UTF-8   ·   {(frame.Offset == frame.History ? $"行 {frame.Y + 1}  列 {frame.X + 1}" : $"历史 ↑{frame.History - frame.Offset}")}";
        UpdateCommandMarkers(activeSurface, currentPane, frame);
        PositionInput();
        Preview.Invalidate();
    }

    private void SwitchScreen(object sender, RoutedEventArgs e)
    {
        if (terminal == null) return;
        selection = null;
        terminal.ScrollTo(frame!.History);
        terminal.Feed(Alternate.IsChecked == true
            ? "\u001b[?1049h\u001b[?1h\u001b[H\u001b[1;96m副屏  /  Application Cursor\u001b[0m\r\n\r\n按方向键查看应用光标编码。再次点击「副屏」恢复主屏。\r\n\r\n❯ "u8
            : "\u001b[?1l\u001b[?1049l"u8);
        Refresh(true);
        FocusTerminal();
    }

    private void SwitchMouse(object sender, RoutedEventArgs e)
    {
        if (terminal == null) return;
        if (remote != null)
        {
            currentPane!.LocalSelection = MouseMode.IsChecked == true;
            FocusTerminal();
            return;
        }
        mouse = MouseMode.IsChecked == true;
        terminal.Feed(mouse ? "\u001b[?1000h\u001b[?1006h"u8 : "\u001b[?1000l\u001b[?1006l"u8);
        selection = null;
        Preview.Invalidate();
        FocusTerminal();
    }

    private void Fullscreen(object sender, RoutedEventArgs e)
    {
        bool enter = AppWindow.Presenter.Kind != AppWindowPresenterKind.FullScreen;
        AppWindow.SetPresenter(enter ? AppWindowPresenterKind.FullScreen : AppWindowPresenterKind.Default);
        FullIcon.Glyph = enter ? "\uE73F" : "\uE740";
        UpdateTitlePresentation();
        ClampTabStripWidth();
    }

    private void ShowFailure(Exception ex)
    {
        if (currentPane is { } tab)
        {
            tab.RenderError = ex.Message;
            ShowTerminalError(tab.RenderError);
            return;
        }
        demoTerminal?.Dispose();
        demoTerminal = null;
        demoError = ex.Message;
        frame = null;
        ShowTerminalError(demoError);
        Status.Text = "预览失败";
        Lamp.Fill = new SolidColorBrush(Colors.Salmon);
    }
}
