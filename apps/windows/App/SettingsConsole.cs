using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Agent2SSHNative;

/// <summary>One settings sidebar. Page ids describe user tasks, targets identify a control
/// inside the page. Keep editors mounted while switching, including the two sync tabs.</summary>
public sealed partial class MainWindow
{
    private bool settingsOpen;
    private bool settingsComposing;
    private string settingsCategory = "lifecycle";
    private object? settingsReturnFocus;
    private Grid? settingsTool;
    private readonly System.Collections.Generic.Dictionary<string, FrameworkElement> preferencePanes = new();
    private readonly System.Runtime.CompilerServices.ConditionalWeakTable<TextBox, object> hookedInputs = new();

    internal void OpenSettingsClick(object sender, RoutedEventArgs e) => OpenSettings(settingsCategory);

    internal void OpenSettings(string category)
    {
        if (closed || closeDialog) return;
        bool opening = !settingsOpen;
        if (opening)
        {
            settingsReturnFocus = FocusManager.GetFocusedElement(Root.XamlRoot);
            settingsOpen = true;
            SettingsOverlay.Visibility = Visibility.Visible;
            settingsComposing = false;
        }
        var page = category switch
        {
            "config" or "webdav" => "configSync",
            "algo" => "connection",
            "redact" => "security",
            "webhook" => "notifications",
            "highlight" => "terminal",
            "mcp" or "cli" or "skills" => "integrations",
            "services" => "diagnostics",
            _ => category
        };
        NavigateSettings(page, category);
        if (opening)
        {
            SettingsSidebar.ClearSearch();
            Root.DispatcherQueue.TryEnqueue(() =>
            {
                if (settingsOpen && !closed) SettingsSidebar.FocusSearch();
            });
        }
        if (client == null && finding == null) _ = DiscoverHosts();
    }

    internal void FocusSettingsCategoryItem() => SettingsSidebar.FocusSearch();

    private void HookSettingsComposition()
    {
        if (!settingsOpen || closed) return;
        Hook(SettingsOverlay);

        void Hook(DependencyObject node)
        {
            int count = VisualTreeHelper.GetChildrenCount(node);
            for (int i = 0; i < count; i++)
            {
                var child = VisualTreeHelper.GetChild(node, i);
                if (child is TextBox box && hookedInputs.TryAdd(box, new object()))
                {
                    box.TextCompositionStarted += (_, _) => settingsComposing = settingsOpen;
                    box.TextCompositionEnded += (_, _) => settingsComposing = false;
                    box.LostFocus += (_, _) => settingsComposing = false;
                }
                Hook(child);
            }
        }
    }

