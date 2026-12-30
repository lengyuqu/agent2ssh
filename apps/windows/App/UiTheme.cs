using System;
using System.Collections.Generic;
using Microsoft.UI;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.UI;
using Windows.UI.ViewManagement;

namespace Agent2SSHNative;

/// <summary>
/// Dynamic theme engine and native Windows 11 chrome manager for XAML and C#-built UI.
/// Updates ThemeTokens.xaml brushes in-place so all open windows, dialogs, and controls
/// repaint immediately when switching Light / Dark / System / Named themes.
/// </summary>
internal static class UiTheme
{
    private static readonly List<(WeakReference<Window> Ref, bool CustomTitleBar, bool MicaAlt)> windows = new();
    private static UISettings? uiSettings;
    private static DispatcherQueue? uiDispatcher;
    private static bool initialized;

    internal static AppearanceTheme CurrentTheme { get; private set; } = AppearanceTheme.System;
    internal static TerminalPaletteChoice CurrentTerminalPaletteChoice { get; private set; } = TerminalPaletteChoice.System;
    internal static bool SystemIsDark { get; private set; } = true;
    internal static AppThemePalette CurrentPalette { get; private set; } = AppThemePalette.Dark;
    internal static TerminalPalette ActiveTerminalPalette { get; private set; } = TerminalPalette.Dark;

    internal static event Action? ThemeChanged;

    internal static Color ToWinColor(this ArgbColor color) => Color.FromArgb(color.A, color.R, color.G, color.B);

    // Live shared SolidColorBrush accessors (pointing at ThemeTokens.xaml instances).
    internal static SolidColorBrush Canvas0Brush => SharedBrush("Canvas0Brush", CurrentPalette.Canvas0);
    internal static SolidColorBrush Canvas1Brush => SharedBrush("Canvas1Brush", CurrentPalette.Canvas1);
    internal static SolidColorBrush Canvas2Brush => SharedBrush("Canvas2Brush", CurrentPalette.Canvas2);
    internal static SolidColorBrush Canvas3Brush => SharedBrush("Canvas3Brush", CurrentPalette.Canvas3);
    internal static SolidColorBrush LineBrush => SharedBrush("LineBrush", CurrentPalette.Line);
    internal static SolidColorBrush EdgeBrush => SharedBrush("EdgeBrush", CurrentPalette.Edge);
    internal static SolidColorBrush EdgeStrongBrush => SharedBrush("EdgeStrongBrush", CurrentPalette.EdgeStrong);
    internal static SolidColorBrush Text1Brush => SharedBrush("Text1Brush", CurrentPalette.Text1);
    internal static SolidColorBrush Text2Brush => SharedBrush("Text2Brush", CurrentPalette.Text2);
    internal static SolidColorBrush Text3Brush => SharedBrush("Text3Brush", CurrentPalette.Text3);
    internal static SolidColorBrush ActionBrush => SharedBrush("ActionBrush", CurrentPalette.Action);
    internal static SolidColorBrush ActionInkBrush => SharedBrush("ActionInkBrush", CurrentPalette.TextOnAccent);
    internal static SolidColorBrush ActionSubtleBrush => SharedBrush("ActionSubtleBrush", CurrentPalette.ActionSubtle);
    internal static SolidColorBrush ActionBorderBrush => SharedBrush("ActionBorderBrush", CurrentPalette.ActionBorder);
    internal static SolidColorBrush RiskLowBrush => SharedBrush("RiskLowBrush", CurrentPalette.RiskLow);
    internal static SolidColorBrush RiskMediumBrush => SharedBrush("RiskMediumBrush", CurrentPalette.RiskMedium);
    internal static SolidColorBrush RiskMediumBgBrush => SharedBrush("RiskMediumBgBrush", CurrentPalette.RiskMediumBg);
    internal static SolidColorBrush RiskMediumBorderBrush => SharedBrush("RiskMediumBorderBrush", CurrentPalette.RiskMediumBorder);
    internal static SolidColorBrush RiskHighBrush => SharedBrush("RiskHighBrush", CurrentPalette.RiskHigh);
    internal static SolidColorBrush RiskHighBgBrush => SharedBrush("RiskHighBgBrush", CurrentPalette.RiskHighBg);
    internal static SolidColorBrush RiskHighBorderBrush => SharedBrush("RiskHighBorderBrush", CurrentPalette.RiskHighBorder);
    internal static SolidColorBrush TransparentBrush { get; } = new(Colors.Transparent);

    internal static void Initialize(DispatcherQueue? dispatcher)
    {
        if (dispatcher != null) uiDispatcher = dispatcher;
        if (initialized) return;
        initialized = true;
        try
        {
            uiSettings = new UISettings();
            SystemIsDark = DetectSystemIsDark(uiSettings);
            uiSettings.ColorValuesChanged += OnSystemColorValuesChanged;
            uiSettings.AnimationsEnabledChanged += OnSystemColorValuesChanged;
        }
        catch (Exception)
        {
            SystemIsDark = true;
        }
        ApplyAppearance(CurrentTheme, CurrentTerminalPaletteChoice);
    }

    private static bool DetectSystemIsDark(UISettings settings)
    {
        var bg = settings.GetColorValue(UIColorType.Background);
        return (0.299 * bg.R + 0.587 * bg.G + 0.114 * bg.B) < 128.0;
    }

