using System;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Input;
using Windows.Graphics;
using Windows.System;
using Windows.UI.Core;

namespace Agent2SSHNative;

/// <summary>
/// Standalone native Settings window modeled after macOS's independent Settings scene.
/// Owned by <see cref="MainWindow"/> as a singleton: closing hides the window so drafts and
/// mounted editors survive, while main-window exit calls <see cref="ForceCloseForExit"/>.
/// </summary>
internal sealed partial class SettingsWindow : Window
{
    private readonly MainWindow owner;
    private bool forceClosing;
    private bool initializedPlacement;

    internal Views.SettingsOverlayView View { get; }
    internal bool IsActive { get; private set; }

    internal SettingsWindow(MainWindow owner)
    {
        this.owner = owner;
        View = new Views.SettingsOverlayView();
        Title = "设置 · Agent2SSH";
        Content = View;
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(View.TitleRegion);
        UiTheme.ApplyWindowChrome(this, customTitleBar: true, micaAlt: true);
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 760;
            presenter.PreferredMinimumHeight = 520;
        }

        Activated += (_, e) => IsActive = e.WindowActivationState != WindowActivationState.Deactivated;
        AppWindow.Closing += OnAppWindowClosing;
        View.PreviewKeyDown += OnPreviewKeyDown;
        View.ToolsRefresh.SizeChanged += (_, _) => UpdateTitleDragReserve();
        View.ToolsRefresh.RegisterPropertyChangedCallback(UIElement.VisibilityProperty, (_, _) => UpdateTitleDragReserve());
        View.SettingsStatus.RegisterPropertyChangedCallback(Microsoft.UI.Xaml.Controls.TextBlock.TextProperty, (_, _) =>
            View.SettingsStatusBar.Visibility = string.IsNullOrWhiteSpace(View.SettingsStatus.Text)
                ? Visibility.Collapsed
                : Visibility.Visible);
        View.Loaded += (_, _) => UpdateTitleDragReserve();
    }

    internal void UpdateTitleDragReserve()
    {
        double refreshWidth = View.ToolsRefresh.Visibility == Visibility.Visible
            ? Math.Max(View.ToolsRefresh.ActualWidth, 68) + 16
            : 0;
        View.TitleRegion.Margin = new Thickness(0, 0, 144 + refreshWidth, 0);
    }

    internal void UpdateTitle(string pageTitle)
    {
        Title = string.IsNullOrWhiteSpace(pageTitle) ? "设置 · Agent2SSH" : $"设置 · {pageTitle} · Agent2SSH";
    }

    internal void ShowAndActivate()
    {
        if (forceClosing) return;
        if (!initializedPlacement)
        {
            initializedPlacement = true;
            ApplyInitialSizeAndPosition();
        }
        UpdateTitleDragReserve();
        if (AppWindow.Presenter is OverlappedPresenter presenter && presenter.State == OverlappedPresenterState.Minimized)
            presenter.Restore();
        try { AppWindow.Show(); }
        catch (Exception) { }
        Activate();
    }

    internal void HideWindow()
    {
        if (forceClosing) return;
        IsActive = false;
        try { AppWindow.Hide(); }
        catch (Exception) { }
    }

    internal void ForceCloseForExit()
    {
        if (forceClosing) return;
        forceClosing = true;
        IsActive = false;
        try { Close(); }
        catch (Exception) { }
    }

    private void ApplyInitialSizeAndPosition()
    {
        double scale = owner.RasterizationScale;
        if (scale <= 0) scale = 1.0;

        var area = DisplayArea.GetFromWindowId(owner.AppWindow.Id, DisplayAreaFallback.Primary)?.WorkArea
            ?? DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary)?.WorkArea;

        int width = (int)Math.Round(880 * scale);
        int height = (int)Math.Round(640 * scale);
        if (area is { } work)
        {
            width = Math.Min(width, (int)(work.Width * 0.90));
            height = Math.Min(height, (int)(work.Height * 0.90));
            width = Math.Max(width, Math.Min((int)Math.Round(760 * scale), work.Width));
            height = Math.Max(height, Math.Min((int)Math.Round(520 * scale), work.Height));
        }

        AppWindow.ResizeClient(new SizeInt32(width, height));

        if (area is { } bounds)
        {
            var outer = AppWindow.Size;
            var ownerPos = owner.AppWindow.Position;
            var ownerSize = owner.AppWindow.Size;
            int x = ownerPos.X + (ownerSize.Width - outer.Width) / 2;
            int y = ownerPos.Y + (ownerSize.Height - outer.Height) / 2;
            int maxX = bounds.X + Math.Max(0, bounds.Width - outer.Width);
            int maxY = bounds.Y + Math.Max(0, bounds.Height - outer.Height);
            x = Math.Clamp(x, bounds.X, maxX);
            y = Math.Clamp(y, bounds.Y, maxY);
            AppWindow.Move(new PointInt32(x, y));
        }
    }

    private void OnAppWindowClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (forceClosing) return;
        args.Cancel = true;
        if (owner.IsSettingsCloseBlocked()) return;
        owner.CloseSettings();
    }

    private static bool Held(VirtualKey key) =>
        (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(key) & CoreVirtualKeyStates.Down) != 0;

    private void OnPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        bool ctrl = Held(VirtualKey.Control);
        bool shift = Held(VirtualKey.Shift);
        bool alt = Held(VirtualKey.Menu);

        if (ctrl && !shift && !alt && (e.Key == VirtualKey.F || (int)e.Key == 0xBC))
        {
            e.Handled = true;
            View.Sidebar.FocusSearch();
            return;
        }
        if (ctrl && !shift && !alt && e.Key == VirtualKey.W)
        {
            if (owner.IsSettingsCloseBlocked()) return;
            e.Handled = true;
            owner.CloseSettings();
            return;
        }
        if (!ctrl && !shift && !alt && e.Key == VirtualKey.Escape)
        {
            if (owner.IsSettingsCloseBlocked()) return;
            if (owner.HandleSettingsEscape()) e.Handled = true;
        }
    }
}
