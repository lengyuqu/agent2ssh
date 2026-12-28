using System;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Agent2SSHNative;

/// <summary>
/// PW18 / PW19 / PW22 settings surface. One overlay with a category list — the management page's
/// horizontal pivot stays at its existing sections instead of growing another tab per feature.
/// The overlay owns no data: every category reads from and writes to the shared daemon.
/// </summary>
public sealed partial class MainWindow
{
    private bool settingsOpen;
    private bool settingsFocusPending;
    private bool settingsComposing;
    private string settingsCategory = "config";
    private object? settingsReturnFocus;

    internal void OpenSettingsClick(object sender, RoutedEventArgs e) => OpenSettings("config");

    internal void OpenSettings(string category)
    {
        if (closed || closeDialog) return;
        if (!settingsOpen)
        {
            settingsReturnFocus = FocusManager.GetFocusedElement(Root.XamlRoot);
            settingsOpen = true;
            SettingsOverlay.Visibility = Visibility.Visible;
            settingsComposing = false;
            Root.DispatcherQueue.TryEnqueue(HookSettingsComposition);
        }
        if (client == null && finding == null) _ = DiscoverHosts();
        SelectSettingsCategory(category);
        // Focus the selected category item (the ListView itself rejects programmatic focus) and
        // retry once after the overlay has actually been laid out, so keyboard focus lands inside
        // the overlay instead of the button or terminal behind it.
        FocusSettingsCategoryItem();
        if (SettingsOverlay.Visibility == Visibility.Visible && !settingsFocusPending)
        {
            settingsFocusPending = true;
            void FocusAfterLayout(object? sender, object e)
            {
                SettingsOverlay.LayoutUpdated -= FocusAfterLayout;
                settingsFocusPending = false;
                if (!closed && settingsOpen) FocusSettingsCategoryItem();
            }
            SettingsOverlay.LayoutUpdated += FocusAfterLayout;
        }
    }

    internal void FocusSettingsCategoryItem()
    {
        if (SettingsCategories?.SelectedItem is ListViewItem selected)
            selected.Focus(FocusState.Programmatic);
    }

    /// <summary>Subscribes to the IME composition events of every settings input so Esc while
    /// composing cancels the composition instead of closing the whole overlay.</summary>
    private void HookSettingsComposition()
    {
        if (SettingsOverlay == null || SettingsOverlay.Visibility != Visibility.Visible) return;
        Hook(SettingsOverlay);

        void Hook(DependencyObject node)
        {
            int count = VisualTreeHelper.GetChildrenCount(node);
            for (int i = 0; i < count; i++)
            {
                var child = VisualTreeHelper.GetChild(node, i);
                if (child is TextBox box)
                {
                    box.TextCompositionStarted += (_, _) => settingsComposing = settingsOpen;
                    box.TextCompositionEnded += (_, _) => settingsComposing = false;
                    box.LostFocus += (_, _) => settingsComposing = false;
                }
                Hook(child);
            }
        }
    }

    private void SelectSettingsCategory(string category)
    {
        var item = SettingsCategories.Items.OfType<ListViewItem>()
            .FirstOrDefault(entry => (entry.Tag as string) == category)
            ?? SettingsCategories.Items.OfType<ListViewItem>().First();
        category = item.Tag as string ?? "config";
        if (!ReferenceEquals(SettingsCategories.SelectedItem, item))
            SettingsCategories.SelectedItem = item;
        else
            ShowSettingsCategory(category);
    }

    internal void SettingsCategoryChanged(object sender, SelectionChangedEventArgs e)
    {
        if (SettingsCategories.SelectedItem is ListViewItem { Tag: string category })
            ShowSettingsCategory(category);
    }

    private void ShowSettingsCategory(string category)
    {
        settingsCategory = category;
        SettingsConfigPane.Visibility = category == "config" ? Visibility.Visible : Visibility.Collapsed;
        SettingsAlgoPane.Visibility = category == "algo" ? Visibility.Visible : Visibility.Collapsed;
        SettingsRedactPane.Visibility = category == "redact" ? Visibility.Visible : Visibility.Collapsed;
        SettingsWebhookPane.Visibility = category == "webhook" ? Visibility.Visible : Visibility.Collapsed;
        SettingsHighlightPane.Visibility = category == "highlight" ? Visibility.Visible : Visibility.Collapsed;
        SettingsWebDavPane.Visibility = category == "webdav" ? Visibility.Visible : Visibility.Collapsed;
        string title = category switch
        {
            "algo" => "SSH 算法偏好",
            "redact" => "脱敏规则",
            "webhook" => "Webhook 通知",
            "highlight" => "终端高亮规则",
            "webdav" => "WebDAV 备份",
            _ => "配置与同步"
        };
        AutomationProperties.SetName(SettingsOverlay, $"设置与规则 · {title}");
        if (client is not { } source)
        {
            SettingsStatus.Text = "尚未连接本地 daemon：正在发现服务…";
            PaintConfig();
            PaintRules();
            PaintWebDav();
            return;
        }
        SettingsStatus.Text = category switch
        {
            "config" => "团队配置导出与导入、配置快照与策略模板、SSH 配置差异（只读）",
            "algo" => "算法偏好保存在 daemon，保存后仅影响新连接",
            "redact" => "规则写入 daemon 的脱敏存储，作用于审计、通知与导出；复制脱敏规则由 /redact/clipboard 单独管理",
            "webhook" => "通知配置保存在 daemon；密钥不回显",
            "highlight" => "规则保存在 daemon 供支持的客户端使用；Windows 原生终端保持原始字节与 ANSI 语义，不应用高亮渲染",
            "webdav" => "桌面加密备份配置、连接测试、上传、下载校验与恢复；口令不回显",
            _ => ""
        };
        switch (category)
        {
            case "algo": _ = LoadAlgo(source); break;
            case "redact": _ = LoadRedact(source); break;
            case "webhook": _ = LoadWebhook(source); break;
            case "highlight": _ = LoadHighlight(source); break;
            case "webdav": _ = LoadWebDav(source); break;
            default: PaintConfig(); _ = LoadSnapshots(source); break;
        }
    }

    internal void CloseSettingsClick(object sender, RoutedEventArgs e) => CloseSettings();

    internal void CloseSettings()
    {
        if (!settingsOpen) return;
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
        if (settingsComposing) return false;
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
        if (settingsOpen) CloseSettings();
        if (SettingsCategories != null)
            SettingsCategories.SelectedItem = SettingsCategories.Items.OfType<ListViewItem>().FirstOrDefault();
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