    private static void OnSystemColorValuesChanged(UISettings sender, object args)
    {
        void Refresh()
        {
            bool dark;
            try { dark = DetectSystemIsDark(sender); }
            catch (Exception) { return; }
            // Reduced motion and accessibility colors may change without a light/dark flip.
            SystemIsDark = dark;
            ApplyAppearance(CurrentTheme, CurrentTerminalPaletteChoice);
        }

        if (uiDispatcher != null) uiDispatcher.TryEnqueue(Refresh);
        else Refresh();
    }

    internal static void ApplyAppearance(AppearanceTheme theme, TerminalPaletteChoice terminalPalette)
    {
        CurrentTheme = theme;
        CurrentTerminalPaletteChoice = terminalPalette;
        CurrentPalette = AppThemePalette.Resolve(theme, SystemIsDark);
        ActiveTerminalPalette = TerminalPalette.Resolve(terminalPalette, SystemIsDark, theme);
        if (uiSettings is { } settings && MainWindow.Active is { } owner)
        {
            var system = Microsoft.UI.System.ThemeSettings.CreateForWindowId(owner.AppWindow.Id);
            if (system.HighContrast)
            {
                ArgbColor Read(UIElementType type)
                {
                    var c = settings.UIElementColor(type);
                    return new ArgbColor(255, c.R, c.G, c.B);
                }
                CurrentPalette = CurrentPalette.WithSystemContrast(Read(UIElementType.Window),
                    Read(UIElementType.WindowText), Read(UIElementType.Highlight), Read(UIElementType.HighlightText));
            }
            if (Application.Current.Resources.TryGetValue("ControlFeedback", out var value) && value is BrushTransition motion)
                motion.Duration = settings.AnimationsEnabled && !system.HighContrast
                    ? TimeSpan.FromMilliseconds(90) : TimeSpan.Zero;
        }

        UpdateResourceBrushes(CurrentPalette, ActiveTerminalPalette);
        ApplyToAllWindows();
        ThemeChanged?.Invoke();
    }

    internal static SolidColorBrush SharedBrush(string key, ArgbColor fallback)
    {
        if (Application.Current?.Resources is { } root && TryFindBrush(root, key, out var brush))
            return brush;
        return new SolidColorBrush(fallback.ToWinColor());
    }

    private static bool TryFindBrush(ResourceDictionary dictionary, string key, out SolidColorBrush brush)
    {
        if (dictionary.TryGetValue(key, out var direct) && direct is SolidColorBrush b)
        {
            brush = b;
            return true;
        }
        foreach (var merged in dictionary.MergedDictionaries)
        {
            if (TryFindBrush(merged, key, out brush))
                return true;
        }
        brush = null!;
        return false;
    }

    private static void SetBrushColor(ResourceDictionary dictionary, string key, ArgbColor color)
    {
        if (dictionary.TryGetValue(key, out var direct) && direct is SolidColorBrush brush)
            brush.Color = color.ToWinColor();
        foreach (var merged in dictionary.MergedDictionaries)
            SetBrushColor(merged, key, color);
    }

    private static void SetThemeDictBrush(ResourceDictionary themeDict, string key, ArgbColor color)
    {
        if (themeDict.TryGetValue(key, out var value) && value is SolidColorBrush brush)
            brush.Color = color.ToWinColor();
    }

    private static void SetThemeDictColor(ResourceDictionary themeDict, string key, ArgbColor color)
    {
        if (themeDict.ContainsKey(key))
            themeDict[key] = color.ToWinColor();
    }

