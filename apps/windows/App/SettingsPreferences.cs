using System;
using System.IO;
using System.Linq;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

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
            Header = "关闭主窗口时最小化到任务栏",
            IsOn = settingsMinimizeOnClose,
            OnContent = "保留会话并继续运行",
            OffContent = "按退出流程关闭客户端"
        };
        AutomationProperties.SetAutomationId(toggle, "SettingsMinimizeOnClose");
        var feedback = PreferenceStatus("SettingsLifecycleStatus");
        feedback.Text = settingsLifecycleNotice ?? "";
        toggle.Toggled += (_, _) =>
        {
            settingsMinimizeOnClose = toggle.IsOn;
            settingsLifecycleNotice = SaveSettingsPreference("close-to-taskbar", settingsMinimizeOnClose.ToString());
            feedback.Text = settingsLifecycleNotice ?? "已保存";
        };
        var window = PreferenceSection("关闭主窗口",
            "最小化时继续运行终端与客户端传输。点击任务栏图标恢复窗口。");
        window.Children.Add(toggle);
        window.Children.Add(feedback);

        var exit = PreferenceSection("退出客户端",
            "退出前会检查本地会话、传输与草稿。共享 daemon 继续运行。");
        var exitButton = PreferenceButton("退出客户端…", "SettingsExitClient");
        exitButton.Click += async (_, _) => await RequestMainWindowExitAsync(allowMinimize: false);
        exit.Children.Add(exitButton);
        return PreferencePage(window, exit);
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
            Header = "默认终端字号",
            ItemsSource = sizes,
            SelectedItem = settingsTerminalSize,
            MinWidth = 144
        };
        AutomationProperties.SetAutomationId(sizePicker, "SettingsTerminalFontSize");
        var sample = new TextBlock
        {
            Text = "user@host:~$ ls   中文   0123456789",
            FontFamily = new FontFamily("Cascadia Mono"),
            FontSize = settingsTerminalSize,
            TextWrapping = TextWrapping.Wrap,
            Foreground = UiTheme.Text1Brush
        };
        var fontStatus = PreferenceStatus("SettingsTerminalFontStatus");
        fontStatus.Text = settingsFontNotice ?? "";
        var reset = PreferenceButton("恢复默认字号", "SettingsTerminalFontReset");
        void ApplySize(int size)
        {
            settingsTerminalSize = size;
            ChangeFont(size);
            sample.FontSize = size;
            settingsFontNotice = SaveSettingsPreference("terminal-font-size", size.ToString(System.Globalization.CultureInfo.InvariantCulture));
            fontStatus.Text = settingsFontNotice ?? "已保存";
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
        var terminal = PreferenceSection("终端",
            "立即应用到主窗口的终端。终端工具栏仍可临时缩放，点击工具栏里的字号可回到此设置。");
        terminal.Children.Add(sizePicker);
        terminal.Children.Add(UiTheme.Card(sample));
        terminal.Children.Add(reset);
        terminal.Children.Add(fontStatus);

        var modes = Enum.GetValues<LayoutMode>();
        var modePicker = new ComboBox
        {
            Header = "工作区布局",
            ItemsSource = modes.Select(ModeTitle).ToArray(),
            MinWidth = 144
        };
        settingsLayoutPicker = modePicker;
        settingsLayoutStatus = PreferenceStatus("SettingsLayoutStatus");
        AutomationProperties.SetAutomationId(modePicker, "SettingsWorkspaceLayout");
        modePicker.SelectionChanged += (_, _) =>
        {
            if (!syncingSettingsLayout && modePicker.SelectedIndex >= 0)
            {
                SelectMode(modes[modePicker.SelectedIndex]);
                RefreshAppearanceSettingsLayout();
            }
        };
        RefreshAppearanceSettingsLayout();
        var workspace = PreferenceSection("工作区",
            "每种布局单独记住面板显隐和尺寸。");
        workspace.Children.Add(modePicker);
        workspace.Children.Add(settingsLayoutStatus);
        return PreferencePage(terminal, workspace);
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

    private static StackPanel PreferencePage(params StackPanel[] sections)
    {
        var page = new StackPanel { Spacing = 12 };
        foreach (var section in sections) page.Children.Add(UiTheme.Card(section));
        return page;
    }

    private static StackPanel PreferenceSection(string title, string detail)
    {
        var section = new StackPanel { Spacing = 10 };
        section.Children.Add(new TextBlock
        {
            Text = title,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            FontSize = 15,
            Foreground = UiTheme.Text1Brush
        });
        if (detail.Length > 0) section.Children.Add(PreferenceText(detail));
        return section;
    }

    private static TextBlock PreferenceText(string text) => new()
    {
        Text = text,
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