    private void NavigateSettings(string page, string? target)
    {
        if (!settingsOpen || closed) return;
        var view = SettingsOverlayViewHost;
        var tools = ManagementPageViewHost;
        SettingsSidebar.SelectPage(page);
        string title = SettingsNavigation.Title(page);
        view.Heading.Text = $"设置  /  {title}";
        AutomationProperties.SetName(SettingsOverlay, $"设置 · {title}");
        settingsCategory = page switch
        {
            "configSync" => target == "webdav" ? "webdav" : "config",
            "integrations" => target is "cli" or "skills" ? target : "mcp",
            _ => page
        };

        // A reference lookup must never outlive its visible resource or select a host after leaving.
        if (settingsTool != null)
        {
            managementRead++;
            BeginManagementReferences(null);
            settingsTool.Visibility = Visibility.Collapsed;
        }
        settingsTool = page switch
        {
            "keys" => KeysPane,
            "groups" => tools.GroupsPane,
            "proxies" => ProxyPane,
            "trust" => tools.TrustPane,
            "snippets" => SnippetPane,
            "integrations" => AgentPane,
            "recordings" => RecordingPane,
            "diagnostics" => DiagnosticsPane,
            "about" => HelpPane,
            _ => null
        };
        static Visibility Visible(bool show) => show ? Visibility.Visible : Visibility.Collapsed;
        tools.Visibility = Visible(settingsTool != null);
        view.ToolsRefresh.Visibility = Visible(settingsTool != null && page is not ("about" or "recordings" or "diagnostics" or "integrations"));
        view.Detail.Visibility = Visible(settingsTool == null);
        view.Detail.ChangeView(null, 0, null, true);
        view.SyncSections.Visibility = Visible(page == "configSync");
        if (page == "configSync")
        {
            view.Config.IsEnabled = settingsCategory != "config";
            view.WebDav.IsEnabled = settingsCategory != "webdav";
        }
        view.ImportTools.Visibility = Visible(page == "netcatty");
        SettingsConfigPane.Visibility = Visible(settingsCategory == "config");
        SettingsWebDavPane.Visibility = Visible(settingsCategory == "webdav");
        SettingsAlgoPane.Visibility = Visible(page == "connection");
        SettingsRedactPane.Visibility = Visible(page == "security");
        SettingsWebhookPane.Visibility = Visible(page == "notifications");
        SettingsHighlightPane.Visibility = Visible(page == "terminal");
        bool preferences = page is "lifecycle" or "appearance" or "maintenance" or "review";
        view.Preferences.Visibility = Visible(preferences);
        if (preferences)
        {
            if (!preferencePanes.TryGetValue(page, out var content))
                preferencePanes[page] = content = CreatePreferencesPane(page);
            view.Preferences.Content = content;
            RefreshSettingsPreferences(page);
        }
        SettingsStatus.Text = page switch
        {
            "connection" => "SSH 算法偏好只影响新连接",
            "security" => "管理审计、通知和导出中的脱敏规则",
            "notifications" => "配置 Webhook 通知和推送事件",
            "terminal" => "高亮规则供支持的客户端使用，Windows 终端保留原始 ANSI 显示",
            "netcatty" => "从其他工具迁移主机和配置",
            "configSync" => settingsCategory == "webdav" ? "加密备份、下载校验与恢复" : "团队配置、快照与 SSH 配置同步",
            _ => ""
        };
        Root.DispatcherQueue.TryEnqueue(HookSettingsComposition);
        if (settingsTool != null)
        {
            settingsTool.Visibility = Visibility.Visible;
            if (page == "integrations") SelectAgentSection(settingsCategory);
            if (page == "snippets") PaintSnippets();
            if (page == "recordings") PaintRecordings();
            if (page == "diagnostics") PaintDiagnostics();
            if (page == "about") PaintHelp();
            if (target == "services")
                Root.DispatcherQueue.TryEnqueue(() =>
                {
                    if (settingsOpen && settingsTool == DiagnosticsPane)
                        tools.RegisteredSettings.Focus(FocusState.Programmatic);
                });
        }
        if (preferences) return;
        if (client is not { } source)
        {
            SettingsStatus.Text = "本地服务尚未连接";
            PaintConfig();
            PaintRules();
            PaintWebDav();
            return;
        }
        if (settingsTool != null)
        {
            _ = LoadManagement(source);
            return;
        }
        switch (settingsCategory)
        {
            // Explicit Refresh replaces draft fields. Navigation must not.
            case "connection" when algoState == null: _ = LoadAlgo(source); break;
            case "security": _ = LoadRedact(source); break;
            case "notifications" when webhookConfig == null: _ = LoadWebhook(source); break;
            case "terminal": _ = LoadHighlight(source); break;
            case "webdav": _ = LoadWebDav(source); break;
            case "config": PaintConfig(); _ = LoadSnapshots(source); break;
        }
    }

    internal void CloseSettingsClick(object sender, RoutedEventArgs e) => CloseSettings();

    internal void CloseSettings()
    {
        if (!settingsOpen) return;
        if (settingsTool != null)
        {
            managementRead++;
            BeginManagementReferences(null);
            settingsTool.Visibility = Visibility.Collapsed;
            settingsTool = null;
        }
        settingsOpen = false;
        settingsComposing = false;
        SettingsOverlay.Visibility = Visibility.Collapsed;
        var previous = settingsReturnFocus as FrameworkElement;
        settingsReturnFocus = null;
        if (previous != null && !ReferenceEquals(previous, Input) && previous.IsLoaded &&
            previous.Visibility == Visibility.Visible && previous.Focus(FocusState.Programmatic)) return;
        FocusTerminal();
    }

    /// <summary>Esc closes the settings surface before the terminal sees the key; while an input
    /// is composing, Esc belongs to the IME and must not close the overlay.</summary>
    private bool SettingsKey(VirtualKey key, bool ctrl, bool shift, bool alt)
    {
        if (!settingsOpen || closeDialog || composing || ctrl || shift || alt || key != VirtualKey.Escape) return false;
        if (settingsComposing || SettingsSidebar.IsSearchComposing) return false;
        if (SettingsSidebar.ClearSearch()) return true;
        CloseSettings();
        return true;
    }

    /// <summary>Drops every per-daemon state the settings surface holds. Called when the daemon
    /// instance changes or discovery restarts: stale rules, previews and secrets must not survive.</summary>
    internal void ResetSettings()
    {
        if (closed) return;
        ResetRulesState();
        ResetConfigState();
        ResetSnapshotState();
        ResetWebDavState();
        settingsComposing = false;
        if (settingsOpen && client != null) CloseSettings();
        PaintConfig();
        PaintRules();
        PaintWebDav();
    }

    private static void ShowText(TextBlock block, string? text)
    {
        block.Text = text ?? "";
        AutomationProperties.SetHelpText(block, block.Text);
    }

    private static void ShowText(TextBox block, string? text)
    {
        block.Text = text ?? "";
        AutomationProperties.SetHelpText(block, block.Text);
    }
}