    private static void UpdateResourceBrushes(AppThemePalette p, TerminalPalette terminal)
    {
        if (Application.Current?.Resources is not { } res) return;

        bool light = p.IsLight;
        ArgbColor switchTrackOff = light ? ArgbColor.FromArgb(0x200F172A) : ArgbColor.FromArgb(0x1AFFFFFF);
        ArgbColor switchTrackOffHover = light ? ArgbColor.FromArgb(0x2E0F172A) : ArgbColor.FromArgb(0x26FFFFFF);
        ArgbColor switchTrackOffBorder = light ? ArgbColor.FromArgb(0x360F172A) : ArgbColor.FromArgb(0x2CFFFFFF);
        ArgbColor switchKnobOff = light ? ArgbColor.FromRgb(0xFFFFFF) : ArgbColor.FromRgb(0xDCE5F0);
        ArgbColor switchKnobStroke = light ? ArgbColor.FromArgb(0x280F172A) : ArgbColor.FromArgb(0x26000000);
        ArgbColor checkUncheckedBg = light ? ArgbColor.FromArgb(0xEEFFFFFF) : ArgbColor.FromArgb(0x2405080F);
        ArgbColor checkBorder = light ? ArgbColor.FromArgb(0x440F172A) : ArgbColor.FromArgb(0x32FFFFFF);
        ArgbColor checkBorderHover = light ? ArgbColor.FromArgb(0x6E0F172A) : ArgbColor.FromArgb(0x52FFFFFF);
        ArgbColor subHeaderBg = light ? ArgbColor.FromArgb(0x060F172A) : ArgbColor.FromArgb(0x06FFFFFF);
        ArgbColor subFooterBg = light ? ArgbColor.FromArgb(0x050F172A) : ArgbColor.FromArgb(0x05FFFFFF);

        var updates = new (string Key, ArgbColor Color)[]
        {
            ("Canvas0Brush", p.Canvas0),
            ("Canvas0MicaBrush", p.Canvas0Mica),
            ("Canvas1Brush", p.Canvas1),
            ("Canvas2Brush", p.Canvas2),
            ("Canvas3Brush", p.Canvas3),
            ("CanvasHoverBrush", p.CanvasHover),
            ("CanvasPressedBrush", p.CanvasPressed),
            ("SidebarBrush", p.Sidebar),
            ("TabStripBrush", p.TabStrip),
            ("ToolbarBrush", p.Toolbar),
            ("FootBarBrush", p.FootBar),
            ("TerminalCanvasBrush", terminal.Background),
            ("TerminalInkBrush", terminal.Foreground),
            ("TerminalSelectionBrush", terminal.SelectionBackground),
            ("TerminalSelectionInkBrush", terminal.SelectionForeground),
            ("SurfaceOverlayBrush", p.SurfaceOverlay),
            ("SettingsSidebarSurfaceBrush", p.SettingsSidebar),
            ("SettingsCanvasBrush", p.SettingsCanvas),
            ("SettingsCardBrush", p.SettingsCard),
            ("SettingsCardHoverBrush", p.SettingsCardHover),
            ("SettingsCardBorderBrush", p.SettingsCardBorder),
            ("SettingsCardTopHighlightBrush", p.SettingsCardTopHighlight),
            ("SettingsInsetSurfaceBrush", p.SettingsInsetSurface),
            ("SettingsDividerBrush", p.SettingsDivider),
            ("SettingsRowSelectedBrush", p.ActionSubtle),
            ("SettingsBadgeBgBrush", p.SettingsBadgeBg),
            ("SettingsBadgeBorderBrush", p.SettingsBadgeBorder),
            ("SettingsNavActiveBgBrush", p.SettingsNavActiveBg),
            ("SettingsNavHoverBgBrush", p.SettingsNavHoverBg),
            ("SettingsSubHeaderBgBrush", subHeaderBg),
            ("SettingsSubFooterBgBrush", subFooterBg),
            ("ControlFillBrush", p.ControlFill),
            ("ControlHoverBrush", p.ControlHover),
            ("ControlPressedBrush", p.ControlPressed),
            ("ControlBorderBrush", p.ControlBorder),
            ("ControlBorderHoverBrush", p.ControlBorderHover),
            ("ControlSubtleFillBrush", p.ControlSubtleFill),
            ("ControlSubtleHoverBrush", p.ControlSubtleHover),
            ("InputBgBrush", p.InputBg),
            ("InputHoverBrush", p.InputHover),
            ("InputFocusBrush", p.InputFocus),
            ("FlyoutBgBrush", p.FlyoutBg),
            ("DialogSurfaceBrush", p.FlyoutBg with { A = 255 }),
            ("FlyoutBorderBrush", p.FlyoutBorder),
            ("KeycapBgBrush", p.KeycapBg),
            ("KeycapBorderBrush", p.KeycapBorder),
            ("OverlayScrimBrush", p.OverlayScrim),
            ("SwitchTrackOffBrush", switchTrackOff),
            ("SwitchTrackOffHoverBrush", switchTrackOffHover),
            ("SwitchTrackOffBorderBrush", switchTrackOffBorder),
            ("SwitchKnobOffBrush", switchKnobOff),
            ("SwitchKnobStrokeBrush", switchKnobStroke),
            ("CheckBoxUncheckedBgBrush", checkUncheckedBg),
            ("CheckBoxBorderBrush", checkBorder),
            ("CheckBoxBorderHoverBrush", checkBorderHover),
            ("Text1Brush", p.Text1),
            ("Text2Brush", p.Text2),
            ("Text3Brush", p.Text3),
            ("TextButtonBrush", p.TextButton),
            ("TextHoverBrush", p.TextHover),
            ("ActionInkBrush", p.TextOnAccent),
            ("ActionBrush", p.Action),
            ("ActionFillBrush", p.ActionFill),
            ("ActionHoverBrush", p.ActionFillHover),
            ("ActionPressedBrush", p.ActionFillPressed),
            ("ActionSubtleBrush", p.ActionSubtle),
            ("ActionSubtleHoverBrush", p.ActionSubtleHover),
            ("ActionBorderBrush", p.ActionBorder),
            ("ActionBorderHoverBrush", p.ActionBorderHover),
            ("ActionTextBrush", p.ActionText),
            ("ActionTextHoverBrush", p.ActionTextHover),
            ("LineBrush", p.Line),
            ("EdgeBrush", p.Edge),
            ("EdgeStrongBrush", p.EdgeStrong),
            ("RowHoverBrush", p.RowHover),
            ("RowPressedBrush", p.RowPressed),
            ("RowSelectedBrush", p.RowSelected),
            ("RowSelectedHoverBrush", p.RowSelectedHover),
            ("RowSelectedPressedBrush", p.RowSelectedPressed),
            ("RiskLowBrush", p.RiskLow),
            ("RiskMediumBrush", p.RiskMedium),
            ("RiskMediumBgBrush", p.RiskMediumBg),
            ("RiskMediumBorderBrush", p.RiskMediumBorder),
            ("RiskHighBrush", p.RiskHigh),
            ("RiskHighBgBrush", p.RiskHighBg),
            ("RiskHighBorderBrush", p.RiskHighBorder),
            ("DangerTextBrush", p.DangerText),
            ("DangerTextHoverBrush", p.DangerTextHover)
        };

        foreach (var (key, color) in updates)
            SetBrushColor(res, key, color);

        // Keep WinUI system ThemeDictionaries aligned for named themes (Dracula / Nord / Solarized / MidnightOps)
        // as well as Light / Dark.
        foreach (string dictKey in new[] { "Dark", "Light", "Default" })
        {
            if (res.ThemeDictionaries.TryGetValue(dictKey, out var obj) && obj is ResourceDictionary td)
            {
                SetThemeDictColor(td, "SystemAccentColor", p.ActionFill);
                SetThemeDictColor(td, "SystemAccentColorLight1", p.ActionFillHover);
                SetThemeDictColor(td, "SystemAccentColorLight2", p.ActionText);
                SetThemeDictColor(td, "SystemAccentColorDark1", p.ActionFillPressed);
                SetThemeDictColor(td, "SystemAccentColorDark2", p.ActionFillPressed);
                SetThemeDictBrush(td, "SolidBackgroundFillColorBaseBrush", p.SettingsCard);
                SetThemeDictBrush(td, "LayerOnMicaBaseAltFillColorDefaultBrush", p.RowSelected);
                SetThemeDictBrush(td, "AccentFillColorDefaultBrush", p.ActionFill);
                SetThemeDictBrush(td, "AccentFillColorSecondaryBrush", p.ActionFillHover);
                SetThemeDictBrush(td, "AccentFillColorTertiaryBrush", p.ActionFillPressed);
                SetThemeDictBrush(td, "TextOnAccentFillColorPrimaryBrush", p.TextOnAccent);
                SetThemeDictBrush(td, "TextOnAccentFillColorSecondaryBrush", p.Text1);
                SetThemeDictBrush(td, "ControlFillColorDefaultBrush", p.ControlFill);
                SetThemeDictBrush(td, "ControlFillColorSecondaryBrush", p.ControlHover);
                SetThemeDictBrush(td, "ControlFillColorTertiaryBrush", p.ControlPressed);
                SetThemeDictBrush(td, "ControlStrokeColorDefaultBrush", p.ControlBorder);
                SetThemeDictBrush(td, "ControlStrokeColorSecondaryBrush", p.ControlBorderHover);
                SetThemeDictBrush(td, "TextControlForeground", p.Text1);
                SetThemeDictBrush(td, "TextControlForegroundPointerOver", p.TextHover);
                SetThemeDictBrush(td, "TextControlForegroundFocused", p.TextHover);
                SetThemeDictBrush(td, "TextControlPlaceholderForeground", p.Text3);
                SetThemeDictBrush(td, "TextControlHeaderForeground", p.Text2);
                SetThemeDictBrush(td, "TextControlBackground", p.InputBg);
                SetThemeDictBrush(td, "TextControlBackgroundPointerOver", p.InputHover);
                SetThemeDictBrush(td, "TextControlBackgroundFocused", p.InputFocus);
                SetThemeDictBrush(td, "TextControlBorderBrush", p.ControlBorder);
                SetThemeDictBrush(td, "TextControlBorderBrushPointerOver", p.ControlBorderHover);
                SetThemeDictBrush(td, "TextControlBorderBrushFocused", p.ActionBorderHover);
                SetThemeDictBrush(td, "CardBackgroundFillColorDefaultBrush", p.SettingsCard);
                SetThemeDictBrush(td, "CardStrokeColorDefaultBrush", p.SettingsCardBorder);
                SetThemeDictBrush(td, "FlyoutPresenterBackground", p.FlyoutBg);
                SetThemeDictBrush(td, "FlyoutBorderThemeBrush", p.FlyoutBorder);
                SetThemeDictBrush(td, "MenuFlyoutPresenterBackground", p.FlyoutBg);
                SetThemeDictBrush(td, "MenuFlyoutPresenterBorderBrush", p.FlyoutBorder);
                SetThemeDictBrush(td, "MenuFlyoutItemBackgroundPointerOver", p.RowHover);
                SetThemeDictBrush(td, "MenuFlyoutItemBackgroundPressed", p.RowPressed);
                SetThemeDictBrush(td, "MenuFlyoutItemForeground", p.Text1);
                SetThemeDictBrush(td, "MenuFlyoutItemForegroundPointerOver", p.TextHover);
                SetThemeDictBrush(td, "MenuFlyoutSeparatorBackground", p.SettingsDivider);
                SetThemeDictBrush(td, "MenuFlyoutSubItemBackgroundPointerOver", p.RowHover);
                SetThemeDictBrush(td, "MenuFlyoutSubItemBackgroundPressed", p.RowPressed);
                SetThemeDictBrush(td, "MenuFlyoutSubItemForegroundPointerOver", p.TextHover);
                SetThemeDictBrush(td, "MenuFlyoutSubItemForegroundPressed", p.Text1);
                SetThemeDictBrush(td, "ToggleMenuFlyoutItemBackgroundPointerOver", p.RowHover);
                SetThemeDictBrush(td, "ToggleMenuFlyoutItemBackgroundPressed", p.RowPressed);
                SetThemeDictBrush(td, "ToolTipBackground", p.FlyoutBg);
                SetThemeDictBrush(td, "ToolTipBorderBrush", p.FlyoutBorder);
                SetThemeDictBrush(td, "ToolTipForeground", p.Text1);
                SetThemeDictBrush(td, "ContentDialogBackground", p.FlyoutBg);
                SetThemeDictBrush(td, "ContentDialogBorderBrush", p.FlyoutBorder);
                SetThemeDictBrush(td, "ContentDialogTopOverlay", p.FlyoutBg);
                SetThemeDictBrush(td, "ContentDialogSeparatorBorderBrush", p.SettingsDivider);
                SetThemeDictBrush(td, "ContentDialogSmokeFill", p.OverlayScrim);
                SetThemeDictBrush(td, "TabViewItemHeaderBackgroundPointerOver", p.RowHover);
                SetThemeDictBrush(td, "TabViewItemHeaderBackgroundPressed", p.RowPressed);
                SetThemeDictBrush(td, "TabViewItemHeaderBackgroundSelected", p.RowSelected);
                SetThemeDictBrush(td, "TabViewItemHeaderForeground", p.Text2);
                SetThemeDictBrush(td, "TabViewItemHeaderForegroundSelected", p.Text1);
                SetThemeDictBrush(td, "TabViewItemHeaderCloseButtonForeground", p.Text2);
                SetThemeDictBrush(td, "TabViewItemHeaderCloseButtonForegroundPointerOver", p.TextHover);
                SetThemeDictBrush(td, "TabViewBorderBrush", p.Line);
                SetThemeDictBrush(td, "PivotHeaderForegroundUnselectedBrush", p.Text2);
                SetThemeDictBrush(td, "PivotHeaderForegroundPointerOverBrush", p.Text1);
                SetThemeDictBrush(td, "PivotHeaderForegroundSelectedBrush", p.TextHover);
                SetThemeDictBrush(td, "PivotHeaderItemForegroundUnselected", p.Text2);
                SetThemeDictBrush(td, "PivotHeaderItemForegroundUnselectedPointerOver", p.Text1);
                SetThemeDictBrush(td, "PivotHeaderItemForegroundSelected", p.TextHover);
                SetThemeDictBrush(td, "PivotHeaderItemSelectedPipeFill", p.Action);
                SetThemeDictBrush(td, "ExpanderHeaderForeground", p.Text1);
                SetThemeDictBrush(td, "ExpanderHeaderForegroundPointerOver", p.TextHover);
                SetThemeDictBrush(td, "ExpanderHeaderBackground", p.SettingsCard);
                SetThemeDictBrush(td, "ExpanderHeaderBackgroundPointerOver", p.SettingsCardHover);
                SetThemeDictBrush(td, "ExpanderHeaderBackgroundPressed", p.ControlPressed);
                SetThemeDictBrush(td, "ExpanderContentBackground", p.SettingsSubFooterBgFallback(light));
                SetThemeDictBrush(td, "ExpanderHeaderBorderBrush", p.SettingsCardBorder);
                SetThemeDictBrush(td, "ExpanderHeaderBorderPointerOverBrush", p.ControlBorderHover);
                SetThemeDictBrush(td, "ExpanderHeaderBorderPressedBrush", p.ControlBorder);
                SetThemeDictBrush(td, "ExpanderContentBorderBrush", p.SettingsCardBorder);
                SetThemeDictBrush(td, "ExpanderChevronForeground", p.Text2);
                SetThemeDictBrush(td, "ExpanderChevronPointerOverForeground", p.Text1);
                SetThemeDictBrush(td, "ListViewItemBackgroundPointerOver", p.RowHover);
                SetThemeDictBrush(td, "ListViewItemBackgroundPressed", p.RowPressed);
                SetThemeDictBrush(td, "ListViewItemBackgroundSelected", p.RowSelected);
                SetThemeDictBrush(td, "ListViewItemBackgroundSelectedPointerOver", p.RowSelectedHover);
                SetThemeDictBrush(td, "ListViewItemBackgroundSelectedPressed", p.RowSelectedPressed);
                SetThemeDictBrush(td, "ListViewItemForeground", p.Text1);
                SetThemeDictBrush(td, "ListViewItemForegroundPointerOver", p.TextHover);
                SetThemeDictBrush(td, "ListViewItemForegroundSelected", p.TextHover);
                SetThemeDictBrush(td, "ListViewItemCheckBoxBrush", p.ActionFill);
                SetThemeDictBrush(td, "ListViewItemCheckBoxSelectedBrush", p.ActionFill);
                SetThemeDictBrush(td, "ListViewItemCheckBoxSelectedPointerOverBrush", p.ActionFillHover);
                SetThemeDictBrush(td, "ListViewItemCheckBrush", p.TextOnAccent);
                SetThemeDictBrush(td, "ListViewItemSelectionIndicatorBrush", p.Action);
                SetThemeDictBrush(td, "SliderTrackFill", switchTrackOff);
                SetThemeDictBrush(td, "SliderTrackFillPointerOver", switchTrackOffHover);
                SetThemeDictBrush(td, "SliderTrackValueFill", p.ActionFill);
                SetThemeDictBrush(td, "SliderTrackValueFillPointerOver", p.ActionFillHover);
                SetThemeDictBrush(td, "SliderTrackValueFillPressed", p.ActionFillPressed);
                SetThemeDictBrush(td, "SliderOuterThumbBackground", p.ActionFill);
                SetThemeDictBrush(td, "ScrollBarThumbFill", light ? ArgbColor.FromArgb(0x2E0F172A) : ArgbColor.FromArgb(0x2EFFFFFF));
                SetThemeDictBrush(td, "ScrollBarThumbFillPointerOver", light ? ArgbColor.FromArgb(0x480F172A) : ArgbColor.FromArgb(0x48FFFFFF));
                SetThemeDictBrush(td, "ScrollBarThumbFillPressed", light ? ArgbColor.FromArgb(0x600F172A) : ArgbColor.FromArgb(0x60FFFFFF));
                SetThemeDictBrush(td, "NumberBoxPopupBackground", p.FlyoutBg);
                SetThemeDictBrush(td, "NumberBoxPopupBorderBrush", p.FlyoutBorder);
                SetThemeDictBrush(td, "ComboBoxBackground", p.ControlFill);
                SetThemeDictBrush(td, "ComboBoxBackgroundPointerOver", p.ControlHover);
                SetThemeDictBrush(td, "ComboBoxBackgroundPressed", p.ControlPressed);
                SetThemeDictBrush(td, "ComboBoxBorderBrush", p.ControlBorder);
                SetThemeDictBrush(td, "ComboBoxBorderBrushPointerOver", p.ControlBorderHover);
                SetThemeDictBrush(td, "ComboBoxDropDownBackground", p.FlyoutBg);
                SetThemeDictBrush(td, "ComboBoxDropDownBorderBrush", p.FlyoutBorder);
                SetThemeDictBrush(td, "ButtonBackground", p.ControlFill);
                SetThemeDictBrush(td, "ButtonBackgroundPointerOver", p.ControlHover);
                SetThemeDictBrush(td, "ButtonBackgroundPressed", p.ControlPressed);
                SetThemeDictBrush(td, "ButtonBorderBrush", p.ControlBorder);
                SetThemeDictBrush(td, "ButtonBorderBrushPointerOver", p.ControlBorderHover);
                SetThemeDictBrush(td, "ButtonForeground", p.Text1);
                SetThemeDictBrush(td, "ButtonForegroundPointerOver", p.TextHover);
                SetThemeDictBrush(td, "AccentButtonBackground", p.ActionFill);
                SetThemeDictBrush(td, "AccentButtonBackgroundPointerOver", p.ActionFillHover);
                SetThemeDictBrush(td, "AccentButtonBackgroundPressed", p.ActionFillPressed);
                SetThemeDictBrush(td, "AccentButtonBorderBrush", p.ActionBorder);
                SetThemeDictBrush(td, "AccentButtonForeground", p.TextOnAccent);
                SetThemeDictBrush(td, "AccentButtonForegroundPointerOver", p.TextOnAccent);
                SetThemeDictBrush(td, "AccentButtonForegroundPressed", p.TextOnAccent);
                SetThemeDictBrush(td, "ToggleButtonBackground", p.ControlFill);
                SetThemeDictBrush(td, "ToggleButtonBackgroundPointerOver", p.ControlHover);
                SetThemeDictBrush(td, "ToggleButtonBackgroundPressed", p.ControlPressed);
                SetThemeDictBrush(td, "ToggleButtonBorderBrush", p.ControlBorder);
                SetThemeDictBrush(td, "ToggleButtonBackgroundChecked", p.ActionSubtle);
                SetThemeDictBrush(td, "ToggleButtonBackgroundCheckedPointerOver", p.ActionSubtleHover);
                SetThemeDictBrush(td, "ToggleButtonBackgroundCheckedPressed", p.ActionSubtle);
                SetThemeDictBrush(td, "ToggleButtonBorderBrushChecked", p.ActionBorder);
                SetThemeDictBrush(td, "ToggleButtonBorderBrushCheckedPointerOver", p.ActionBorderHover);
                SetThemeDictBrush(td, "ToggleButtonForegroundChecked", p.ActionText);
                SetThemeDictBrush(td, "ToggleButtonForegroundCheckedPointerOver", p.ActionTextHover);
            }
        }
    }

