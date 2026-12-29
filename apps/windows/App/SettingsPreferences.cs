using System;
using System.IO;
using System.Linq;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private const int DefaultSettingsTerminalSize = 16;
    private const int MinimumSettingsTerminalSize = 11;
    private const int MaximumSettingsTerminalSize = 32;
    private int settingsTerminalSize = DefaultSettingsTerminalSize;
    private AppearanceTheme settingsAppearanceTheme = AppearanceTheme.System;
    private TerminalPaletteChoice settingsTerminalPalette = TerminalPaletteChoice.System;
    private bool settingsMinimizeOnClose;
    private string? settingsLifecycleNotice, settingsFontNotice, settingsThemeNotice, settingsPaletteNotice;
    private ComboBox? settingsLayoutPicker;
    private TextBlock? settingsLayoutStatus;
    private bool syncingSettingsLayout;
    private Action? refreshAppearancePreview;

    private void InitializeSettingsPreferences()
    {
        settingsLifecycleNotice = LoadSettingsPreference("close-to-taskbar", bool.TryParse, out settingsMinimizeOnClose);
        settingsFontNotice = LoadSettingsPreference("terminal-font-size", TryParseSettingsTerminalSize, out int savedSize);
        if (savedSize != 0) settingsTerminalSize = savedSize;
        settingsThemeNotice = LoadSettingsPreference("appearance-theme", AppearanceThemeExtensions.TryParse, out AppearanceTheme savedTheme);
        if (settingsThemeNotice == null) settingsAppearanceTheme = savedTheme;
        settingsPaletteNotice = LoadSettingsPreference("terminal-palette", TerminalPaletteChoiceExtensions.TryParse, out TerminalPaletteChoice savedPalette);
        if (settingsPaletteNotice == null) settingsTerminalPalette = savedPalette;
        UiTheme.ApplyAppearance(settingsAppearanceTheme, settingsTerminalPalette);
        ChangeFont(settingsTerminalSize);
    }

    private void RefreshAppearanceThemePreviews() => refreshAppearancePreview?.Invoke();

    private FrameworkElement CreatePreferencesPane(string page) => page switch
    {
        "lifecycle" => CreateLifecycleSettingsPane(),
        "appearance" => CreateAppearanceSettingsPane(),
        "review" => CreateReviewSettingsPane(),
        "maintenance" => CreateMaintenanceSettingsPane(),
        _ => throw new ArgumentOutOfRangeException(nameof(page))
    };

    private void RefreshSettingsPreferences(string page)
    {
        if (page == "appearance") RefreshAppearanceSettingsLayout();
        if (page == "review")
        {
            PaintReviewSettings();
            if (client is { } source) _ = LoadApprovalMode(source);
        }
    }

    private FrameworkElement CreateLifecycleSettingsPane()
    {
        var toggle = new ToggleSwitch
        {
            IsOn = settingsMinimizeOnClose,
            MinWidth = 0,
            OnContent = "",
            OffContent = "",
            HorizontalAlignment = HorizontalAlignment.Right
        };
        AutomationProperties.SetAutomationId(toggle, "SettingsMinimizeOnClose");
        AutomationProperties.SetName(toggle, "关闭主窗口时最小化到任务栏");

        var feedback = PreferenceStatus("SettingsLifecycleStatus");
        feedback.Margin = new Thickness(18, 0, 18, 12);
        feedback.Text = settingsLifecycleNotice ?? "";
        toggle.Toggled += (_, _) =>
        {
            settingsMinimizeOnClose = toggle.IsOn;
            settingsLifecycleNotice = SaveSettingsPreference("close-to-taskbar", settingsMinimizeOnClose.ToString());
            feedback.Text = settingsLifecycleNotice ?? (settingsMinimizeOnClose
                ? "已保存：关闭主窗口时最小化到任务栏"
                : "已保存：关闭主窗口时按退出流程处理");
        };

        var windowSection = new StackPanel();
        windowSection.Children.Add(UiTheme.SettingsSectionTitle("窗口行为"));
        var windowBody = new StackPanel();
        windowBody.Children.Add(UiTheme.SettingsRow(
            "关闭主窗口时最小化到任务栏",
            "开启后保留终端会话与客户端传输，点击任务栏图标恢复窗口。",
            toggle));
        windowBody.Children.Add(feedback);
        windowSection.Children.Add(UiTheme.SettingsGroup(windowBody));

        var exitSection = new StackPanel();
        exitSection.Children.Add(UiTheme.SettingsSectionTitle("退出与后台"));
        var exitButton = PreferenceButton("退出客户端…", "SettingsExitClient");
        UiTheme.StyleButton(exitButton, "SettingsDangerButtonStyle");
        exitButton.Click += async (_, _) => await RequestMainWindowExitAsync(allowMinimize: false);
        exitSection.Children.Add(UiTheme.SettingsGroup(
            UiTheme.SettingsRow(
                "退出客户端",
                "退出前检查本地会话、传输与草稿。共享 daemon 服务会继续在后台运行。",
                exitButton)));

        return PreferencePage(windowSection, exitSection);
    }

    private bool TryMinimizeOnWindowClose()
    {
        if (!settingsMinimizeOnClose || closeDialog || editDialogOpen || gateDialog != null) return false;
        try
        {
            // Full screen must return to the normal presenter before the taskbar can restore it.
            if (AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen)
                Fullscreen(this, new RoutedEventArgs());
            if (AppWindow.Presenter is OverlappedPresenter presenter)
                presenter.Minimize();
            else
                SetExitStatusText("当前窗口无法最小化。");
        }
        catch (Exception error) { SetExitStatusText("无法最小化主窗口 · " + error.Message); }
        return true;
    }

    private FrameworkElement CreateAppearanceSettingsPane()
    {
        bool syncing = false;

        // ── Section 1: 界面主题 (7 presets matching macOS, incl. Follow System Light/Dark) ──
        var themes = AppearanceThemeExtensions.All;
        var themePicker = new ComboBox
        {
            ItemsSource = themes.Select(t => t.Title()).ToArray(),
            SelectedIndex = Array.IndexOf(themes, settingsAppearanceTheme),
            MinWidth = 168
        };
        AutomationProperties.SetAutomationId(themePicker, "SettingsAppearanceTheme");
        AutomationProperties.SetName(themePicker, "界面主题");

        var themeStatus = PreferenceStatus("SettingsAppearanceThemeStatus");
        themeStatus.Margin = new Thickness(16, 0, 16, 12);
        themeStatus.Text = settingsThemeNotice ?? "";

        var previewSidebar = new Border { Width = 68, Padding = new Thickness(9) };
        var previewSidebarBar1 = new Border { Height = 3, Width = 38, CornerRadius = new CornerRadius(2), HorizontalAlignment = HorizontalAlignment.Left };
        var previewSelection = new Border { Height = 12, Width = 50, CornerRadius = new CornerRadius(3), HorizontalAlignment = HorizontalAlignment.Left };
        var previewSelectionDot = new Border { Height = 3, Width = 22, CornerRadius = new CornerRadius(2), Margin = new Thickness(5, 0, 0, 0), HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Center };
        previewSelection.Child = previewSelectionDot;
        var previewSidebarBar2 = new Border { Height = 3, Width = 28, CornerRadius = new CornerRadius(2), HorizontalAlignment = HorizontalAlignment.Left };
        previewSidebar.Child = new StackPanel
        {
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
            Children = { previewSidebarBar1, previewSelection, previewSidebarBar2 }
        };

        var previewCanvas = new Border { Padding = new Thickness(10) };
        var previewTextBar = new Border { Height = 3, Width = 54, CornerRadius = new CornerRadius(2), HorizontalAlignment = HorizontalAlignment.Left };
        var previewMutedBar = new Border { Height = 3, Width = 44, CornerRadius = new CornerRadius(2), VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Left };
        var previewAccentBar = new Border { Height = 4, Width = 22, CornerRadius = new CornerRadius(2), VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Right };
        var previewCardInner = new Grid();
        previewCardInner.Children.Add(previewMutedBar);
        previewCardInner.Children.Add(previewAccentBar);
        var previewCard = new Border { CornerRadius = new CornerRadius(5), BorderThickness = new Thickness(1), Padding = new Thickness(8, 7, 8, 7), Child = previewCardInner };
        previewCanvas.Child = new StackPanel
        {
            Spacing = 7,
            VerticalAlignment = VerticalAlignment.Center,
            Children = { previewTextBar, previewCard }
        };

        var themePreviewGrid = new Grid();
        themePreviewGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        themePreviewGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Grid.SetColumn(previewCanvas, 1);
        themePreviewGrid.Children.Add(previewSidebar);
        themePreviewGrid.Children.Add(previewCanvas);

        var themePreview = new Border
        {
            Width = 240,
            Height = 64,
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Left,
            Margin = new Thickness(16, 0, 16, 12),
            Child = themePreviewGrid
        };
        AutomationProperties.SetAutomationId(themePreview, "SettingsThemePreview");
        AutomationProperties.SetName(themePreview, "界面主题预览");

        // ── Section 2: 终端配色 (11 presets matching macOS) ──
        var palettes = TerminalPaletteChoiceExtensions.All;
        var palettePicker = new ComboBox
        {
            ItemsSource = palettes.Select(c => c.Title()).ToArray(),
            SelectedIndex = Array.IndexOf(palettes, settingsTerminalPalette),
            MinWidth = 168
        };
        AutomationProperties.SetAutomationId(palettePicker, "SettingsTerminalPalette");
        AutomationProperties.SetName(palettePicker, "终端配色");

        var sizes = Enumerable.Range(MinimumSettingsTerminalSize,
            MaximumSettingsTerminalSize - MinimumSettingsTerminalSize + 1).ToArray();
        var sizePicker = new ComboBox
        {
            ItemsSource = sizes,
            SelectedItem = settingsTerminalSize,
            MinWidth = 96
        };
        AutomationProperties.SetAutomationId(sizePicker, "SettingsTerminalFontSize");
        AutomationProperties.SetName(sizePicker, "默认终端字号");

        var resetFont = PreferenceButton("恢复默认", "SettingsTerminalFontReset");
        UiTheme.StyleButton(resetFont, "SettingsGhostButtonStyle");
        var sizeControls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        sizeControls.Children.Add(sizePicker);
        sizeControls.Children.Add(resetFont);

        var sampleText = new TextBlock
        {
            FontFamily = new FontFamily("Cascadia Mono"),
            FontSize = settingsTerminalSize,
            TextWrapping = TextWrapping.Wrap
        };
        var ansiSample = new TextBlock
        {
            FontFamily = new FontFamily("Cascadia Mono"),
            FontSize = Math.Max(11, settingsTerminalSize - 1),
            TextWrapping = TextWrapping.Wrap
        };
        var selectionChip = new Border
        {
            CornerRadius = new CornerRadius(3),
            Padding = new Thickness(5, 1, 5, 1),
            HorizontalAlignment = HorizontalAlignment.Left
        };
        var selectionChipText = new TextBlock
        {
            Text = " selected text ",
            FontFamily = new FontFamily("Cascadia Mono"),
            FontSize = Math.Max(11, settingsTerminalSize - 2)
        };
        selectionChip.Child = selectionChipText;

        var metaLabel = new TextBlock
        {
            FontFamily = new FontFamily("Cascadia Mono"),
            FontSize = 11,
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Center
        };
        var dots = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
        foreach (var hex in new[] { Color.FromArgb(0xB8, 0xFF, 0x5F, 0x56), Color.FromArgb(0xB8, 0xFF, 0xBD, 0x2E), Color.FromArgb(0xB8, 0x27, 0xC9, 0x3F) })
            dots.Children.Add(new Border { Width = 8, Height = 8, CornerRadius = new CornerRadius(4), Background = new SolidColorBrush(hex) });
        var terminalChrome = new Grid
        {
            Padding = new Thickness(12, 7, 12, 7),
            BorderThickness = new Thickness(0, 0, 0, 1)
        };
        terminalChrome.Children.Add(dots);
        terminalChrome.Children.Add(metaLabel);

        var bodyWrap = new StackPanel { Padding = new Thickness(14, 12, 14, 14), Spacing = 6 };
        bodyWrap.Children.Add(sampleText);
        bodyWrap.Children.Add(ansiSample);
        bodyWrap.Children.Add(selectionChip);

        var previewStack = new StackPanel();
        previewStack.Children.Add(terminalChrome);
        previewStack.Children.Add(bodyWrap);

        var previewSurface = new Border
        {
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(9),
            Child = previewStack
        };
        AutomationProperties.SetAutomationId(previewSurface, "SettingsTerminalPalettePreview");
        AutomationProperties.SetName(previewSurface, "终端配色预览");

        var previewWrap = new StackPanel { Spacing = 8, Padding = new Thickness(16, 12, 16, 16) };
        previewWrap.Children.Add(previewSurface);

        var paletteStatus = PreferenceStatus("SettingsTerminalPaletteStatus");
        paletteStatus.Text = settingsPaletteNotice ?? "";
        previewWrap.Children.Add(paletteStatus);

        var fontStatus = PreferenceStatus("SettingsTerminalFontStatus");
        fontStatus.Text = settingsFontNotice ?? "";
        previewWrap.Children.Add(fontStatus);

        void RenderPreviews()
        {
            var p = UiTheme.CurrentPalette;
            themePreview.BorderBrush = new SolidColorBrush(p.PreviewLine.ToWinColor());
            previewSidebar.Background = new SolidColorBrush(p.PreviewSidebar.ToWinColor());
            previewSidebarBar1.Background = new SolidColorBrush(p.PreviewMuted.ToWinColor());
            previewSelection.Background = new SolidColorBrush(p.PreviewSelection.ToWinColor());
            previewSelectionDot.Background = new SolidColorBrush(p.PreviewAccent.ToWinColor());
            previewSidebarBar2.Background = new SolidColorBrush(p.PreviewMuted.ToWinColor());
            previewCanvas.Background = new SolidColorBrush(p.PreviewCanvas.ToWinColor());
            previewTextBar.Background = new SolidColorBrush(p.PreviewText.ToWinColor());
            previewCard.Background = new SolidColorBrush(p.PreviewCard.ToWinColor());
            previewCard.BorderBrush = new SolidColorBrush(p.PreviewLine.ToWinColor());
            previewMutedBar.Background = new SolidColorBrush(p.PreviewMuted.ToWinColor());
            previewAccentBar.Background = new SolidColorBrush(p.PreviewAccent.ToWinColor());

            var tp = UiTheme.ActiveTerminalPalette;
            var bg = tp.Background;
            previewSurface.Background = new SolidColorBrush(bg.ToWinColor());
            previewSurface.BorderBrush = new SolidColorBrush(p.Edge.ToWinColor());
            terminalChrome.Background = new SolidColorBrush(tp.IsLightBackground
                ? Color.FromArgb(0x10, 0x0F, 0x17, 0x2A)
                : Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF));
            terminalChrome.BorderBrush = new SolidColorBrush(tp.IsLightBackground
                ? Color.FromArgb(0x18, 0x0F, 0x17, 0x2A)
                : Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF));
            metaLabel.Foreground = new SolidColorBrush(tp.AdjustedForeground(tp.AnsiColor(8), bg).ToWinColor());
            metaLabel.Text = $"{settingsTerminalPalette.Title()} · Cascadia Mono · {settingsTerminalSize} px";

            sampleText.FontSize = settingsTerminalSize;
            sampleText.Inlines.Clear();
            sampleText.Inlines.Add(new Run { Text = "user@host", Foreground = new SolidColorBrush(tp.AdjustedForeground(tp.AnsiColor(2), bg).ToWinColor()) });
            sampleText.Inlines.Add(new Run { Text = ":", Foreground = new SolidColorBrush(tp.Foreground.ToWinColor()) });
            sampleText.Inlines.Add(new Run { Text = "~/app", Foreground = new SolidColorBrush(tp.AdjustedForeground(tp.AnsiColor(4), bg).ToWinColor()) });
            sampleText.Inlines.Add(new Run { Text = "$ ", Foreground = new SolidColorBrush(tp.AdjustedForeground(tp.Cursor, bg).ToWinColor()) });
            sampleText.Inlines.Add(new Run { Text = "ls  中文  0123456789", Foreground = new SolidColorBrush(tp.Foreground.ToWinColor()) });

            ansiSample.FontSize = Math.Max(11, settingsTerminalSize - 1);
            ansiSample.Inlines.Clear();
            void AddSwatch(string text, int idx) =>
                ansiSample.Inlines.Add(new Run { Text = text, Foreground = new SolidColorBrush(tp.AdjustedForeground(tp.AnsiColor(idx), bg).ToWinColor()) });
            AddSwatch("red  ", 1);
            AddSwatch("yellow  ", 3);
            AddSwatch("green  ", 2);
            AddSwatch("blue  ", 4);
            AddSwatch("cyan  ", 6);
            AddSwatch("magenta", 5);

            selectionChip.Background = new SolidColorBrush(tp.SelectionBackground.ToWinColor());
            selectionChipText.FontSize = Math.Max(11, settingsTerminalSize - 2);
            selectionChipText.Foreground = new SolidColorBrush(tp.SelectionForeground.ToWinColor());
        }

        refreshAppearancePreview = RenderPreviews;
        RenderPreviews();

        void ApplyTheme(AppearanceTheme next)
        {
            settingsAppearanceTheme = next;
            UiTheme.ApplyAppearance(settingsAppearanceTheme, settingsTerminalPalette);
            settingsThemeNotice = SaveSettingsPreference("appearance-theme", next.Id());
            string resolved = next == AppearanceTheme.System
                ? $"（当前跟随系统：{(UiTheme.SystemIsDark ? "深色" : "浅色")}）"
                : "";
            themeStatus.Text = settingsThemeNotice ?? $"已保存 · {next.Title()}{resolved}";
        }

        void ApplyPalette(TerminalPaletteChoice next)
        {
            settingsTerminalPalette = next;
            UiTheme.ApplyAppearance(settingsAppearanceTheme, settingsTerminalPalette);
            settingsPaletteNotice = SaveSettingsPreference("terminal-palette", next.Id());
            paletteStatus.Text = settingsPaletteNotice ?? $"已保存 · {next.Title()}";
        }

        void ApplySize(int size)
        {
            settingsTerminalSize = size;
            ChangeFont(size);
            RenderPreviews();
            settingsFontNotice = SaveSettingsPreference("terminal-font-size", size.ToString(System.Globalization.CultureInfo.InvariantCulture));
            fontStatus.Text = settingsFontNotice ?? $"已保存 · {size} px";
        }

        themePicker.SelectionChanged += (_, _) =>
        {
            if (!syncing && themePicker.SelectedIndex >= 0 && themePicker.SelectedIndex < themes.Length)
                ApplyTheme(themes[themePicker.SelectedIndex]);
        };
        palettePicker.SelectionChanged += (_, _) =>
        {
            if (!syncing && palettePicker.SelectedIndex >= 0 && palettePicker.SelectedIndex < palettes.Length)
                ApplyPalette(palettes[palettePicker.SelectedIndex]);
        };
        sizePicker.SelectionChanged += (_, _) =>
        {
            if (!syncing && sizePicker.SelectedItem is int size) ApplySize(size);
        };
        resetFont.Click += (_, _) =>
        {
            if (settingsTerminalSize != DefaultSettingsTerminalSize)
                sizePicker.SelectedItem = DefaultSettingsTerminalSize;
            else
                ApplySize(DefaultSettingsTerminalSize);
        };

        var themeSection = new StackPanel();
        themeSection.Children.Add(UiTheme.SettingsSectionTitle("界面主题"));
        var themeBody = new StackPanel();
        themeBody.Children.Add(UiTheme.SettingsRow(
            "界面主题",
            "支持跟随系统浅色/深色自动切换，以及午夜指挥舱、Dracula、Nord、Solarized 浅色。终端配色可单独设置。",
            themePicker));
        themeBody.Children.Add(themePreview);
        themeBody.Children.Add(themeStatus);
        themeSection.Children.Add(UiTheme.SettingsGroup(themeBody));

        var terminalSection = new StackPanel();
        terminalSection.Children.Add(UiTheme.SettingsSectionTitle("终端配色与字体"));
        terminalSection.Children.Add(UiTheme.SettingsGroup(
            UiTheme.SettingsRow(
                "终端配色",
                "即时应用于实时终端与录制回放；不改变远端 PTY 输出、复制原文或审计内容。",
                palettePicker),
            UiTheme.SettingsRow(
                "默认终端字号",
                "即时应用于主窗口终端。工具栏仍可临时缩放，点击字号即可回到此默认值。",
                sizeControls),
            previewWrap));

        var modes = Enum.GetValues<LayoutMode>();
        var modePicker = new ComboBox
        {
            ItemsSource = modes.Select(ModeTitle).ToArray(),
            MinWidth = 148
        };
        settingsLayoutPicker = modePicker;
        settingsLayoutStatus = PreferenceStatus("SettingsLayoutStatus");
        settingsLayoutStatus.Margin = new Thickness(18, 0, 18, 12);
        AutomationProperties.SetAutomationId(modePicker, "SettingsWorkspaceLayout");
        AutomationProperties.SetName(modePicker, "工作区布局");
        modePicker.SelectionChanged += (_, _) =>
        {
            if (!syncingSettingsLayout && modePicker.SelectedIndex >= 0)
            {
                SelectMode(modes[modePicker.SelectedIndex]);
                RefreshAppearanceSettingsLayout();
            }
        };
        RefreshAppearanceSettingsLayout();

        var workspaceSection = new StackPanel();
        workspaceSection.Children.Add(UiTheme.SettingsSectionTitle("工作区布局"));
        var workspaceBody = new StackPanel();
        workspaceBody.Children.Add(UiTheme.SettingsRow(
            "默认布局模式",
            "标准、紧凑、专注三种模式分别记住面板显隐与尺寸。",
            modePicker));
        workspaceBody.Children.Add(settingsLayoutStatus);
        workspaceSection.Children.Add(UiTheme.SettingsGroup(workspaceBody));

        var resetAll = PreferenceButton("恢复外观默认", "SettingsAppearanceReset");
        UiTheme.StyleButton(resetAll, "SettingsGhostButtonStyle");
        resetAll.Click += (_, _) =>
        {
            syncing = true;
            try
            {
                themePicker.SelectedIndex = Array.IndexOf(themes, AppearanceTheme.System);
                palettePicker.SelectedIndex = Array.IndexOf(palettes, TerminalPaletteChoice.System);
                sizePicker.SelectedItem = DefaultSettingsTerminalSize;
            }
            finally { syncing = false; }
            ApplyTheme(AppearanceTheme.System);
            ApplyPalette(TerminalPaletteChoice.System);
            ApplySize(DefaultSettingsTerminalSize);
        };
        var footerRow = new Grid { Padding = new Thickness(6, 4, 6, 0) };
        footerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footerRow.Children.Add(resetAll);
        var footerHint = PreferenceText("独立保存于外观偏好，不写入布局偏好、主机配置或 WebDAV 业务配置。");
        footerHint.HorizontalAlignment = HorizontalAlignment.Right;
        footerHint.VerticalAlignment = VerticalAlignment.Center;
        footerHint.TextAlignment = TextAlignment.Right;
        Grid.SetColumn(footerHint, 1);
        footerRow.Children.Add(footerHint);

        return PreferencePage(themeSection, terminalSection, workspaceSection, footerRow);
    }

    private void RefreshAppearanceSettingsLayout()
    {
        if (settingsLayoutPicker == null || settingsLayoutStatus == null) return;
        syncingSettingsLayout = true;
        try
        {
            settingsLayoutPicker.SelectedIndex = Array.IndexOf(Enum.GetValues<LayoutMode>(), mode);
            settingsLayoutStatus.Text = layout.Notice ?? "";
        }
        finally { syncingSettingsLayout = false; }
    }

    private delegate bool ParsePreference<T>(string value, out T result);

    private string? LoadSettingsPreference<T>(string name, ParsePreference<T> parse, out T value)
    {
        value = default!;
        var path = Path.Combine(layoutStore.Directory, name + ".preference");
        try
        {
            if (parse(File.ReadAllText(path), out T saved))
            {
                value = saved;
                return null;
            }
            return "已使用默认值。保存的偏好无法识别。";
        }
        catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException) { return null; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return "已使用默认值。无法读取偏好。";
        }
    }

    private string? SaveSettingsPreference(string name, string value)
    {
        var path = Path.Combine(layoutStore.Directory, name + ".preference");
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            Directory.CreateDirectory(layoutStore.Directory);
            File.WriteAllText(temporary, value);
            File.Move(temporary, path, overwrite: true);
            return null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return "仅本次有效。无法保存偏好。";
        }
        finally
        {
            try { File.Delete(temporary); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }

    private static bool TryParseSettingsTerminalSize(string value, out int size) =>
        int.TryParse(value, System.Globalization.CultureInfo.InvariantCulture, out size) &&
        size is >= MinimumSettingsTerminalSize and <= MaximumSettingsTerminalSize;

    private static StackPanel PreferencePage(params UIElement[] sections)
    {
        var page = new StackPanel { Spacing = 18 };
        foreach (var section in sections) page.Children.Add(section);
        return page;
    }

    private static StackPanel PreferenceSection(string title, string detail)
    {
        var section = new StackPanel { Spacing = 10 };
        section.Children.Add(new TextBlock
        {
            Text = title,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            FontSize = 14,
            Foreground = UiTheme.Text1Brush
        });
        if (detail.Length > 0) section.Children.Add(PreferenceText(detail));
        return section;
    }

    private static TextBlock PreferenceText(string text) => new()
    {
        Text = text,
        FontSize = 12,
        TextWrapping = TextWrapping.Wrap,
        Foreground = UiTheme.Text2Brush
    };

    private static TextBlock PreferenceStatus(string id)
    {
        var status = PreferenceText("");
        status.Visibility = Visibility.Collapsed;
        AutomationProperties.SetAutomationId(status, id);
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        status.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) =>
        {
            status.Visibility = string.IsNullOrEmpty(status.Text) ? Visibility.Collapsed : Visibility.Visible;
            AutomationProperties.SetHelpText(status, status.Text);
            if (status.Visibility == Visibility.Visible &&
                FrameworkElementAutomationPeer.FromElement(status) is { } peer)
                peer.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
        });
        return status;
    }

    private static Button PreferenceButton(string title, string id)
    {
        var button = new Button { Content = title, HorizontalAlignment = HorizontalAlignment.Left };
        AutomationProperties.SetAutomationId(button, id);
        return button;
    }
}
