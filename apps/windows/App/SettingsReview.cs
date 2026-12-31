using System;
using System.Collections.Generic;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private TextBlock? reviewSettingsMode, reviewSettingsStatus, reviewSettingsWarning;
    private Button? reviewSettingsRefresh;
    private readonly Dictionary<string, RadioButton> reviewSettingsOptions = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Border> reviewSettingsOptionBorders = new(StringComparer.Ordinal);

    private FrameworkElement CreateReviewSettingsPane()
    {
        var postureSection = new StackPanel();
        postureSection.Children.Add(UiTheme.SettingsSectionTitle("Agent 审批姿态"));

        reviewSettingsMode = new TextBlock
        {
            FontSize = 13.5,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = UiTheme.Text1Brush,
            VerticalAlignment = VerticalAlignment.Center
        };
        AutomationProperties.SetAutomationId(reviewSettingsMode, "SettingsApprovalMode");

        reviewSettingsRefresh = PreferenceButton("刷新状态", "SettingsApprovalModeRefresh");
        UiTheme.StyleButton(reviewSettingsRefresh, "SettingsGhostButtonStyle");
        reviewSettingsRefresh.Click += async (_, _) =>
        {
            if (client is { } source) await LoadApprovalMode(source);
        };

        var modeHeader = new Grid
        {
            Padding = new Thickness(16, 12, 12, 12),
            ColumnSpacing = 12,
            Background = UiTheme.SharedBrush("SettingsSubHeaderBgBrush", UiTheme.CurrentPalette.SettingsInsetSurface)
        };
        modeHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        modeHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var modeSummary = new StackPanel { Spacing = 2 };
        modeSummary.Children.Add(reviewSettingsMode);
        modeSummary.Children.Add(PreferenceText("控制 Agent、MCP 和 CLI 的常规审批。交互终端高风险命令和内置极高风险命令每次都要确认。"));
        modeHeader.Children.Add(modeSummary);
        Grid.SetColumn(reviewSettingsRefresh, 1);
        reviewSettingsRefresh.VerticalAlignment = VerticalAlignment.Center;
        modeHeader.Children.Add(reviewSettingsRefresh);

        var warningHost = new StackPanel { Padding = new Thickness(16, 10, 16, 0) };
        warningHost.Visibility = Visibility.Collapsed;
        reviewSettingsWarning = PreferenceStatus("SettingsApprovalModeWarning");
        reviewSettingsWarning.Foreground = UiTheme.RiskMediumBrush;
        var warningBanner = UiTheme.SettingsWarningBanner(reviewSettingsWarning);
        reviewSettingsWarning.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) =>
            warningHost.Visibility = string.IsNullOrEmpty(reviewSettingsWarning.Text) ? Visibility.Collapsed : Visibility.Visible);
        warningHost.Children.Add(warningBanner);

        // Seamless full-width radio rows separated by 1px inset dividers (no box-in-box nesting).
        var optionsHost = new StackPanel();
        reviewSettingsOptions.Clear();
        reviewSettingsOptionBorders.Clear();
        var choices = ApprovalMode.Choices;
        for (int i = 0; i < choices.Length; i++)
        {
            var option = choices[i];
            if (i > 0) optionsHost.Children.Add(UiTheme.SettingsDivider());

            var content = new StackPanel { Spacing = 2 };
            content.Children.Add(new TextBlock
            {
                Text = option.Title,
                FontSize = 13.5,
                FontWeight = Microsoft.UI.Text.FontWeights.Medium,
                Foreground = UiTheme.Text1Brush,
                TextWrapping = TextWrapping.Wrap
            });
            content.Children.Add(PreferenceText(option.Detail));

            var radio = new RadioButton
            {
                Content = content,
                GroupName = "SettingsApprovalPosture",
                HorizontalAlignment = HorizontalAlignment.Stretch,
                Padding = new Thickness(8, 2, 2, 2)
            };
            AutomationProperties.SetAutomationId(radio, "SettingsApprovalMode_" + option.Id);
            AutomationProperties.SetName(radio, option.Title);
            AutomationProperties.SetHelpText(radio, option.Detail);
            radio.Click += async (_, _) => await ChangeApprovalModeAsync(option.Id);

            var rowSurface = new Border
            {
                Background = UiTheme.TransparentBrush,
                Padding = new Thickness(16, 12, 16, 12),
                Child = radio
            };

            reviewSettingsOptions.Add(option.Id, radio);
            reviewSettingsOptionBorders.Add(option.Id, rowSurface);
            optionsHost.Children.Add(rowSurface);
        }

        reviewSettingsStatus = PreferenceStatus("SettingsApprovalModeStatus");
        reviewSettingsStatus.Margin = new Thickness(16, 0, 16, 12);

        var bodyStack = new StackPanel();
        bodyStack.Children.Add(warningHost);
        bodyStack.Children.Add(optionsHost);
        bodyStack.Children.Add(reviewSettingsStatus);
        postureSection.Children.Add(UiTheme.SettingsGroup(modeHeader, bodyStack));

        var policySection = new StackPanel();
        policySection.Children.Add(UiTheme.SettingsSectionTitle("审批策略与预览"));
        var edit = PreferenceButton("编辑策略…", "SettingsApprovalPolicies");
        UiTheme.StyleButton(edit, "SettingsPrimaryButtonStyle");
        var preview = PreferenceButton("预览命令…", "SettingsApprovalPreview");
        UiTheme.StyleButton(preview, "SettingsSecondaryButtonStyle");
        edit.Click += (_, _) => OpenApprovalPolicies(preview: false);
        preview.Click += (_, _) => OpenApprovalPolicies(preview: true);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        actions.Children.Add(preview);
        actions.Children.Add(edit);
        policySection.Children.Add(UiTheme.SettingsGroup(
            UiTheme.SettingsRow(
                "审批策略",
                "编辑规则，或输入目标与命令预览命中的规则及审批结果。",
                actions)));

        PaintReviewSettings();
        return PreferencePage(postureSection, policySection);
    }

    private void PaintReviewSettings()
    {
        if (reviewSettingsMode == null || reviewSettingsStatus == null ||
            reviewSettingsRefresh == null || reviewSettingsWarning == null) return;

        bool connected = client != null;
        bool capable = client?.Supports("approval.mode") == true;
        bool known = approvalMode != null && reviewSettingsOptions.ContainsKey(approvalMode.Mode);
        reviewSettingsMode.Text = !connected ? "daemon 尚未连接"
            : !capable ? "当前 daemon 版本不提供审批姿态设置"
            : known ? $"当前姿态 · {approvalMode!.Title}"
            : approvalMode == null ? "尚未读取当前姿态" : $"当前姿态 · {approvalMode.Mode}（此版本无法识别）";
        reviewSettingsWarning.Text = capable && approvalMode?.IsFull == true
            ? "当前跳过 Agent 常规及高风险审批。交互终端的高风险命令和所有内置极高风险命令仍需确认。禁止规则、执行门禁、限额和审计继续生效。"
            : "";
        foreach (var (id, radio) in reviewSettingsOptions)
        {
            bool selected = capable && approvalMode?.Mode == id;
            radio.IsChecked = selected;
            radio.IsEnabled = capable && known && !approvalModeBusy;
            if (reviewSettingsOptionBorders.TryGetValue(id, out var border))
            {
                border.Background = selected
                    ? UiTheme.ActionSubtleBrush
                    : UiTheme.TransparentBrush;
            }
        }
        reviewSettingsRefresh.IsEnabled = capable && !approvalModeBusy && !approvalModeReading;
        reviewSettingsStatus.Text = approvalModeBusy ? "正在确认或切换审批姿态…"
            : approvalModeReading && approvalMode == null ? "正在读取当前姿态…" : approvalModeNotice ?? "";
    }
}