    private static ArgbColor SettingsSubFooterBgFallback(this AppThemePalette _, bool light) =>
        light ? ArgbColor.FromArgb(0x050F172A) : ArgbColor.FromArgb(0x05FFFFFF);

    // Dialog popups have their own visual root. In particular, an Expander in a light
    // dialog over a dark desktop otherwise resolves its native foreground from the OS.
    internal static async System.Threading.Tasks.Task<ContentDialogResult> ShowThemedAsync(this ContentDialog dialog)
    {
        void ApplyDialogTheme() =>
            dialog.RequestedTheme = CurrentPalette.IsLight ? ElementTheme.Light : ElementTheme.Dark;

        ApplyDialogTheme();
        ThemeChanged += ApplyDialogTheme;
        try { return await dialog.ShowAsync(); }
        finally { ThemeChanged -= ApplyDialogTheme; }
    }

    internal static void ApplyWindowChrome(Window window, bool customTitleBar = false, bool micaAlt = true)
    {
        RegisterWindow(window, customTitleBar, micaAlt);
        ApplyToWindow(window, customTitleBar, micaAlt);
    }

    private static void RegisterWindow(Window window, bool customTitleBar, bool micaAlt)
    {
        for (int i = windows.Count - 1; i >= 0; i--)
        {
            if (!windows[i].Ref.TryGetTarget(out var existing))
            {
                windows.RemoveAt(i);
                continue;
            }
            if (ReferenceEquals(existing, window))
            {
                windows[i] = (windows[i].Ref, customTitleBar, micaAlt);
                return;
            }
        }
        windows.Add((new WeakReference<Window>(window), customTitleBar, micaAlt));
        window.Closed += (_, _) =>
        {
            for (int i = windows.Count - 1; i >= 0; i--)
            {
                if (!windows[i].Ref.TryGetTarget(out var target) || ReferenceEquals(target, window))
                    windows.RemoveAt(i);
            }
        };
    }

