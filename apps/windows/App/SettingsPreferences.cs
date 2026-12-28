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
    private bool settingsMinimizeOnClose;
    private string? settingsLifecycleNotice, settingsFontNotice;
    private ComboBox? settingsLayoutPicker;
    private TextBlock? settingsLayoutStatus;
    private bool syncingSettingsLayout;

    private void InitializeSettingsPreferences()
    {
        settingsLifecycleNotice = LoadSettingsPreference("close-to-taskbar", bool.TryParse, out settingsMinimizeOnClose);
        settingsFontNotice = LoadSettingsPreference("terminal-font-size", TryParseSettingsTerminalSize, out int savedSize);
        if (savedSize != 0) settingsTerminalSize = savedSize;
        ChangeFont(settingsTerminalSize);
    }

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

        var reset = PreferenceButton("恢复默认", "SettingsTerminalFontReset");
        UiTheme.StyleButton(reset, "SettingsGhostButtonStyle");
        var sizeControls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        sizeControls.Children.Add(sizePicker);
        sizeControls.Children.Add(reset);

        var sampleText = new TextBlock
        {
            FontFamily = new FontFamily("Cascadia Mono"),
            FontSize = settingsTerminalSize,
            TextWrapping = TextWrapping.Wrap,
            Foreground = UiTheme.Text1Brush
        };
        sampleText.Inlines.Add(new Run { Text = "user@host", Foreground = new SolidColorBrush(Color.FromArgb(0xFF, 0x34, 0xD3, 0x99)) });
        sampleText.Inlines.Add(new Run { Text = ":", Foreground = UiTheme.Text3Brush });
        sampleText.Inlines.Add(new Run { Text = "~/app", Foreground = new SolidColorBrush(Color.FromArgb(0xFF, 0x60, 0xA5, 0xFA)) });
        sampleText.Inlines.Add(new Run { Text = "$ ", Foreground = UiTheme.ActionBrush });
        sampleText.Inlines.Add(new Run { Text = "ls   中文   0123456789", Foreground = UiTheme.Text1Brush });

        var metaLabel = new TextBlock
        {
            Text = $"Cascadia Mono · {settingsTerminalSize} px",
            FontFamily = new FontFamily("Cascadia Mono"),
            FontSize = 11,
            Foreground = UiTheme.Text3Brush,
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Center
        };
        var dots = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
        foreach (var hex in new[] { Color.FromArgb(0x88, 0xFF, 0x5F, 0x56), Color.FromArgb(0x88, 0xFF, 0xBD, 0x2E), Color.FromArgb(0x88, 0x27, 0xC9, 0x3F) })
            dots.Children.Add(new Border { Width = 8, Height = 8, CornerRadius = new CornerRadius(4), Background = new SolidColorBrush(hex) });
        var terminalChrome = new Grid
        {
            Padding = new Thickness(12, 7, 12, 7),
            Background = new SolidColorBrush(Color.FromArgb(0x10, 0xFF, 0xFF, 0xFF)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(0x12, 0xFF, 0xFF, 0xFF)),
            BorderThickness = new Thickness(0, 0, 0, 1)
        };
        terminalChrome.Children.Add(dots);
        terminalChrome.Children.Add(metaLabel);

        var bodyWrap = new StackPanel { Padding = new Thickness(14, 12, 14, 14), Spacing = 4 };
        bodyWrap.Children.Add(sampleText);

        var previewStack = new StackPanel();
        previewStack.Children.Add(terminalChrome);
        previewStack.Children.Add(bodyWrap);

        var previewSurface = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(0xFF, 0x08, 0x0B, 0x12)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF)),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(9),
            Child = previewStack
        };
        var previewWrap = new StackPanel { Spacing = 8, Padding = new Thickness(16, 12, 16, 16) };
        previewWrap.Children.Add(previewSurface);

        var fontStatus = PreferenceStatus("SettingsTerminalFontStatus");
        fontStatus.Text = settingsFontNotice ?? "";
        previewWrap.Children.Add(fontStatus);

        void ApplySize(int size)
        {
            settingsTerminalSize = size;
            ChangeFont(size);
            sampleText.FontSize = size;
            metaLabel.Text = $"Cascadia Mono · {size} px";
            settingsFontNotice = SaveSettingsPreference("terminal-font-size", size.ToString(System.Globalization.CultureInfo.InvariantCulture));
            fontStatus.Text = settingsFontNotice ?? $"已保存 · {size} px";
        }
        sizePicker.SelectionChanged += (_, _) =>
        {
            if (sizePicker.SelectedItem is int size) ApplySize(size);
        };
        reset.Click += (_, _) =>
        {
            if (settingsTerminalSize != DefaultSettingsTerminalSize)
                sizePicker.SelectedItem = DefaultSettingsTerminalSize;
            else
                ApplySize(DefaultSettingsTerminalSize);
        };

        var terminalSection = new StackPanel();
        terminalSection.Children.Add(UiTheme.SettingsSectionTitle("终端字体"));
        terminalSection.Children.Add(UiTheme.SettingsGroup(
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

        return PreferencePage(terminalSection, workspaceSection);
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