    private static void ApplyToAllWindows()
    {
        for (int i = windows.Count - 1; i >= 0; i--)
        {
            if (!windows[i].Ref.TryGetTarget(out var target))
            {
                windows.RemoveAt(i);
                continue;
            }
            try { ApplyToWindow(target, windows[i].CustomTitleBar, windows[i].MicaAlt); }
            catch (Exception) { }
        }
    }

    private static void ApplyToWindow(Window window, bool customTitleBar, bool micaAlt)
    {
        var p = CurrentPalette;
        try
        {
            if (p.UseMicaBackdrop && MicaController.IsSupported())
            {
                var desiredKind = micaAlt ? MicaKind.BaseAlt : MicaKind.Base;
                if (window.SystemBackdrop is not MicaBackdrop existing || existing.Kind != desiredKind)
                    window.SystemBackdrop = new MicaBackdrop { Kind = desiredKind };
            }
            else if (window.SystemBackdrop != null)
            {
                window.SystemBackdrop = null;
            }
        }
        catch (Exception) { }

        if (window.Content is FrameworkElement fe)
        {
            var elementTheme = p.IsLight ? ElementTheme.Light : ElementTheme.Dark;
            if (fe.RequestedTheme != elementTheme)
                fe.RequestedTheme = elementTheme;
            if (fe is Panel rootPanel && (rootPanel.Background == null || ReferenceEquals(rootPanel.Background, Canvas1Brush) ||
                                          rootPanel.Tag as string == "ui-theme-surface"))
            {
                if (rootPanel.Background == null) rootPanel.Tag = "ui-theme-surface";
                rootPanel.Background = Canvas1Brush;
            }
        }

        try
        {
            var bar = window.AppWindow.TitleBar;
            if (customTitleBar)
            {
                bar.ButtonBackgroundColor = Colors.Transparent;
                bar.ButtonInactiveBackgroundColor = Colors.Transparent;
            }
            else
            {
                bar.BackgroundColor = p.Canvas0.ToWinColor();
                bar.InactiveBackgroundColor = p.Canvas0.ToWinColor();
                bar.ForegroundColor = p.Text1.ToWinColor();
                bar.InactiveForegroundColor = p.CaptionInactiveFg.ToWinColor();
                bar.ButtonBackgroundColor = p.Canvas0.ToWinColor();
                bar.ButtonInactiveBackgroundColor = p.Canvas0.ToWinColor();
            }
            bar.ButtonForegroundColor = p.CaptionFg.ToWinColor();
            bar.ButtonInactiveForegroundColor = p.CaptionInactiveFg.ToWinColor();
            bar.ButtonHoverBackgroundColor = p.CaptionHoverBg.ToWinColor();
            bar.ButtonHoverForegroundColor = p.CaptionHoverFg.ToWinColor();
            bar.ButtonPressedBackgroundColor = p.CaptionPressedBg.ToWinColor();
            bar.ButtonPressedForegroundColor = p.CaptionPressedFg.ToWinColor();
        }
        catch (Exception) { }
    }

    internal static void ApplySurface(Panel root)
    {
        if (root.Background == null)
        {
            root.Tag = "ui-theme-surface";
            root.Background = Canvas1Brush;
        }
    }

    internal static Border Card(UIElement child, Thickness? padding = null, double radius = 10) => new()
    {
        Background = SharedBrush("SettingsCardBrush", CurrentPalette.SettingsCard),
        BorderBrush = SharedBrush("SettingsCardBorderBrush", CurrentPalette.SettingsCardBorder),
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(radius),
        Padding = padding ?? new Thickness(16, 14, 16, 14),
        Child = child
    };

    internal static Border SettingsGroup(params UIElement[] rows)
    {
        var stack = new StackPanel();
        for (int i = 0; i < rows.Length; i++)
        {
            if (i > 0) stack.Children.Add(SettingsDivider());
            stack.Children.Add(rows[i]);
        }
        return new Border
        {
            Background = SharedBrush("SettingsCardBrush", CurrentPalette.SettingsCard),
            BorderBrush = SharedBrush("SettingsCardBorderBrush", CurrentPalette.SettingsCardBorder),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Child = stack
        };
    }

    internal static Border SettingsDivider() => new()
    {
        Height = 1,
        Background = SharedBrush("SettingsDividerBrush", CurrentPalette.SettingsDivider),
        Margin = new Thickness(16, 0, 16, 0)
    };

    internal static Grid SettingsRow(string title, string? description, UIElement? control, Thickness? padding = null)
    {
        var row = new Grid
        {
            Padding = padding ?? new Thickness(16, 13, 16, 13),
            ColumnSpacing = 14
        };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var copy = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        copy.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = 13.5,
            FontWeight = Microsoft.UI.Text.FontWeights.Medium,
            Foreground = Text1Brush,
            TextWrapping = TextWrapping.Wrap
        });
        if (!string.IsNullOrEmpty(description))
        {
            copy.Children.Add(new TextBlock
            {
                Text = description,
                FontSize = 12,
                LineHeight = 18,
                Foreground = Text2Brush,
                TextWrapping = TextWrapping.Wrap
            });
        }
        row.Children.Add(copy);
        if (control is FrameworkElement fe)
        {
            fe.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(fe, 1);
            row.Children.Add(fe);
        }
        return row;
    }

    internal static Border SettingsWarningBanner(UIElement content) => new()
    {
        Background = RiskMediumBgBrush,
        BorderBrush = RiskMediumBorderBrush,
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(8),
        Padding = new Thickness(12, 10, 12, 10),
        Child = content
    };

    internal static Border SettingsMonoBox(UIElement content) => new()
    {
        Background = SharedBrush("SettingsInsetSurfaceBrush", CurrentPalette.SettingsInsetSurface),
        BorderBrush = SharedBrush("SettingsCardBorderBrush", CurrentPalette.SettingsCardBorder),
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(8),
        Padding = new Thickness(12, 10, 12, 10),
        Child = content
    };

    internal static TextBlock SettingsSectionTitle(string text) => new()
    {
        Text = text,
        FontSize = 12,
        FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
        Foreground = Text3Brush,
        Margin = new Thickness(6, 2, 0, 7)
    };

    // Apply explicit roles at construction. Labels, enabled state, shortcuts and command bindings
    // continue to be owned by each window, including operations whose text changes after a read.
    internal static void ToolActions(Button[]? primary = null, Button[]? quiet = null, Button[]? danger = null)
    {
        foreach (var button in primary ?? []) StyleButton(button, "PrimaryButtonStyle");
        foreach (var button in quiet ?? []) StyleButton(button, "GhostButtonStyle");
        foreach (var button in danger ?? []) StyleButton(button, "DangerButtonStyle");
    }

    // Bound the outer scroll extent, so star-sized lists keep virtualization. At small
    // sizes the whole form can scroll, rather than clipping a row of actions.
    internal static ScrollViewer ToolViewport(Grid body, Func<double, double> minimumHeight)
    {
        ApplySurface(body);
        var viewport = new ScrollViewer
        {
            Content = body, HorizontalScrollMode = ScrollMode.Disabled,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto
        };
        viewport.SizeChanged += (_, e) =>
            body.Height = Math.Max(minimumHeight(e.NewSize.Width), e.NewSize.Height);
        return viewport;
    }

    internal static void CompactInfo(TextBlock block, int lines = 1)
    {
        block.MaxLines = lines;
        block.TextTrimming = TextTrimming.CharacterEllipsis;
        block.IsTextSelectionEnabled = true;
        void Sync()
        {
            block.Visibility = string.IsNullOrWhiteSpace(block.Text) ? Visibility.Collapsed : Visibility.Visible;
            ToolTipService.SetToolTip(block, block.Text);
        }
        block.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) => Sync());
        Sync();
    }

    internal static Grid SourceDetails(TextBlock source)
    {
        // The live source remains in its original text block for selection and automation.
        // The flyout is refreshed from it, so switching services cannot leave stale detail.
        CompactInfo(source);
        source.VerticalAlignment = VerticalAlignment.Center;
        var full = new TextBlock { MaxWidth = 520, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap };
        var popup = new Flyout { Content = full };
        var show = StyleButton(new Button { Content = "来源详情", Flyout = popup,
            MinHeight = 26, Padding = new Thickness(8, 2, 8, 2), FontSize = 12 }, "GhostButtonStyle");
        var line = new Grid { ColumnSpacing = 8 };
        line.ColumnDefinitions.Add(new());
        line.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        line.Children.Add(source);
        Grid.SetColumn(show, 1);
        line.Children.Add(show);
        void Update()
        {
            full.Text = source.Text;
            line.Visibility = string.IsNullOrWhiteSpace(source.Text) ? Visibility.Collapsed : Visibility.Visible;
            if (line.Visibility == Visibility.Collapsed) popup.Hide();
        }
        source.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) => Update());
        Update();
        return line;
    }

    internal static Border SourceBar(ComboBox selector, params FrameworkElement[] actions)
    {
        var row = new ActionRow();
        var icon = new Border
        {
            Width = 32, Height = 32, CornerRadius = new CornerRadius(8),
            VerticalAlignment = VerticalAlignment.Bottom, Background = ActionSubtleBrush,
            Child = new FontIcon { Glyph = "\uE968", FontSize = 16, Foreground = ActionBrush }
        };
        row.Children.Add(icon);
        row.Children.Add(selector);
        foreach (var action in actions)
        {
            action.VerticalAlignment = VerticalAlignment.Bottom;
            row.Children.Add(action);
        }
        return Card(row, new Thickness(12, 9, 12, 11));
    }

    internal static void ToolStatus(TextBlock status, TextBlock? heading = null)
    {
        status.Foreground = Text2Brush;
        status.FontSize = 12;
        status.LineHeight = 18;
        status.TextWrapping = TextWrapping.Wrap;
        if (heading == null) return;
        heading.Foreground = Text1Brush;
        heading.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        heading.FontSize = 14;
    }

    internal static void ToolLists(params ListView[] lists)
    {
        foreach (var list in lists)
        {
            list.Background = SharedBrush("SettingsCardBrush", CurrentPalette.SettingsCard);
            list.BorderBrush = SharedBrush("SettingsCardBorderBrush", CurrentPalette.SettingsCardBorder);
            list.BorderThickness = new Thickness(1);
            list.CornerRadius = new CornerRadius(9);
            list.Padding = new Thickness(4);
            list.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        }
    }

    internal static Button StyleButton(Button button, string styleKey)
    {
        if (Application.Current?.Resources.TryGetValue(styleKey, out var resource) == true && resource is Style style)
            button.Style = style;
        return button;
    }
}
